import AppKit
import Darwin
import Foundation
import os

// MARK: - MultitouchSupport ABI (arm64 / x86_64 macOS)

struct MTPoint {
    var x: Float
    var y: Float
}

struct MTReadout {
    var pos: MTPoint
    var vel: MTPoint
}

struct MTTouch {
    var frame: Int32
    var timestamp: Double
    var identifier: Int32
    var state: Int32
    var fingerID: Int32
    var handID: Int32
    var normalized: MTReadout
    var size: Float
    var zero1: Int32
    var angle: Float
    var majorAxis: Float
    var minorAxis: Float
    var absolute: MTReadout
    var zero2: Int32
    var zero3: Int32
    var zDensity: Float
}

struct TouchSample: Equatable, Sendable {
    let x: Double
    let y: Double
    let isTouching: Bool
}

enum ThreeFingerSwipeEvent: Equatable, Sendable {
    /// Emitted as soon as 3 fingers rest on the trackpad so snapshots can warm before horizontal motion locks.
    case touchedDown
    case began(direction: SwipeDirection, normalizedDeltaX: Double)
    case changed(normalizedDeltaX: Double, normalizedVelocityX: Double)
    case ended(normalizedDeltaX: Double, normalizedVelocityX: Double)
    /// Emitted when a very fast horizontal 3-finger flick lifts before `minHoldDuration` completes.
    case quickFlick(direction: SwipeDirection)
    case cancelled
}

/// Pure, deterministic recognizer for horizontal 3-finger trackpad swipes.
/// Rejects vertical 3-finger Mission Control gestures and 4-finger Space swipes.
struct HorizontalThreeFingerRecognizer {
    private struct MotionSample {
        let x: Double
        let timestamp: Double
    }

    private enum IgnoreReason {
        case highFingerCount
        case verticalSwipe
    }

    private enum Phase {
        case idle
        case armed(
            startX: Double,
            startY: Double,
            armedTimestamp: Double,
            lastX: Double,
            lastY: Double,
            lastTimestamp: Double,
            recentVelocityX: Double,
            dropTimestamp: Double?
        )
        case tracking(
            startX: Double,
            lastX: Double,
            lastTimestamp: Double,
            smoothedVelocityX: Double,
            history: [MotionSample]
        )
        case ignoredUntilRelease(lastHighCountTimestamp: Double, reason: IgnoreReason)
    }

    private var phase: Phase = .idle
    private var lastFrameTimestamp: Double?

    let lockDistanceX: Double
    let verticalRejectionRatio: Double
    let verticalRejectionDistance: Double
    let horizontalDominanceRatio: Double
    let minHoldDuration: Double
    let armedContactGraceDuration: Double
    let quickFlickMinDistanceX: Double
    let idleResetGap: Double

    init(
        lockDistanceX: Double = 0.024,
        verticalRejectionRatio: Double = 1.40,
        verticalRejectionDistance: Double = 0.050,
        horizontalDominanceRatio: Double = 1.15,
        minHoldDuration: Double = 0.018,
        armedContactGraceDuration: Double = 0.028,
        quickFlickMinDistanceX: Double = 0.012,
        idleResetGap: Double = 0.45
    ) {
        self.lockDistanceX = lockDistanceX
        self.verticalRejectionRatio = verticalRejectionRatio
        self.verticalRejectionDistance = verticalRejectionDistance
        self.horizontalDominanceRatio = horizontalDominanceRatio
        self.minHoldDuration = minHoldDuration
        self.armedContactGraceDuration = armedContactGraceDuration
        self.quickFlickMinDistanceX = quickFlickMinDistanceX
        self.idleResetGap = idleResetGap
    }

    var isTracking: Bool {
        if case .tracking = phase { return true }
        return false
    }

    mutating func reset() {
        phase = .idle
        lastFrameTimestamp = nil
    }

    mutating func process(touches: [TouchSample], timestamp: Double) -> ThreeFingerSwipeEvent? {
        let active = touches.filter(\.isTouching)
        let count = active.count

        // Recover cleanly from dropped lift frames after idle gaps or clock resets after wake.
        if let prevTimestamp = lastFrameTimestamp {
            let gap = timestamp - prevTimestamp
            if gap < -0.001 {
                let wasTracking = isTracking
                phase = .idle
                if wasTracking && count != 3 {
                    lastFrameTimestamp = timestamp
                    return .cancelled
                }
            } else if gap > 0.10, case .ignoredUntilRelease = phase {
                // Live trackpad touches fire at 60-120Hz (~8-16ms). Over 100ms of zero contact
                // frames means fingers lifted (for example a dropped lift frame exiting Mission Control).
                phase = .idle
            } else if gap > idleResetGap {
                switch phase {
                case .ignoredUntilRelease, .armed:
                    phase = .idle
                case .tracking(_, let lastX, _, _, _):
                    if count == 3 {
                        let newCX = active.reduce(0.0) { $0 + $1.x } / 3.0
                        if gap > 2.0 || abs(newCX - lastX) > 0.06 {
                            phase = .idle
                        }
                    } else {
                        phase = .idle
                        lastFrameTimestamp = timestamp
                        return .cancelled
                    }
                case .idle:
                    break
                }
            }
        }
        lastFrameTimestamp = timestamp

        // Four or more fingers: native Spaces / Mission Control gesture, cancel immediately.
        if count >= 4 {
            let shouldCancel: Bool
            switch phase {
            case .armed, .tracking: shouldCancel = true
            case .idle, .ignoredUntilRelease: shouldCancel = false
            }
            phase = .ignoredUntilRelease(lastHighCountTimestamp: timestamp, reason: .highFingerCount)
            return shouldCancel ? .cancelled : nil
        }

        if count == 0 {
            let event: ThreeFingerSwipeEvent?
            switch phase {
            case .tracking: event = finishIfTracking()
            case .armed: event = finishIfQuickArmedFlick() ?? .cancelled
            case .idle, .ignoredUntilRelease: event = nil
            }
            phase = .idle
            return event
        }

        if count != 3 {
            switch phase {
            case .tracking:
                let event = finishIfTracking()
                phase = .idle
                return event
            case .armed(let startX, let startY, let armedTimestamp, let lastX, let lastY, let lastTimestamp, let recentVel, let dropTimestamp):
                // Tolerate a brief 1-2 frame 3->2->3 contact dip while still below lockDistanceX so light
                // fingers don't split or cancel a swipe, while full-distance quick flicks commit immediately.
                if count == 2 && abs(lastX - startX) < lockDistanceX {
                    if let droppedAt = dropTimestamp {
                        if timestamp - droppedAt <= armedContactGraceDuration {
                            return nil
                        }
                    } else {
                        phase = .armed(
                            startX: startX,
                            startY: startY,
                            armedTimestamp: armedTimestamp,
                            lastX: lastX,
                            lastY: lastY,
                            lastTimestamp: lastTimestamp,
                            recentVelocityX: recentVel,
                            dropTimestamp: timestamp
                        )
                        return nil
                    }
                }
                if let flick = finishIfQuickArmedFlick() {
                    phase = .idle
                    return flick
                }
                phase = .idle
                return .cancelled
            case .idle:
                return nil
            case .ignoredUntilRelease(let lastHighCountTimestamp, _):
                // Dropping to <=1 finger, or staying at 2 fingers (e.g. scrolling) for >120ms, ends the ignored gesture.
                if count <= 1 || (timestamp - lastHighCountTimestamp > 0.12) {
                    phase = .idle
                }
                return nil
            }
        }

        // Exactly 3 touching fingers: compute centroid in normalized trackpad space [0, 1].
        let cx = active.reduce(0.0) { $0 + $1.x } / 3.0
        let cy = active.reduce(0.0) { $0 + $1.y } / 3.0

        switch phase {
        case .ignoredUntilRelease(let lastHighCountTimestamp, let reason):
            // Never refresh `lastHighCountTimestamp` on 3-finger frames; if 4 fingers left >100ms ago,
            // allow the new 3-finger gesture to arm immediately instead of locking out retries.
            if reason == .highFingerCount && (timestamp - lastHighCountTimestamp > 0.10) {
                phase = .armed(
                    startX: cx,
                    startY: cy,
                    armedTimestamp: timestamp,
                    lastX: cx,
                    lastY: cy,
                    lastTimestamp: timestamp,
                    recentVelocityX: 0,
                    dropTimestamp: nil
                )
                return .touchedDown
            }
            return nil

        case .idle:
            phase = .armed(
                startX: cx,
                startY: cy,
                armedTimestamp: timestamp,
                lastX: cx,
                lastY: cy,
                lastTimestamp: timestamp,
                recentVelocityX: 0,
                dropTimestamp: nil
            )
            return .touchedDown

        case .armed(let startX, let startY, let armedTimestamp, let lastX, _, let lastTimestamp, let prevRecentVel, _):
            let dx = cx - startX
            let dy = cy - startY
            let absX = abs(dx)
            let absY = abs(dy)
            let dist = hypot(absX, absY)
            let heldDuration = max(0, timestamp - armedTimestamp)

            let dt = timestamp - lastTimestamp
            let updatedRecentVel: Double
            if dt >= 0.002 {
                let instVel = max(-8.0, min(8.0, (cx - lastX) / dt))
                updatedRecentVel = (prevRecentVel * 0.40) + (instVel * 0.60)
            } else {
                updatedRecentVel = prevRecentVel
            }

            if dist < 0.012 {
                phase = .armed(
                    startX: startX,
                    startY: startY,
                    armedTimestamp: armedTimestamp,
                    lastX: cx,
                    lastY: cy,
                    lastTimestamp: timestamp,
                    recentVelocityX: updatedRecentVel,
                    dropTimestamp: nil
                )
                return nil
            }

            if absY > absX * verticalRejectionRatio && absY >= verticalRejectionDistance {
                phase = .ignoredUntilRelease(lastHighCountTimestamp: timestamp, reason: .verticalSwipe)
                return .cancelled
            }

            // Require a brief 3-finger hold so 4-finger Space swipes landing 1->2->3->4 never lock early.
            if heldDuration >= minHoldDuration && absX >= lockDistanceX && absX >= absY * horizontalDominanceRatio {
                let dir: SwipeDirection = dx >= 0 ? .right : .left
                // Seed velocity from pre-lock motion (preferring recent speed if the user paused before flicking).
                let avgVel = max(-8.0, min(8.0, dx / max(0.008, heldDuration)))
                let sameDirRecent = (dx >= 0 && updatedRecentVel > 0) || (dx < 0 && updatedRecentVel < 0)
                let initialVel = (sameDirRecent && abs(updatedRecentVel) > abs(avgVel)) ? updatedRecentVel : avgVel
                // Anchor drag origin at the lock point so layer motion begins smoothly from 0 with no frame-1 jump.
                phase = .tracking(
                    startX: cx,
                    lastX: cx,
                    lastTimestamp: timestamp,
                    smoothedVelocityX: initialVel,
                    history: [MotionSample(x: cx, timestamp: timestamp)]
                )
                return .began(direction: dir, normalizedDeltaX: 0)
            }

            phase = .armed(
                startX: startX,
                startY: startY,
                armedTimestamp: armedTimestamp,
                lastX: cx,
                lastY: cy,
                lastTimestamp: timestamp,
                recentVelocityX: updatedRecentVel,
                dropTimestamp: nil
            )
            return nil

        case .tracking(let startX, let lastX, let lastTimestamp, let prevVel, var history):
            let dt = timestamp - lastTimestamp
            let smoothedVel: Double
            if dt >= 0.002 {
                let instVel = (cx - lastX) / dt
                // Clamp spikes from jittery timestamps, then smooth so 1-frame lift-off deceleration doesn't erase flick momentum.
                let clampedVel = max(-8.0, min(8.0, instVel))
                smoothedVel = (prevVel * 0.65) + (clampedVel * 0.35)
            } else {
                smoothedVel = prevVel
            }

            if let lastSample = history.last, timestamp <= lastSample.timestamp {
                history[history.count - 1] = MotionSample(x: cx, timestamp: timestamp)
            } else {
                history.append(MotionSample(x: cx, timestamp: timestamp))
            }
            let cutoff = timestamp - 0.075
            while history.count > 2 && history[1].timestamp < cutoff {
                history.removeFirst()
            }

            phase = .tracking(
                startX: startX,
                lastX: cx,
                lastTimestamp: timestamp,
                smoothedVelocityX: smoothedVel,
                history: history
            )
            return .changed(normalizedDeltaX: cx - startX, normalizedVelocityX: smoothedVel)
        }
    }

    private mutating func finishIfTracking() -> ThreeFingerSwipeEvent? {
        guard case .tracking(let startX, let lastX, _, let smoothedVel, let history) = phase else {
            return nil
        }
        let deltaX = lastX - startX
        let releaseVel = Self.computeReleaseVelocity(
            deltaX: deltaX,
            smoothedVelocityX: smoothedVel,
            history: history
        )
        return .ended(normalizedDeltaX: deltaX, normalizedVelocityX: releaseVel)
    }

    /// Combines smoothed velocity with a short ~75ms release window so natural 2-3 frame lift-off
    /// deceleration or 1-frame finger peel-back doesn't erase a deliberate swipe, while still
    /// honoring intentional hold-still cancels and reversal flicks.
    private static func computeReleaseVelocity(
        deltaX: Double,
        smoothedVelocityX: Double,
        history: [MotionSample]
    ) -> Double {
        guard let latest = history.last, let oldest = history.first else {
            return smoothedVelocityX
        }
        let windowDt = latest.timestamp - oldest.timestamp
        guard windowDt >= 0.015 else {
            return smoothedVelocityX
        }
        let windowVel = max(-8.0, min(8.0, (latest.x - oldest.x) / windowDt))

        // Check recent ~30ms sub-window for an intentional reversal flick against the drag direction.
        if let recentAnchor = history.last(where: { latest.timestamp - $0.timestamp >= 0.015 && latest.timestamp - $0.timestamp <= 0.040 }) {
            let recentDt = latest.timestamp - recentAnchor.timestamp
            if recentDt >= 0.015 {
                let recentVel = max(-8.0, min(8.0, (latest.x - recentAnchor.x) / recentDt))
                let isReversal = (deltaX > 0 && recentVel <= -0.30) || (deltaX < 0 && recentVel >= 0.30)
                if isReversal {
                    let sameSign = (recentVel > 0 && smoothedVelocityX > 0) || (recentVel < 0 && smoothedVelocityX < 0)
                    return (sameSign && abs(smoothedVelocityX) > abs(recentVel)) ? smoothedVelocityX : recentVel
                }
            }
        }

        let sameDirection = (deltaX >= 0 && windowVel > 0) || (deltaX <= 0 && windowVel < 0)
        if sameDirection && abs(windowVel) > abs(smoothedVelocityX) {
            return windowVel
        }
        return smoothedVelocityX
    }

    private func finishIfQuickArmedFlick() -> ThreeFingerSwipeEvent? {
        guard case .armed(let startX, let startY, let armedTimestamp, let lastX, let lastY, let lastTimestamp, let recentVel, _) = phase else {
            return nil
        }
        let dx = lastX - startX
        let dy = lastY - startY
        let absX = abs(dx)
        let absY = abs(dy)
        guard absX >= absY * horizontalDominanceRatio else {
            return nil
        }
        let duration = max(0.008, lastTimestamp - armedTimestamp)
        let avgSpeed = absX / duration
        let peakSpeed = max(avgSpeed, abs(recentVel))
        guard absX >= lockDistanceX || (absX >= quickFlickMinDistanceX && peakSpeed >= 0.70) else {
            return nil
        }
        return .quickFlick(direction: dx >= 0 ? .right : .left)
    }

    /// Decides whether a released gesture should commit a layer transition or spring back.
    static func shouldCommit(
        translationPoints: CGFloat,
        velocityPointsPerSec: CGFloat,
        initialDirection: SwipeDirection,
        distanceThreshold: CGFloat = 90,
        projectedThreshold: CGFloat = 125,
        flickVelocityThreshold: CGFloat = 290
    ) -> Bool {
        let sign = CGFloat(initialDirection.rawValue)
        let directedTranslation = translationPoints * sign
        let directedVelocity = velocityPointsPerSec * sign

        // If the user explicitly flicked strongly backward against the drag, cancel cleanly.
        if directedVelocity < -260 {
            return false
        }

        if directedTranslation >= distanceThreshold {
            return true
        }

        let projected = directedTranslation + directedVelocity * 0.14
        return directedVelocity >= flickVelocityThreshold && projected >= projectedThreshold
    }

    /// Standard Apple-style hyperbolic rubber-band curve (no hard stops at boundaries).
    static func rubberBand(_ offset: CGFloat, dimension: CGFloat = 220, coefficient: CGFloat = 0.55) -> CGFloat {
        let absVal = abs(offset)
        guard absVal > 0, dimension > 0 else { return 0 }
        let banded = (1.0 - (1.0 / ((absVal * coefficient / dimension) + 1.0))) * dimension
        return offset >= 0 ? banded : -banded
    }
}

/// Routes multitouch frames per physical device so resting a finger on a Magic Mouse
/// or second trackpad never cancels an active 3-finger swipe on the primary trackpad.
struct MultiDeviceThreeFingerRecognizer {
    private var recognizers: [UInt: HorizontalThreeFingerRecognizer] = [:]

    mutating func reset() {
        recognizers.removeAll()
    }

    mutating func process(deviceID: UInt, touches: [TouchSample], timestamp: Double) -> ThreeFingerSwipeEvent? {
        var rec = recognizers[deviceID] ?? HorizontalThreeFingerRecognizer()
        let event = rec.process(touches: touches, timestamp: timestamp)
        recognizers[deviceID] = rec
        return event
    }
}

// MARK: - Live MultitouchSupport Bridge

private typealias MTDeviceRef = UnsafeMutableRawPointer
private typealias MTCreateListFn = @convention(c) () -> Unmanaged<CFArray>?
private typealias MTContactCallback = @convention(c) (
    MTDeviceRef?,
    UnsafeMutableRawPointer?,
    Int32,
    Double,
    Int32
) -> Int32
private typealias MTRegisterCallbackFn = @convention(c) (MTDeviceRef, MTContactCallback) -> Void
private typealias MTUnregisterCallbackFn = @convention(c) (MTDeviceRef, MTContactCallback) -> Void
private typealias MTDeviceStartFn = @convention(c) (MTDeviceRef, Int32) -> Int32
private typealias MTDeviceStopFn = @convention(c) (MTDeviceRef) -> Int32
private typealias MTDeviceGetDeviceIDFn = @convention(c) (MTDeviceRef, UnsafeMutablePointer<UInt64>) -> Int32

private final class ActiveMultitouchBridge {
    private struct State {
        weak var tracker: MultitouchTracker?
    }

    static let shared = ActiveMultitouchBridge()
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private let queue = DispatchQueue(label: "com.macbits.multitouch", qos: .userInteractive)

    func setTracker(_ tracker: MultitouchTracker?) {
        lock.withLock { $0.tracker = tracker }
    }

    func dispatch(deviceID: UInt, touches: [TouchSample], timestamp: Double) {
        guard let tracker = lock.withLock({ $0.tracker }) else { return }
        // Hop off MultitouchSupport's small-stack HID callback thread immediately.
        queue.async {
            tracker.handleSamples(deviceID: deviceID, touches, timestamp: timestamp)
        }
    }
}

private let mtGlobalCallback: MTContactCallback = { device, rawTouchPtr, count, timestamp, _ in
    var samples: [TouchSample] = []
    if let raw = rawTouchPtr, count > 0 {
        let ptr = raw.assumingMemoryBound(to: MTTouch.self)
        let clampedCount = min(Int(count), 16)
        samples.reserveCapacity(clampedCount)
        for i in 0..<clampedCount {
            let t = ptr[i]
            // In MultitouchSupport, state 3 = MakeTouch and 4 = Touching (5 = BreakTouch).
            let touching = (t.state == 3 || t.state == 4)
            samples.append(TouchSample(
                x: Double(t.normalized.pos.x),
                y: Double(t.normalized.pos.y),
                isTouching: touching
            ))
        }
    }
    let deviceID = device.map { UInt(bitPattern: $0) } ?? 0
    ActiveMultitouchBridge.shared.dispatch(deviceID: deviceID, touches: samples, timestamp: timestamp)
    return 0
}

final class MultitouchTracker {
    private var frameworkHandle: UnsafeMutableRawPointer?
    private var devices: [MTDeviceRef] = []
    private var attachedDeviceIDs: [UInt64] = []
    private var deviceListRef: CFArray?
    private var willSleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var screensSleepObserver: NSObjectProtocol?
    private var screensWakeObserver: NSObjectProtocol?
    private var sessionActiveObserver: NSObjectProtocol?
    private var screenUnlockObserver: NSObjectProtocol?
    private var screenChangeObserver: NSObjectProtocol?
    private var reattachWorkItem: DispatchWorkItem?
    private var recognizer = MultiDeviceThreeFingerRecognizer()
    private let recognizerLock = OSAllocatedUnfairLock()
    private var isRunning = false

    var onEvent: (@MainActor @Sendable (ThreeFingerSwipeEvent) -> Void)?
    var onSystemInterrupt: (@MainActor @Sendable () -> Void)?

    private var fnCreateList: MTCreateListFn?
    private var fnRegister: MTRegisterCallbackFn?
    private var fnUnregister: MTUnregisterCallbackFn?
    private var fnStart: MTDeviceStartFn?
    private var fnStop: MTDeviceStopFn?
    private var fnGetDeviceID: MTDeviceGetDeviceIDFn?

    init() {
        loadFramework()
    }

    deinit {
        stop()
        if let handle = frameworkHandle {
            dlclose(handle)
            frameworkHandle = nil
        }
    }

    var isFrameworkAvailable: Bool {
        fnCreateList != nil && fnRegister != nil && fnUnregister != nil && fnStart != nil && fnStop != nil
    }

    var attachedDeviceCount: Int {
        devices.count
    }

    private func loadFramework() {
        assert(MemoryLayout<MTTouch>.stride == 96, "Unexpected MTTouch ABI stride")
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let handle = dlopen(path, RTLD_LAZY) else { return }
        frameworkHandle = handle

        fnCreateList = dlsym(handle, "MTDeviceCreateList").map { unsafeBitCast($0, to: MTCreateListFn.self) }
        fnRegister = dlsym(handle, "MTRegisterContactFrameCallback").map { unsafeBitCast($0, to: MTRegisterCallbackFn.self) }
        fnUnregister = dlsym(handle, "MTUnregisterContactFrameCallback").map { unsafeBitCast($0, to: MTUnregisterCallbackFn.self) }
        fnStart = dlsym(handle, "MTDeviceStart").map { unsafeBitCast($0, to: MTDeviceStartFn.self) }
        fnStop = dlsym(handle, "MTDeviceStop").map { unsafeBitCast($0, to: MTDeviceStopFn.self) }
        fnGetDeviceID = dlsym(handle, "MTDeviceGetDeviceID").map { unsafeBitCast($0, to: MTDeviceGetDeviceIDFn.self) }
    }

    func start() {
        guard !isRunning, isFrameworkAvailable else { return }
        isRunning = true

        recognizerLock.withLock {
            recognizer.reset()
        }

        ActiveMultitouchBridge.shared.setTracker(self)

        if !attachDevices() {
            scheduleReattach(delay: 0.8, retryStep: 1)
        }

        let wsCenter = NSWorkspace.shared.notificationCenter
        willSleepObserver = wsCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleWillSleep()
        }

        wakeObserver = wsCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleReattach(delay: 0.6, retryStep: 0)
        }

        screensSleepObserver = wsCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleScreensDidSleep()
        }

        screensWakeObserver = wsCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleReattach(delay: 0.45, retryStep: 0)
        }

        sessionActiveObserver = wsCenter.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleReattach(delay: 0.45, retryStep: 0)
        }

        screenUnlockObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleReattach(delay: 0.45, retryStep: 0)
        }

        screenChangeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.reattachIfNeeded()
        }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false

        reattachWorkItem?.cancel()
        reattachWorkItem = nil

        let wsCenter = NSWorkspace.shared.notificationCenter
        for obs in [willSleepObserver, wakeObserver, screensSleepObserver, screensWakeObserver, sessionActiveObserver].compactMap({ $0 }) {
            wsCenter.removeObserver(obs)
        }
        willSleepObserver = nil
        wakeObserver = nil
        screensSleepObserver = nil
        screensWakeObserver = nil
        sessionActiveObserver = nil

        if let obs = screenUnlockObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
            screenUnlockObserver = nil
        }

        if let obs = screenChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            screenChangeObserver = nil
        }

        ActiveMultitouchBridge.shared.setTracker(nil)
        detachDevices()

        recognizerLock.withLock {
            recognizer.reset()
        }
    }

    /// Re-scans multitouch devices if the attached device identities changed (for example, a Magic Trackpad
    /// reconnecting or a built-in SPI trackpad re-enumerating after wake).
    func reattachIfNeeded() {
        guard isRunning, let createList = fnCreateList else { return }
        let liveIDs = (createList()?.takeRetainedValue()).map { extractDeviceIDs(from: $0) } ?? []
        if liveIDs.isEmpty || liveIDs != attachedDeviceIDs {
            recognizerLock.withLock { recognizer.reset() }
            if !attachDevices() {
                scheduleReattach(delay: 0.8, retryStep: 1)
            }
        }
    }

    private func extractDeviceIDs(from list: CFArray) -> [UInt64] {
        let count = CFArrayGetCount(list)
        var ids: [UInt64] = []
        ids.reserveCapacity(count)
        for idx in 0..<count {
            guard let raw = CFArrayGetValueAtIndex(list, idx) else { continue }
            let dev = UnsafeMutableRawPointer(mutating: raw)
            var devID: UInt64 = 0
            if let getID = fnGetDeviceID, getID(dev, &devID) == 0, devID != 0 {
                ids.append(devID)
            } else {
                ids.append(UInt64(UInt(bitPattern: dev)))
            }
        }
        return ids
    }

    @discardableResult
    private func attachDevices() -> Bool {
        detachDevices()
        guard let createList = fnCreateList,
              let register = fnRegister,
              let start = fnStart,
              let list = createList()?.takeRetainedValue() else {
            return false
        }

        deviceListRef = list
        let count = CFArrayGetCount(list)
        var attached: [MTDeviceRef] = []
        var ids: [UInt64] = []
        attached.reserveCapacity(count)
        ids.reserveCapacity(count)
        var allStarted = count > 0

        for idx in 0..<count {
            guard let raw = CFArrayGetValueAtIndex(list, idx) else { continue }
            let dev = UnsafeMutableRawPointer(mutating: raw)
            register(dev, mtGlobalCallback)
            let err = start(dev, 0)
            if err != 0 {
                allStarted = false
            }
            attached.append(dev)
            var devID: UInt64 = 0
            if let getID = fnGetDeviceID, getID(dev, &devID) == 0, devID != 0 {
                ids.append(devID)
            } else {
                ids.append(UInt64(UInt(bitPattern: dev)))
            }
        }
        devices = attached
        attachedDeviceIDs = ids
        return !attached.isEmpty && allStarted
    }

    private func detachDevices() {
        if let unregister = fnUnregister, let stop = fnStop {
            for dev in devices {
                unregister(dev, mtGlobalCallback)
                _ = stop(dev)
            }
        }
        devices.removeAll()
        attachedDeviceIDs.removeAll()
        deviceListRef = nil
    }

    private func handleWillSleep() {
        reattachWorkItem?.cancel()
        reattachWorkItem = nil
        recognizerLock.withLock { recognizer.reset() }
        detachDevices()
        notifySystemInterrupt()
    }

    private func handleScreensDidSleep() {
        recognizerLock.withLock { recognizer.reset() }
        notifySystemInterrupt()
    }

    private func notifySystemInterrupt() {
        guard let handler = onSystemInterrupt else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                handler()
            }
        }
    }

    private func scheduleReattach(delay: TimeInterval, retryStep: Int = 0) {
        guard isRunning else { return }
        reattachWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isRunning else { return }
            self.reattachWorkItem = nil
            self.recognizerLock.withLock { self.recognizer.reset() }
            let ok = self.attachDevices()
            if !ok, retryStep < 3 {
                let nextDelay: TimeInterval = retryStep == 0 ? 1.0 : (retryStep == 1 ? 2.0 : 3.5)
                self.scheduleReattach(delay: nextDelay, retryStep: retryStep + 1)
            }
        }
        reattachWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    fileprivate func handleSamples(deviceID: UInt, _ samples: [TouchSample], timestamp: Double) {
        let event = recognizerLock.withLock {
            recognizer.process(deviceID: deviceID, touches: samples, timestamp: timestamp)
        }
        guard let event, let callback = onEvent else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                callback(event)
            }
        }
    }
}

/// Inspects macOS trackpad preferences to warn if native 3-finger horizontal swipe would conflict.
enum TrackpadPreferenceInspector {
    static func isSystemThreeFingerHorizontalSwipeEnabled() -> Bool {
        let domains = [
            "com.apple.AppleMultitouchTrackpad",
            "com.apple.driver.AppleBluetoothMultitouch.trackpad",
        ]
        for domain in domains {
            let defaults = UserDefaults(suiteName: domain)
            let horiz = defaults?.integer(forKey: "TrackpadThreeFingerHorizSwipeGesture") ?? 0
            let drag = defaults?.integer(forKey: "TrackpadThreeFingerDrag") ?? 0
            if horiz != 0 || drag != 0 {
                return true
            }
        }
        return false
    }
}
