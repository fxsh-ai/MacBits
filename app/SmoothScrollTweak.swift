import AppKit
import CoreGraphics
import Foundation
import QuartzCore
import os

/// Thread-safe `CGEventTap` + on-demand 120Hz scroll driver for `SmoothScrollTweak`.
///
/// Hooks ONLY `.scrollWheel` events and suspends its frame timer completely while idle,
/// keeping background CPU usage at 0% when not scrolling.
private final class SmoothScrollRuntime: @unchecked Sendable {
    private struct LockedState {
        var settings: SmoothScrollSettings
        var engine = SmoothScrollEngine()
        var tap: CFMachPort?
        var lastFrameTime: Double = 0
        var lastFlags: CGEventFlags = []
        var remainderY: Double = 0
        var remainderX: Double = 0
        var timerRunning: Bool = false
    }

    static let syntheticEventTag: Int64 = 0x4D42_5453_5343_524C
    private static let frameIntervalNanos: Int = 8_333_333 // 120Hz

    private let lock: OSAllocatedUnfairLock<LockedState>
    private let timerQueue = DispatchQueue(label: "com.macbits.smoothscroll.driver", qos: .userInteractive)
    private let lifecycleLock = NSLock()

    private var runLoopThread: Thread?
    private var tapRunLoop: CFRunLoop?
    private var runLoopSource: CFRunLoopSource?
    private var frameTimer: DispatchSourceTimer?
    private var isStarted = false

    init(settings: SmoothScrollSettings) {
        self.lock = OSAllocatedUnfairLock(initialState: LockedState(settings: settings.clamped()))
    }

    deinit {
        stop()
    }

    var isRunning: Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return isStarted && lock.withLock { $0.tap != nil }
    }

    func updateSettings(_ settings: SmoothScrollSettings) {
        lock.withLock { state in
            state.settings = settings.clamped()
        }
    }

    @discardableResult
    func start() -> Bool {
        lifecycleLock.lock()
        if isStarted {
            let active = lock.withLock { $0.tap != nil }
            lifecycleLock.unlock()
            return active
        }
        lifecycleLock.unlock()

        let mask: CGEventMask = (1 << CGEventType.scrollWheel.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let createdTap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: smoothScrollEventTapCallback,
            userInfo: refcon
        ) ?? CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: smoothScrollEventTapCallback,
            userInfo: refcon
        )

        guard let tap = createdTap else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)

        lock.withLock { state in
            state.tap = tap
            state.remainderY = 0
            state.remainderX = 0
            state.timerRunning = false
            _ = state.engine.cancel()
        }

        let ready = DispatchSemaphore(value: 0)
        // Strongly capture `self` for the lifetime of the run loop so `smoothScrollEventTapCallback`'s
        // unretained `userInfo` stays valid until `CFRunLoopRun()` exits in `stop()`.
        let thread = Thread {
            let rl = CFRunLoopGetCurrent()
            CFRunLoopAddSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)

            self.lifecycleLock.lock()
            self.tapRunLoop = rl
            self.runLoopSource = source
            self.isStarted = true
            self.lifecycleLock.unlock()

            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "com.macbits.smoothscroll.tap"
        thread.qualityOfService = .userInteractive

        lifecycleLock.lock()
        runLoopThread = thread
        lifecycleLock.unlock()

        thread.start()
        ready.wait()
        return true
    }

    func stop() {
        lifecycleLock.lock()
        let rl = tapRunLoop
        let src = runLoopSource
        let timer = frameTimer
        tapRunLoop = nil
        runLoopSource = nil
        runLoopThread = nil
        frameTimer = nil
        isStarted = false
        lifecycleLock.unlock()

        timer?.cancel()

        let (tap, cancelEvents, flags) = lock.withLock { state -> (CFMachPort?, [SmoothScrollFrameEvent], CGEventFlags) in
            let currentTap = state.tap
            state.tap = nil
            state.timerRunning = false
            state.remainderY = 0
            state.remainderX = 0
            let events = state.engine.cancel()
            return (currentTap, events, state.lastFlags)
        }

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let rl {
            if let src { CFRunLoopRemoveSource(rl, src, .commonModes) }
            CFRunLoopStop(rl)
        }
        postFrameEvents(cancelEvents, baseFlags: flags)
    }

    func reenableTapIfNeeded() {
        let (cancelEvents, flags) = lock.withLock { state -> ([SmoothScrollFrameEvent], CGEventFlags) in
            if let tap = state.tap, !CGEvent.tapIsEnabled(tap: tap) {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            state.remainderY = 0
            state.remainderX = 0
            return (state.engine.cancel(), state.lastFlags)
        }
        stopFrameTimer()
        postFrameEvents(cancelEvents, baseFlags: flags)
    }

    fileprivate func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let (cancelEvents, flags) = lock.withLock { state -> ([SmoothScrollFrameEvent], CGEventFlags) in
                if let tap = state.tap {
                    CGEvent.tapEnable(tap: tap, enable: true)
                }
                state.remainderY = 0
                state.remainderX = 0
                return (state.engine.cancel(), state.lastFlags)
            }
            stopFrameTimer()
            postFrameEvents(cancelEvents, baseFlags: flags)
            return Unmanaged.passUnretained(event)
        }

        guard type == .scrollWheel else {
            return Unmanaged.passUnretained(event)
        }

        if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticEventTag {
            return Unmanaged.passUnretained(event)
        }

        let flags = event.flags
        let input = SmoothScrollInput(
            deltaY: Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1)),
            deltaX: Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis2)),
            isContinuous: event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0,
            scrollPhase: event.getIntegerValueField(.scrollWheelEventScrollPhase),
            momentumPhase: event.getIntegerValueField(.scrollWheelEventMomentumPhase),
            isZoomModifierPressed: flags.contains(.maskCommand) || flags.contains(.maskControl),
            isShiftPressed: flags.contains(.maskShift)
        )

        guard SmoothScrollEngine.shouldIntercept(input) else {
            // If the user switches to a trackpad or zoom modifier mid-coast, stop any mouse inertia.
            let shouldCancel = lock.withLock { !$0.engine.isIdle }
            if shouldCancel {
                let (cancelEvents, prevFlags) = lock.withLock { state -> ([SmoothScrollFrameEvent], CGEventFlags) in
                    state.remainderY = 0
                    state.remainderX = 0
                    return (state.engine.cancel(), state.lastFlags)
                }
                stopFrameTimer()
                postFrameEvents(cancelEvents, baseFlags: prevFlags)
            }
            return Unmanaged.passUnretained(event)
        }

        let now = CACurrentMediaTime()
        let needsTimerStart = lock.withLock { state -> Bool in
            state.lastFlags = flags
            state.engine.enqueue(input, settings: state.settings, now: now)
            if !state.timerRunning {
                state.timerRunning = true
                state.lastFrameTime = now - (1.0 / 120.0)
                return true
            }
            return false
        }

        if needsTimerStart {
            startFrameTimer()
        }

        return nil
    }

    private func startFrameTimer() {
        lifecycleLock.lock()
        guard isStarted else {
            lifecycleLock.unlock()
            lock.withLock { $0.timerRunning = false }
            return
        }
        frameTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: timerQueue)
        timer.schedule(
            deadline: .now(),
            repeating: .nanoseconds(Self.frameIntervalNanos),
            leeway: .microseconds(500)
        )
        timer.setEventHandler { [weak self] in
            self?.tickFrame()
        }
        frameTimer = timer
        lifecycleLock.unlock()
        timer.resume()
    }

    private func stopFrameTimer(force: Bool = true) {
        lifecycleLock.lock()
        let timerToCancel: DispatchSourceTimer? = lock.withLock { state in
            if !force && !state.engine.isIdle {
                return nil
            }
            state.timerRunning = false
            let t = frameTimer
            frameTimer = nil
            return t
        }
        lifecycleLock.unlock()
        timerToCancel?.cancel()
    }

    private func tickFrame() {
        let now = CACurrentMediaTime()
        let (events, flags, becameIdle) = lock.withLock { state -> ([SmoothScrollFrameEvent], CGEventFlags, Bool) in
            let dt = now - state.lastFrameTime
            state.lastFrameTime = now
            let out = state.engine.step(dt: dt, settings: state.settings, now: now)
            let idle = state.engine.isIdle
            if idle {
                state.remainderY = 0
                state.remainderX = 0
            }
            return (out, state.lastFlags, idle)
        }

        if becameIdle {
            stopFrameTimer(force: false)
        }

        postFrameEvents(events, baseFlags: flags)
    }

    private func postFrameEvents(_ events: [SmoothScrollFrameEvent], baseFlags: CGEventFlags) {
        guard !events.isEmpty else { return }

        for frame in events {
            let (intY, intX): (Int32, Int32) = lock.withLock { state in
                if frame.deltaY == 0 && frame.deltaX == 0 {
                    return (0, 0)
                }
                state.remainderY += frame.deltaY
                state.remainderX += frame.deltaX
                let iy = Int32(state.remainderY.rounded(.towardZero))
                let ix = Int32(state.remainderX.rounded(.towardZero))
                state.remainderY -= Double(iy)
                state.remainderX -= Double(ix)
                return (iy, ix)
            }

            // Skip emitting a pure mid-motion frame if sub-pixel rounding yielded 0px,
            // while always emitting phase lifecycle events (began, ended, cancelled, momentum begin/end).
            let isLifecyclePhase =
                frame.scrollPhase == SmoothScrollEngine.scrollPhaseBegan
                || frame.scrollPhase == SmoothScrollEngine.scrollPhaseEnded
                || frame.scrollPhase == SmoothScrollEngine.scrollPhaseCancelled
                || frame.momentumPhase == SmoothScrollEngine.momentumPhaseBegin
                || frame.momentumPhase == SmoothScrollEngine.momentumPhaseEnd

            if !isLifecyclePhase && intY == 0 && intX == 0 && abs(frame.deltaY) < 0.01 && abs(frame.deltaX) < 0.01 {
                continue
            }

            guard let cgEvent = CGEvent(
                scrollWheelEvent2Source: nil,
                units: .pixel,
                wheelCount: 2,
                wheel1: intY,
                wheel2: intX,
                wheel3: 0
            ) else {
                continue
            }

            var postFlags = baseFlags
            if frame.consumedShift {
                postFlags.remove(.maskShift)
            }
            cgEvent.flags = postFlags
            cgEvent.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
            cgEvent.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cgEvent.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(intY))
            cgEvent.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(intX))
            cgEvent.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: frame.deltaY)
            cgEvent.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: frame.deltaX)
            cgEvent.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(frame.scrollPhase))
            cgEvent.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(frame.momentumPhase))
            cgEvent.post(tap: .cgSessionEventTap)
        }
    }
}

private let smoothScrollEventTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
    guard let userInfo else {
        return Unmanaged.passUnretained(event)
    }
    let runtime = Unmanaged<SmoothScrollRuntime>.fromOpaque(userInfo).takeUnretainedValue()
    return runtime.handleEvent(type: type, event: event)
}

/// Coordinates trackpad-style smooth scrolling for standard mouse scroll wheels.
@MainActor
final class SmoothScrollTweak: ObservableObject {
    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledDefaultsKey)
            if isEnabled {
                start()
            } else {
                stop()
            }
        }
    }

    @Published var settings: SmoothScrollSettings {
        didSet {
            let clamped = settings.clamped()
            if clamped != settings {
                settings = clamped
                return
            }
            Self.saveSettings(clamped)
            tapRuntime?.updateSettings(clamped)
        }
    }

    @Published private(set) var eventTapActive: Bool = false
    @Published private(set) var conflictingScrollHelperName: String?

    private static let enabledDefaultsKey = "macbits.smoothScroll.enabled"
    private static let settingsDefaultsKey = "macbits.smoothScroll.settings.v1"

    private var tapRuntime: SmoothScrollRuntime?
    private var wakeObserver: NSObjectProtocol?

    init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.enabledDefaultsKey) == nil {
            defaults.set(true, forKey: Self.enabledDefaultsKey)
        }
        self.isEnabled = defaults.bool(forKey: Self.enabledDefaultsKey)
        self.settings = Self.loadSettings()
        self.conflictingScrollHelperName = Self.detectCompetingScrollHelper()

        if isEnabled {
            start()
        }
    }

    deinit {
        tapRuntime?.stop()
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
    }

    var isDefaultSettings: Bool {
        settings == .default
    }

    func resetToDefaults() {
        settings = .default
    }

    func start() {
        stop()
        guard WindowRaiser.isAccessibilityGranted() else {
            eventTapActive = false
            return
        }

        let runtime = SmoothScrollRuntime(settings: settings)
        let started = runtime.start()
        if started {
            tapRuntime = runtime
            eventTapActive = true
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.tapRuntime?.reenableTapIfNeeded()
                }
            }
        } else {
            eventTapActive = false
        }
    }

    func stop() {
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            wakeObserver = nil
        }
        tapRuntime?.stop()
        tapRuntime = nil
        eventTapActive = false
    }

    func refreshStatus() {
        conflictingScrollHelperName = Self.detectCompetingScrollHelper()
        guard isEnabled else {
            eventTapActive = false
            return
        }
        if !WindowRaiser.isAccessibilityGranted() {
            if tapRuntime != nil {
                stop()
            }
            eventTapActive = false
            return
        }
        if let runtime = tapRuntime, runtime.isRunning {
            eventTapActive = true
        } else {
            start()
        }
    }

    private static func detectCompetingScrollHelper() -> String? {
        let knownHelpers: [(match: String, display: String)] = [
            ("com.caldis.Mos", "Mos"),
            ("com.nuebling.mac-mouse-fix", "Mac Mouse Fix"),
            ("com.lujjjh.LinearMouse", "LinearMouse"),
            ("jp.plentycom.app.SteerMouse", "SteerMouse"),
            ("com.logi.optionsplus", "Logi Options+"),
        ]
        for app in NSWorkspace.shared.runningApplications {
            let bundle = app.bundleIdentifier ?? ""
            let name = app.localizedName ?? ""
            for helper in knownHelpers {
                if bundle.localizedCaseInsensitiveContains(helper.match)
                    || name.localizedCaseInsensitiveContains(helper.display) {
                    return helper.display
                }
            }
        }
        return nil
    }

    // MARK: - Settings Persistence

    nonisolated static func encodeSettings(_ settings: SmoothScrollSettings) -> Data? {
        try? JSONEncoder().encode(settings.clamped())
    }

    nonisolated static func decodeSettings(from data: Data) -> SmoothScrollSettings? {
        try? JSONDecoder().decode(SmoothScrollSettings.self, from: data).clamped()
    }

    private static func loadSettings() -> SmoothScrollSettings {
        guard let data = UserDefaults.standard.data(forKey: settingsDefaultsKey),
              let decoded = decodeSettings(from: data) else {
            return .default
        }
        return decoded
    }

    private static func saveSettings(_ settings: SmoothScrollSettings) {
        if let data = encodeSettings(settings) {
            UserDefaults.standard.set(data, forKey: settingsDefaultsKey)
        }
    }
}
