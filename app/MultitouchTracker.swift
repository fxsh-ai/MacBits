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
    case began(direction: SwipeDirection, normalizedDeltaX: Double)
    case changed(normalizedDeltaX: Double, normalizedVelocityX: Double)
    case ended(normalizedDeltaX: Double, normalizedVelocityX: Double)
    case cancelled
}

/// Pure, deterministic recognizer for horizontal 3-finger trackpad swipes.
/// Rejects vertical 3-finger Mission Control gestures and 4-finger Space swipes.
struct HorizontalThreeFingerRecognizer {
    private enum Phase {
        case idle
        case armed(startX: Double, startY: Double, lastX: Double, lastTimestamp: Double)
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
    let horizontalDominanceRatio: Double

    init(
        lockDistanceX: Double = 0.022,
        verticalRejectionRatio: Double = 0.90,
        horizontalDominanceRatio: Double = 1.40
    ) {
        self.lockDistanceX = lockDistanceX
        self.verticalRejectionRatio = verticalRejectionRatio
        self.horizontalDominanceRatio = horizontalDominanceRatio
    }

    mutating func reset() {
        phase = .idle
    }

    mutating func process(touches: [TouchSample], timestamp: Double) -> ThreeFingerSwipeEvent? {
        let active = touches.filter(\.isTouching)
        let count = active.count

        // Four or more fingers: native Spaces / desktop gesture, cancel immediately.
        if count >= 4 {
            let wasTracking: Bool
            if case .tracking = phase { wasTracking = true } else { wasTracking = false }
            phase = .ignoredUntilRelease
            return wasTracking ? .cancelled : nil
        }

        if count == 0 {
            let event = finishIfTracking()
            phase = .idle
            return event
        }

        if count != 3 {
            switch phase {
            case .tracking:
                let event = finishIfTracking()
                phase = .ignoredUntilRelease
                return event
            case .armed:
                phase = .idle
                return nil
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
            phase = .armed(startX: cx, startY: cy, lastX: cx, lastTimestamp: timestamp)
            return nil

        case .armed(let startX, let startY, _, _):
            let dx = cx - startX
            let dy = cy - startY
            let absX = abs(dx)
            let absY = abs(dy)
            let dist = hypot(absX, absY)

            if dist < 0.014 {
                phase = .armed(startX: startX, startY: startY, lastX: cx, lastTimestamp: timestamp)
                return nil
            }

            if absY > absX * verticalRejectionRatio && absY >= 0.016 {
                phase = .ignoredUntilRelease
                return nil
            }

            if absX >= lockDistanceX && absX >= absY * horizontalDominanceRatio {
                let dir: SwipeDirection = dx >= 0 ? .right : .left
                phase = .tracking(
                    startX: startX,
                    lastX: cx,
                    lastTimestamp: timestamp,
                    smoothedVelocityX: 0
                )
                return .began(direction: dir, normalizedDeltaX: dx)
            }

            phase = .armed(startX: startX, startY: startY, lastX: cx, lastTimestamp: timestamp)
            return nil

        case .tracking(let startX, let lastX, let lastTimestamp, let prevVel):
            let dt = max(0.002, timestamp - lastTimestamp)
            let instVel = (cx - lastX) / dt
            // Clamp spikes from jittery timestamps, then smooth lightly for natural release momentum.
            let clampedVel = max(-8.0, min(8.0, instVel))
            let smoothedVel = (prevVel * 0.55) + (clampedVel * 0.45)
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

    /// Decides whether a released gesture should commit a layer transition or spring back.
    static func shouldCommit(
        translationPoints: CGFloat,
        velocityPointsPerSec: CGFloat,
        initialDirection: SwipeDirection,
        distanceThreshold: CGFloat = 115,
        projectedThreshold: CGFloat = 145,
        flickVelocityThreshold: CGFloat = 340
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
    static let shared = ActiveMultitouchBridge()
    private let lock = OSAllocatedUnfairLock<((([TouchSample], Double) -> Void)?)>(initialState: nil)

    func setHandler(_ handler: (([TouchSample], Double) -> Void)?) {
        lock.withLock { $0 = handler }
    }

    func dispatch(touches: [TouchSample], timestamp: Double) {
        let handler = lock.withLock { $0 }
        handler?(touches, timestamp)
    }
}

private let mtGlobalCallback: MTContactCallback = { _, rawTouchPtr, count, timestamp, _ in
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
    ActiveMultitouchBridge.shared.dispatch(touches: samples, timestamp: timestamp)
    return 0
}

final class MultitouchTracker {
    private var frameworkHandle: UnsafeMutableRawPointer?
    private var devices: [MTDeviceRef] = []
    private var deviceListRef: CFArray?
    private var wakeObserver: NSObjectProtocol?
    private var screenChangeObserver: NSObjectProtocol?
    private var recognizer = HorizontalThreeFingerRecognizer()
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

        ActiveMultitouchBridge.shared.setHandler { [weak self] samples, timestamp in
            self?.handleSamples(samples, timestamp: timestamp)
        }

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

        ActiveMultitouchBridge.shared.setHandler(nil)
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

    private func handleSamples(_ samples: [TouchSample], timestamp: Double) {
        let event = recognizerLock.withLock {
            recognizer.process(touches: samples, timestamp: timestamp)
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
