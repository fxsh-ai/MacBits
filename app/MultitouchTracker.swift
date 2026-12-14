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
            smoothedVelocityX: Double
        )
        case ignoredUntilRelease
    }

    private var phase: Phase = .idle

    let lockDistanceX: Double
    let verticalRejectionRatio: Double
    let verticalRejectionDistance: Double
    let horizontalDominanceRatio: Double
    let minHoldDuration: Double
    let armedContactGraceDuration: Double
    let quickFlickMinDistanceX: Double

    init(
        lockDistanceX: Double = 0.024,
        verticalRejectionRatio: Double = 1.25,
        verticalRejectionDistance: Double = 0.035,
        horizontalDominanceRatio: Double = 1.15,
        minHoldDuration: Double = 0.018,
        armedContactGraceDuration: Double = 0.028,
        quickFlickMinDistanceX: Double = 0.018
    ) {
        self.lockDistanceX = lockDistanceX
        self.verticalRejectionRatio = verticalRejectionRatio
        self.verticalRejectionDistance = verticalRejectionDistance
        self.horizontalDominanceRatio = horizontalDominanceRatio
        self.minHoldDuration = minHoldDuration
        self.armedContactGraceDuration = armedContactGraceDuration
        self.quickFlickMinDistanceX = quickFlickMinDistanceX
    }

    var isTracking: Bool {
        if case .tracking = phase { return true }
        return false
    }

    mutating func reset() {
        phase = .idle
    }

    mutating func process(touches: [TouchSample], timestamp: Double) -> ThreeFingerSwipeEvent? {
        let active = touches.filter(\.isTouching)
        let count = active.count

        // Four or more fingers: native Spaces / desktop gesture, cancel immediately.
        if count >= 4 {
            let shouldCancel: Bool
            switch phase {
            case .armed, .tracking: shouldCancel = true
            case .idle, .ignoredUntilRelease: shouldCancel = false
            }
            phase = .ignoredUntilRelease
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
                if let flick = finishIfQuickArmedFlick() {
                    phase = .idle
                    return flick
                }
                // Tolerate a brief 1-2 frame 3->2->3 contact dip while armed so light fingers don't reset the swipe.
                if count == 2 {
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
                phase = .idle
                return .cancelled
            case .idle, .ignoredUntilRelease:
                return nil
            }
        }

        // Exactly 3 touching fingers: compute centroid in normalized trackpad space [0, 1].
        let cx = active.reduce(0.0) { $0 + $1.x } / 3.0
        let cy = active.reduce(0.0) { $0 + $1.y } / 3.0

        switch phase {
        case .ignoredUntilRelease:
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
                phase = .ignoredUntilRelease
                return .cancelled
            }

            // Require a brief 3-finger hold so 4-finger Space swipes landing 1->2->3->4 never lock early.
            let heldDuration = max(0, timestamp - armedTimestamp)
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
                    smoothedVelocityX: initialVel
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

        case .tracking(let startX, let lastX, let lastTimestamp, let prevVel):
            let dt = max(0.002, timestamp - lastTimestamp)
            let instVel = (cx - lastX) / dt
            // Clamp spikes from jittery timestamps, then smooth so 1-frame lift-off deceleration doesn't erase flick momentum.
            let clampedVel = max(-8.0, min(8.0, instVel))
            let smoothedVel = (prevVel * 0.65) + (clampedVel * 0.35)
            phase = .tracking(
                startX: startX,
                lastX: cx,
                lastTimestamp: timestamp,
                smoothedVelocityX: smoothedVel
            )
            return .changed(normalizedDeltaX: cx - startX, normalizedVelocityX: smoothedVel)
        }
    }

    private mutating func finishIfTracking() -> ThreeFingerSwipeEvent? {
        guard case .tracking(let startX, let lastX, _, let smoothedVel) = phase else {
            return nil
        }
        return .ended(normalizedDeltaX: lastX - startX, normalizedVelocityX: smoothedVel)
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
    private var deviceListRef: CFArray?
    private var wakeObserver: NSObjectProtocol?
    private var screenChangeObserver: NSObjectProtocol?
    private var recognizer = MultiDeviceThreeFingerRecognizer()
    private let recognizerLock = OSAllocatedUnfairLock()
    private var isRunning = false

    var onEvent: (@MainActor @Sendable (ThreeFingerSwipeEvent) -> Void)?

    private var fnCreateList: MTCreateListFn?
    private var fnRegister: MTRegisterCallbackFn?
    private var fnUnregister: MTUnregisterCallbackFn?
    private var fnStart: MTDeviceStartFn?
    private var fnStop: MTDeviceStopFn?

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
    }

    func start() {
        guard !isRunning, isFrameworkAvailable else { return }
        isRunning = true

        recognizerLock.withLock {
            recognizer.reset()
        }

        ActiveMultitouchBridge.shared.setTracker(self)

        attachDevices()

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.reattachAfterWake()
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

        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            wakeObserver = nil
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

    /// Re-scans multitouch devices if the attached count changed (for example, a Magic Trackpad pairing after launch).
    func reattachIfNeeded() {
        guard isRunning, let createList = fnCreateList else { return }
        let liveCount = (createList()?.takeRetainedValue()).map { CFArrayGetCount($0) } ?? 0
        if liveCount != devices.count {
            recognizerLock.withLock { recognizer.reset() }
            attachDevices()
        }
    }

    private func attachDevices() {
        detachDevices()
        guard let createList = fnCreateList,
              let register = fnRegister,
              let start = fnStart,
              let list = createList()?.takeRetainedValue() else {
            return
        }

        deviceListRef = list
        let count = CFArrayGetCount(list)
        var attached: [MTDeviceRef] = []
        attached.reserveCapacity(count)

        for idx in 0..<count {
            guard let raw = CFArrayGetValueAtIndex(list, idx) else { continue }
            let dev = UnsafeMutableRawPointer(mutating: raw)
            register(dev, mtGlobalCallback)
            _ = start(dev, 0)
            attached.append(dev)
        }
        devices = attached
    }

    private func detachDevices() {
        if let unregister = fnUnregister, let stop = fnStop {
            for dev in devices {
                unregister(dev, mtGlobalCallback)
                _ = stop(dev)
            }
        }
        devices.removeAll()
        deviceListRef = nil
    }

    private func reattachAfterWake() {
        guard isRunning else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.isRunning else { return }
            self.recognizerLock.withLock { self.recognizer.reset() }
            self.attachDevices()
        }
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
