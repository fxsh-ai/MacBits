import AppKit
import ColorSync
import CoreGraphics
import Darwin
import Foundation
import QuartzCore

private typealias IOHIDEventCreateFn = @convention(c) (
    CFAllocator?,
    UInt32,
    UInt64,
    UInt32
) -> UnsafeMutableRawPointer?
private typealias IOHIDEventSetIntegerValueFn = @convention(c) (
    UnsafeMutableRawPointer,
    UInt32,
    Int
) -> Void
private typealias IOHIDEventSetDoubleValueFn = @convention(c) (
    UnsafeMutableRawPointer,
    UInt32,
    Double
) -> Void
private typealias IOHIDEventAppendEventFn = @convention(c) (
    UnsafeMutableRawPointer,
    UnsafeMutableRawPointer,
    UInt32
) -> Void
private typealias SLEventSetIOHIDEventFn = @convention(c) (
    CGEvent,
    UnsafeMutableRawPointer
) -> Void
private typealias SLSMainConnectionIDFn = @convention(c) () -> Int32
private typealias SLSCopyManagedDisplaySpacesFn = @convention(c) (Int32) -> Unmanaged<CFArray>?
private typealias CoreDockSendNotificationFn = @convention(c) (CFString, UnsafeMutableRawPointer?) -> Void
private typealias CGEventSetTypeFn = @convention(c) (CGEvent, UInt32) -> Void

/// Synthesizes native macOS DockSwipe trackpad gestures (Spaces, Mission Control, App Exposé),
/// discrete Dock triggers, navigation swipes, and tagged pass-through mouse clicks.
/// Must run on `@MainActor` because macOS 27 drops `IOHIDEvent` DockSwipes posted from background threads.
@MainActor
final class DockSwipeSynthesizer {
    private static let kIOHIDEventTypeVelocity: UInt32 = 9
    private static let kIOHIDEventTypeNavigationSwipe: Int64 = 16
    private static let kIOHIDEventTypeDockSwipe: UInt32 = 23
    private static let kIOHIDGestureFlavorDockPrimary: Int = 3

    private static let kIOHIDEventPhaseBegan: UInt32 = 1 << 0
    private static let kIOHIDEventPhaseChanged: UInt32 = 1 << 1
    private static let kIOHIDEventPhaseEnded: UInt32 = 1 << 2
    private static let kIOHIDEventPhaseCancelled: UInt32 = 1 << 3
    private static let kIOHIDEventOptionPhaseShift: UInt32 = 24

    private static let fieldDockSwipeMotion: UInt32 = (kIOHIDEventTypeDockSwipe << 16) | 1
    private static let fieldDockSwipeProgress: UInt32 = (kIOHIDEventTypeDockSwipe << 16) | 2
    private static let fieldDockSwipeFlavor: UInt32 = (kIOHIDEventTypeDockSwipe << 16) | 5
    private static let fieldVelocityX: UInt32 = (kIOHIDEventTypeVelocity << 16) | 0
    private static let fieldVelocityY: UInt32 = (kIOHIDEventTypeVelocity << 16) | 1
    private static let fieldVelocityZ: UInt32 = (kIOHIDEventTypeVelocity << 16) | 2

    private struct ActiveSwipe {
        let axis: DockSwipeAxis
        let screenSize: CGSize
        let spaceCount: Int
        var originOffset: Double = 0
        var lastNonZeroDelta: Double = 0
        var lastTimestamp: Double = 0
        var smoothedVelocity: Double = 0
    }

    private var ioKitHandle: UnsafeMutableRawPointer?
    private var skyLightHandle: UnsafeMutableRawPointer?
    private var appServicesHandle: UnsafeMutableRawPointer?
    private var coreGraphicsHandle: UnsafeMutableRawPointer?

    private var fnIOHIDEventCreate: IOHIDEventCreateFn?
    private var fnIOHIDEventSetInteger: IOHIDEventSetIntegerValueFn?
    private var fnIOHIDEventSetDouble: IOHIDEventSetDoubleValueFn?
    private var fnIOHIDEventAppend: IOHIDEventAppendEventFn?
    private var fnSLEventSetIOHIDEvent: SLEventSetIOHIDEventFn?
    private var fnSLSMainConnectionID: SLSMainConnectionIDFn?
    private var fnSLSCopyManagedDisplaySpaces: SLSCopyManagedDisplaySpacesFn?
    private var fnCoreDockSendNotification: CoreDockSendNotificationFn?
    private var fnCGEventSetType: CGEventSetTypeFn?

    private var activeSwipe: ActiveSwipe?
    private var endRetryWorkItem: DispatchWorkItem?
    private var cachedSpaceCountByDisplay: [CGDirectDisplayID: Int] = [:]
    private var spaceObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?

    init() {
        loadSymbols()
        refreshCachedSpaceCounts()
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshCachedSpaceCounts()
            }
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshCachedSpaceCounts()
            }
        }
    }

    deinit {
        endRetryWorkItem?.cancel()
        if let obs = spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let h = ioKitHandle { dlclose(h) }
        if let h = skyLightHandle { dlclose(h) }
        if let h = appServicesHandle { dlclose(h) }
        if let h = coreGraphicsHandle { dlclose(h) }
    }

    private func loadSymbols() {
        if let h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) {
            ioKitHandle = h
            fnIOHIDEventCreate = dlsym(h, "IOHIDEventCreate").map { unsafeBitCast($0, to: IOHIDEventCreateFn.self) }
            fnIOHIDEventSetInteger = dlsym(h, "IOHIDEventSetIntegerValue").map { unsafeBitCast($0, to: IOHIDEventSetIntegerValueFn.self) }
            fnIOHIDEventSetDouble = dlsym(h, "IOHIDEventSetDoubleValue").map { unsafeBitCast($0, to: IOHIDEventSetDoubleValueFn.self) }
            fnIOHIDEventAppend = dlsym(h, "IOHIDEventAppendEvent").map { unsafeBitCast($0, to: IOHIDEventAppendEventFn.self) }
        }
        if let h = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY) {
            skyLightHandle = h
            fnSLEventSetIOHIDEvent = dlsym(h, "SLEventSetIOHIDEvent").map { unsafeBitCast($0, to: SLEventSetIOHIDEventFn.self) }
            fnSLSMainConnectionID = dlsym(h, "SLSMainConnectionID").map { unsafeBitCast($0, to: SLSMainConnectionIDFn.self) }
            fnSLSCopyManagedDisplaySpaces = dlsym(h, "SLSCopyManagedDisplaySpaces").map { unsafeBitCast($0, to: SLSCopyManagedDisplaySpacesFn.self) }
        }
        if let h = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY) {
            appServicesHandle = h
            fnCoreDockSendNotification = dlsym(h, "CoreDockSendNotification").map { unsafeBitCast($0, to: CoreDockSendNotificationFn.self) }
        }
        if let h = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY) {
            coreGraphicsHandle = h
            fnCGEventSetType = dlsym(h, "CGEventSetType").map { unsafeBitCast($0, to: CGEventSetTypeFn.self) }
        }
    }

    private var usesModernIOHIDPath: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
            && fnIOHIDEventCreate != nil
            && fnIOHIDEventSetInteger != nil
            && fnIOHIDEventSetDouble != nil
            && fnSLEventSetIOHIDEvent != nil
    }

    // MARK: - Continuous DockSwipe Session

    func beginSwipe(
        axis: DockSwipeAxis,
        deltaX: CGFloat,
        deltaY: CGFloat,
        at location: CGPoint = .zero,
        naturalHorizontal: Bool
    ) {
        cancelEndRetry()
        let displayID = activeDisplayID(at: location)
        let screenSize = CGDisplayBounds(displayID).size
        let safeSize = (screenSize.width >= 320 && screenSize.height >= 320)
            ? screenSize
            : CGSize(width: 1440, height: 900)
        let spaceCount = spaceCountForDisplay(displayID)

        let initialDelta = DockSwipeMath.dockSwipeDelta(
            axis: axis,
            deltaX: deltaX,
            deltaY: deltaY,
            screenSize: safeSize,
            spaceCount: spaceCount,
            naturalHorizontal: naturalHorizontal
        )

        let session = ActiveSwipe(
            axis: axis,
            screenSize: safeSize,
            spaceCount: spaceCount,
            originOffset: initialDelta,
            lastNonZeroDelta: initialDelta,
            lastTimestamp: CACurrentMediaTime(),
            smoothedVelocity: 0
        )
        activeSwipe = session

        let (e30, e29) = buildDockSwipeEvents(
            axis: axis,
            phase: Self.kIOHIDEventPhaseBegan,
            originOffset: session.originOffset,
            exitSpeed: 0
        )
        postDockSwipePair(e30: e30, e29: e29)
    }

    func updateSwipe(deltaX: CGFloat, deltaY: CGFloat, naturalHorizontal: Bool) {
        guard var session = activeSwipe else { return }
        let delta = DockSwipeMath.dockSwipeDelta(
            axis: session.axis,
            deltaX: deltaX,
            deltaY: deltaY,
            screenSize: session.screenSize,
            spaceCount: session.spaceCount,
            naturalHorizontal: naturalHorizontal
        )
        guard abs(delta) > 0.000001 else { return }

        let now = CACurrentMediaTime()
        let dt = max(0.004, now - session.lastTimestamp)
        let instVel = max(-12.0, min(12.0, delta / dt))
        session.smoothedVelocity = session.smoothedVelocity * 0.5 + instVel * 0.5
        session.lastTimestamp = now
        session.originOffset += delta
        session.lastNonZeroDelta = delta
        activeSwipe = session

        let (e30, e29) = buildDockSwipeEvents(
            axis: session.axis,
            phase: Self.kIOHIDEventPhaseChanged,
            originOffset: session.originOffset,
            exitSpeed: 0
        )
        postDockSwipePair(e30: e30, e29: e29)
    }

    func endSwipe(cancelled: Bool) {
        guard let session = activeSwipe else { return }
        activeSwipe = nil

        let phase: UInt32 = cancelled ? Self.kIOHIDEventPhaseCancelled : Self.kIOHIDEventPhaseEnded
        // Rate-independent exit speed derived from smoothed progress/sec; guarantee brisk short flicks
        // carry enough exit momentum for Dock to finish cleanly instead of hesitating halfway.
        var exitSpeed = session.smoothedVelocity * 2.0
        if !cancelled && abs(session.originOffset) >= 0.08 && abs(session.smoothedVelocity) >= 0.55 {
            let sign: Double = session.originOffset >= 0 ? 1.0 : -1.0
            if abs(exitSpeed) < 2.8 {
                exitSpeed = sign * 2.8
            }
        }
        let (e30, e29) = buildDockSwipeEvents(
            axis: session.axis,
            phase: phase,
            originOffset: session.originOffset,
            exitSpeed: exitSpeed
        )
        postDockSwipePair(e30: e30, e29: e29)

        // On pre-macOS 27, retry the End/Cancel event once after 180ms in case WindowServer dropped it.
        // On macOS 27+, sending a duplicate End event wedges Dock's gesture state machine.
        cancelEndRetry()
        if !usesModernIOHIDPath {
            let retry = DispatchWorkItem { [weak self] in
                self?.postDockSwipePair(e30: e30, e29: e29)
            }
            endRetryWorkItem = retry
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: retry)
        }
    }

    func cancelAll() {
        cancelEndRetry()
        if activeSwipe != nil {
            endSwipe(cancelled: true)
            cancelEndRetry()
        }
    }

    private func cancelEndRetry() {
        endRetryWorkItem?.cancel()
        endRetryWorkItem = nil
    }

    // MARK: - Discrete Native macOS Actions

    func triggerMissionControl() {
        fnCoreDockSendNotification?("com.apple.expose.awake" as CFString, nil)
    }

    func triggerAppExpose() {
        fnCoreDockSendNotification?("com.apple.expose.front.awake" as CFString, nil)
    }

    func triggerShowDesktop() {
        fnCoreDockSendNotification?("com.apple.showdesktop.awake" as CFString, nil)
    }

    func triggerSpaceSwitch(direction: SwipeDirection) {
        cancelEndRetry()
        // A positive originOffset in natural convention slides the right space in; negative slides the left space in.
        let sign: Double = (direction == .right) ? 1.0 : -1.0
        let progress = sign * 0.55
        let exitSpeed = sign * 4.5

        let began = buildDockSwipeEvents(
            axis: .horizontal,
            phase: Self.kIOHIDEventPhaseBegan,
            originOffset: sign * 0.15,
            exitSpeed: 0
        )
        let changed = buildDockSwipeEvents(
            axis: .horizontal,
            phase: Self.kIOHIDEventPhaseChanged,
            originOffset: progress,
            exitSpeed: 0
        )
        let ended = buildDockSwipeEvents(
            axis: .horizontal,
            phase: Self.kIOHIDEventPhaseEnded,
            originOffset: progress,
            exitSpeed: exitSpeed
        )

        postDockSwipePair(e30: began.e30, e29: began.e29)
        postDockSwipePair(e30: changed.e30, e29: changed.e29)
        postDockSwipePair(e30: ended.e30, e29: ended.e29)
    }

    func triggerBrowserNavigation(back: Bool) {
        guard let event = CGEvent(source: nil) else { return }
        // Native trackpad NavigationSwipe: Back = swipe right (2), Forward = swipe left (1).
        let swipeMask: Int64 = back ? 2 : 1
        event.setIntegerValueField(CGEventField(rawValue: 55)!, value: 29)
        event.setIntegerValueField(CGEventField(rawValue: 110)!, value: Self.kIOHIDEventTypeNavigationSwipe)
        event.setIntegerValueField(CGEventField(rawValue: 132)!, value: Int64(Self.kIOHIDEventPhaseBegan))
        event.setIntegerValueField(CGEventField(rawValue: 115)!, value: swipeMask)
        event.post(tap: .cgSessionEventTap)

        event.setIntegerValueField(CGEventField(rawValue: 115)!, value: 0)
        event.setIntegerValueField(CGEventField(rawValue: 132)!, value: Int64(Self.kIOHIDEventPhaseEnded))
        event.post(tap: .cgSessionEventTap)
    }

    /// Re-emits a normal hardware mouse click tagged with `syntheticTag` so our CGEventTap lets it pass through.
    func postSyntheticMouseClick(buttonNumber: Int64, at location: CGPoint, syntheticTag: Int64) {
        let cgButton = CGMouseButton(rawValue: UInt32(max(0, buttonNumber))) ?? .center
        guard let down = CGEvent(
            mouseEventSource: nil,
            mouseType: .otherMouseDown,
            mouseCursorPosition: location,
            mouseButton: cgButton
        ),
        let up = CGEvent(
            mouseEventSource: nil,
            mouseType: .otherMouseUp,
            mouseCursorPosition: location,
            mouseButton: cgButton
        ) else {
            return
        }

        down.setIntegerValueField(.mouseEventButtonNumber, value: buttonNumber)
        down.setIntegerValueField(.eventSourceUserData, value: syntheticTag)
        up.setIntegerValueField(.mouseEventButtonNumber, value: buttonNumber)
        up.setIntegerValueField(.eventSourceUserData, value: syntheticTag)

        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
    }

    // MARK: - Event Construction (macOS 27+ IOHIDEvent & macOS 14-26 Legacy Fields)

    private func buildDockSwipeEvents(
        axis: DockSwipeAxis,
        phase: UInt32,
        originOffset: Double,
        exitSpeed: Double
    ) -> (e30: CGEvent?, e29: CGEvent?) {
        if usesModernIOHIDPath {
            return (
                buildModernDockSwipeEvent(axis: axis, phase: phase, originOffset: originOffset, exitSpeed: exitSpeed),
                nil
            )
        }
        return buildLegacyDockSwipeEvents(axis: axis, phase: phase, originOffset: originOffset, exitSpeed: exitSpeed)
    }

    private func buildModernDockSwipeEvent(
        axis: DockSwipeAxis,
        phase: UInt32,
        originOffset: Double,
        exitSpeed: Double
    ) -> CGEvent? {
        guard let createHID = fnIOHIDEventCreate,
              let setInt = fnIOHIDEventSetInteger,
              let setDouble = fnIOHIDEventSetDouble,
              let setHIDOnEvent = fnSLEventSetIOHIDEvent,
              let setType = fnCGEventSetType,
              let cgEvent = CGEvent(source: nil)
        else {
            return nil
        }

        let options = phase << Self.kIOHIDEventOptionPhaseShift
        guard let hidEvent = createHID(nil, Self.kIOHIDEventTypeDockSwipe, 0, options) else {
            return nil
        }
        defer { Unmanaged<AnyObject>.fromOpaque(hidEvent).release() }

        // macOS 27 applies device natural-direction inversion internally, so flip the pre-inverted offset.
        let progress = -originOffset
        setInt(hidEvent, Self.fieldDockSwipeMotion, Int(axis.rawValue))
        setInt(hidEvent, Self.fieldDockSwipeFlavor, Self.kIOHIDGestureFlavorDockPrimary)
        setDouble(hidEvent, Self.fieldDockSwipeProgress, progress)

        if (phase == Self.kIOHIDEventPhaseEnded || phase == Self.kIOHIDEventPhaseCancelled),
           let appendHID = fnIOHIDEventAppend,
           let velocityEvent = createHID(nil, Self.kIOHIDEventTypeVelocity, 0, 0) {
            setDouble(velocityEvent, Self.fieldVelocityX, exitSpeed)
            setDouble(velocityEvent, Self.fieldVelocityY, exitSpeed)
            setDouble(velocityEvent, Self.fieldVelocityZ, 0.0)
            appendHID(hidEvent, velocityEvent, 0)
            Unmanaged<AnyObject>.fromOpaque(velocityEvent).release()
        }

        setType(cgEvent, 30)
        setHIDOnEvent(cgEvent, hidEvent)
        return cgEvent
    }

    private func buildLegacyDockSwipeEvents(
        axis: DockSwipeAxis,
        phase: UInt32,
        originOffset: Double,
        exitSpeed: Double
    ) -> (e30: CGEvent?, e29: CGEvent?) {
        guard let e29 = CGEvent(source: nil), let e30 = CGEvent(source: nil) else {
            return (nil, nil)
        }

        let magic41 = 33231.0
        e29.setDoubleValueField(CGEventField(rawValue: 55)!, value: 29.0)
        e29.setDoubleValueField(CGEventField(rawValue: 41)!, value: magic41)

        e30.setDoubleValueField(CGEventField(rawValue: 55)!, value: 30.0)
        e30.setDoubleValueField(CGEventField(rawValue: 110)!, value: Double(Self.kIOHIDEventTypeDockSwipe))
        e30.setDoubleValueField(CGEventField(rawValue: 132)!, value: Double(phase))
        e30.setDoubleValueField(CGEventField(rawValue: 134)!, value: Double(phase))
        e30.setDoubleValueField(CGEventField(rawValue: 124)!, value: originOffset)

        let floatBits = Int64(Float32(originOffset).bitPattern)
        e30.setIntegerValueField(CGEventField(rawValue: 135)!, value: floatBits)
        e30.setDoubleValueField(CGEventField(rawValue: 41)!, value: magic41)

        let encodedAxis: Double = (axis == .horizontal)
            ? 1.401298464324817e-45
            : 2.802596928649634e-45
        e30.setDoubleValueField(CGEventField(rawValue: 119)!, value: encodedAxis)
        e30.setDoubleValueField(CGEventField(rawValue: 139)!, value: encodedAxis)
        e30.setDoubleValueField(CGEventField(rawValue: 123)!, value: Double(axis.rawValue))
        e30.setDoubleValueField(CGEventField(rawValue: 165)!, value: Double(axis.rawValue))
        e30.setIntegerValueField(CGEventField(rawValue: 136)!, value: 1)

        if phase == Self.kIOHIDEventPhaseEnded || phase == Self.kIOHIDEventPhaseCancelled {
            e30.setDoubleValueField(CGEventField(rawValue: 129)!, value: exitSpeed)
            e30.setDoubleValueField(CGEventField(rawValue: 130)!, value: exitSpeed)
        }

        return (e30, e29)
    }

    private func postDockSwipePair(e30: CGEvent?, e29: CGEvent?) {
        e30?.post(tap: .cgSessionEventTap)
        e29?.post(tap: .cgSessionEventTap)
    }

    private func activeDisplayID(at location: CGPoint) -> CGDirectDisplayID {
        var displayID: CGDirectDisplayID = CGMainDisplayID()
        var count: UInt32 = 0
        if CGGetDisplaysWithPoint(location, 1, &displayID, &count) == .success && count > 0 {
            return displayID
        }
        return CGMainDisplayID()
    }

    private func spaceCountForDisplay(_ displayID: CGDirectDisplayID) -> Int {
        if let cached = cachedSpaceCountByDisplay[displayID] {
            return cached
        }
        let count = querySpaceCountForDisplay(displayID)
        cachedSpaceCountByDisplay[displayID] = count
        return count
    }

    private func refreshCachedSpaceCounts() {
        guard let mainConn = fnSLSMainConnectionID,
              let copySpaces = fnSLSCopyManagedDisplaySpaces,
              let spacesCF = copySpaces(mainConn())?.takeRetainedValue(),
              let displays = spacesCF as? [[String: Any]]
        else {
            return
        }
        var updated: [CGDirectDisplayID: Int] = [:]
        for screen in NSScreen.screens {
            let displayID = LiveWindowInspector.displayID(for: screen)
            let targetUUID = CGDisplayCreateUUIDFromDisplayID(displayID)
                .map { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String }
            if let targetUUID,
               let matched = displays.first(where: { ($0["Display Identifier"] as? String) == targetUUID }),
               let spaces = matched["Spaces"] as? [[String: Any]] {
                updated[displayID] = max(1, spaces.count)
            } else if let firstSpaces = displays.first?["Spaces"] as? [[String: Any]] {
                updated[displayID] = max(1, firstSpaces.count)
            }
        }
        cachedSpaceCountByDisplay = updated
    }

    private func querySpaceCountForDisplay(_ displayID: CGDirectDisplayID) -> Int {
        guard let mainConn = fnSLSMainConnectionID,
              let copySpaces = fnSLSCopyManagedDisplaySpaces,
              let spacesCF = copySpaces(mainConn())?.takeRetainedValue(),
              let displays = spacesCF as? [[String: Any]]
        else {
            return 2
        }

        let targetUUID = CGDisplayCreateUUIDFromDisplayID(displayID)
            .map { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String }

        if let targetUUID,
           let matched = displays.first(where: { ($0["Display Identifier"] as? String) == targetUUID }),
           let spaces = matched["Spaces"] as? [[String: Any]] {
            return max(1, spaces.count)
        }

        if let firstSpaces = displays.first?["Spaces"] as? [[String: Any]] {
            return max(1, firstSpaces.count)
        }
        return 2
    }
}
