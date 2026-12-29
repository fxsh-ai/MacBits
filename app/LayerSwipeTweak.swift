import AppKit
import Combine
import CoreGraphics
import Foundation

/// Coordinates 3-finger trackpad scrubbing, window-layer detection, multi-layer CoreAnimation
/// transitions with haptic detents, and Accessibility window raising.
@MainActor
final class LayerSwipeTweak: ObservableObject {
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

    @Published var useLiveAnimation: Bool {
        didSet {
            UserDefaults.standard.set(useLiveAnimation, forKey: Self.liveAnimationDefaultsKey)
        }
    }

    @Published private(set) var accessibilityGranted: Bool = false
    @Published private(set) var screenRecordingGranted: Bool = false
    @Published private(set) var attachedTrackpadCount: Int = 0
    @Published private(set) var currentLayerCount: Int = 0
    @Published private(set) var systemThreeFingerConflict: Bool = false

    private static let enabledDefaultsKey = "macbits.layerSwipe.enabled"
    private static let liveAnimationDefaultsKey = "macbits.layerSwipe.liveAnimation"

    private let tracker = MultitouchTracker()
    private let animator = LayerSwipeAnimator()
    private var burstTracker = SwipeBurstTracker()

    private var activeLayers: [WindowLayer] = []
    private var activeScreenWidth: CGFloat = 1440
    private var queuedRapidDirections: [SwipeDirection] = []
    private var busySwipeDirection: SwipeDirection?
    private var lateStartDeltaBase: Double = 0
    private var prewarmedExternal: (displayID: CGDirectDisplayID, screen: NSScreen, layers: [WindowLayer], timestamp: CFTimeInterval)?
    private var spaceChangeObserver: NSObjectProtocol?

    init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.enabledDefaultsKey) == nil {
            defaults.set(true, forKey: Self.enabledDefaultsKey)
        }
        if defaults.object(forKey: Self.liveAnimationDefaultsKey) == nil {
            defaults.set(true, forKey: Self.liveAnimationDefaultsKey)
        }

        self.isEnabled = defaults.bool(forKey: Self.enabledDefaultsKey)
        self.useLiveAnimation = defaults.bool(forKey: Self.liveAnimationDefaultsKey)

        tracker.onEvent = { [weak self] event in
            self?.handleSwipeEvent(event)
        }
        tracker.onSystemInterrupt = { [weak self] in
            self?.cancelAllSessionsAndClearCaches()
        }
        animator.onIdle = { [weak self] in
            self?.drainQueuedRapidSwipeIfNeeded()
        }
        animator.onCommitLanded = { [weak self] landedIDs in
            self?.burstTracker.recordCommit(landedFrontWindowIDs: landedIDs, now: CACurrentMediaTime())
        }
        spaceChangeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.cancelAllSessionsAndClearCaches()
            }
        }

        refreshStatus()
        if isEnabled {
            start()
        }
    }

    deinit {
        if let obs = spaceChangeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        tracker.stop()
    }

    func start() {
        tracker.start()
        attachedTrackpadCount = tracker.attachedDeviceCount
    }

    func stop() {
        tracker.stop()
        animator.cancelAll()
        burstTracker.reset()
        activeLayers = []
        queuedRapidDirections = []
        busySwipeDirection = nil
        lateStartDeltaBase = 0
        attachedTrackpadCount = 0
    }

    private func cancelAllSessionsAndClearCaches() {
        prewarmedExternal = nil
        activeLayers = []
        queuedRapidDirections = []
        busySwipeDirection = nil
        lateStartDeltaBase = 0
        burstTracker.reset()
        animator.cancelAll()
    }

    func refreshStatus() {
        if isEnabled {
            tracker.reattachIfNeeded()
        }
        accessibilityGranted = WindowRaiser.isAccessibilityGranted()
        screenRecordingGranted = LayerSwipeAnimator.isScreenRecordingGranted()
        attachedTrackpadCount = tracker.attachedDeviceCount
        systemThreeFingerConflict = TrackpadPreferenceInspector.isSystemThreeFingerHorizontalSwipeEnabled()
        if let screen = LiveWindowInspector.activeScreen() {
            let displayID = LiveWindowInspector.displayID(for: screen)
            currentLayerCount = LiveWindowInspector.currentLayers(on: displayID).count
        } else {
            currentLayerCount = 0
        }
    }

    func requestAccessibility() {
        WindowRaiser.requestAccessibilityPermission()
    }

    func requestScreenRecording() {
        LayerSwipeAnimator.requestScreenRecordingPermission()
    }

    // MARK: - Continuous Multi-Layer Swipe Pipeline

    private func handleSwipeEvent(_ event: ThreeFingerSwipeEvent) {
        guard isEnabled else { return }

        switch event {
        case .touchedDown:
            animator.flushPendingCommit()
            guard !animator.isBusy else { return }
            guard WindowRaiser.isAccessibilityGranted() else { return }
            guard let screen = LiveWindowInspector.activeScreen() else { return }
            let displayID = LiveWindowInspector.displayID(for: screen)
            let liveLayers = LiveWindowInspector.currentLayers(on: displayID)
            currentLayerCount = liveLayers.count
            guard liveLayers.count >= 2 else {
                animator.clearPrewarm()
                return
            }

            animator.prewarmScene(
                screen: screen,
                displayID: displayID,
                layers: liveLayers,
                useLiveAnimation: useLiveAnimation
            )

        case .began(let direction, let normalizedDeltaX):
            animator.flushPendingCommit()
            if animator.isBusy {
                busySwipeDirection = direction
                return
            }
            queuedRapidDirections.removeAll()
            busySwipeDirection = nil
            lateStartDeltaBase = 0
            guard WindowRaiser.isAccessibilityGranted() else {
                accessibilityGranted = false
                return
            }
            guard let screen = LiveWindowInspector.activeScreen() else { return }
            let displayID = LiveWindowInspector.displayID(for: screen)
            let liveLayers = LiveWindowInspector.currentLayers(on: displayID)
            currentLayerCount = liveLayers.count
            guard liveLayers.count >= 2 else {
                animator.clearPrewarm()
                return
            }

            let prepared = burstTracker.prepareSwipe(for: liveLayers, direction: direction, now: CACurrentMediaTime())
            activeLayers = prepared.layers
            activeScreenWidth = screen.frame.width

            animator.beginScrub(
                screen: screen,
                displayID: displayID,
                initialDirection: direction,
                layers: prepared.layers,
                useLiveAnimation: useLiveAnimation,
                originWindowIDs: prepared.originWindowIDs
            )
            animator.update(translationX: normalizedToPoints(normalizedDeltaX), velocityX: 0)

        case .changed(let normalizedDeltaX, let normalizedVelocityX):
            if activeLayers.count < 2, let pendingDir = busySwipeDirection, !animator.isBusy {
                busySwipeDirection = nil
                guard WindowRaiser.isAccessibilityGranted(),
                      let screen = LiveWindowInspector.activeScreen() else { return }
                let displayID = LiveWindowInspector.displayID(for: screen)
                let liveLayers = LiveWindowInspector.currentLayers(on: displayID)
                currentLayerCount = liveLayers.count
                guard liveLayers.count >= 2 else {
                    animator.clearPrewarm()
                    return
                }
                let prepared = burstTracker.prepareSwipe(for: liveLayers, direction: pendingDir, now: CACurrentMediaTime())
                activeLayers = prepared.layers
                activeScreenWidth = screen.frame.width
                lateStartDeltaBase = normalizedDeltaX
                animator.beginScrub(
                    screen: screen,
                    displayID: displayID,
                    initialDirection: pendingDir,
                    layers: prepared.layers,
                    useLiveAnimation: useLiveAnimation,
                    originWindowIDs: prepared.originWindowIDs
                )
            }
            guard activeLayers.count >= 2 else { return }
            animator.update(
                translationX: normalizedToPoints(normalizedDeltaX - lateStartDeltaBase),
                velocityX: normalizedToPoints(normalizedVelocityX)
            )

        case .ended(let normalizedDeltaX, let normalizedVelocityX):
            if let queuedDir = busySwipeDirection {
                busySwipeDirection = nil
                lateStartDeltaBase = 0
                guard abs(normalizedDeltaX) >= 0.015 || abs(normalizedVelocityX) >= 0.45 else {
                    return
                }
                let dir: SwipeDirection
                if abs(normalizedDeltaX) >= 0.01 {
                    dir = normalizedDeltaX >= 0 ? .right : .left
                } else {
                    dir = queuedDir
                }
                if !animator.retargetFinishingSwipe(direction: dir) {
                    enqueueRapidSwipe(dir)
                }
                return
            }
            guard activeLayers.count >= 2 else { return }
            let adjustedDelta = normalizedDeltaX - lateStartDeltaBase
            activeLayers = []
            lateStartDeltaBase = 0
            animator.end(
                translationX: normalizedToPoints(adjustedDelta),
                velocityX: normalizedToPoints(normalizedVelocityX)
            )

        case .quickFlick(let direction):
            activeLayers = []
            busySwipeDirection = nil
            lateStartDeltaBase = 0
            if animator.retargetFinishingSwipe(direction: direction) {
                return
            }
            if animator.isBusy {
                enqueueRapidSwipe(direction)
            } else {
                triggerSingleLayerSwipe(direction: direction)
            }

        case .cancelled:
            activeLayers = []
            busySwipeDirection = nil
            lateStartDeltaBase = 0
            animator.cancel()
        }
    }

    private func enqueueRapidSwipe(_ direction: SwipeDirection) {
        guard queuedRapidDirections.count < 4 else { return }
        queuedRapidDirections.append(direction)
        drainQueuedRapidSwipeIfNeeded()
    }

    private func drainQueuedRapidSwipeIfNeeded() {
        guard isEnabled, !animator.isBusy, !queuedRapidDirections.isEmpty else { return }
        let nextDirection = queuedRapidDirections.removeFirst()
        triggerSingleLayerSwipe(direction: nextDirection)
    }

    // MARK: - External Gesture Entry Points (Mouse Gestures)

    func prewarmExternalGesture() {
        prewarmedExternal = nil
        animator.flushPendingCommit()
        guard !animator.isBusy else { return }
        guard WindowRaiser.isAccessibilityGranted() else { return }
        guard let screen = LiveWindowInspector.activeScreen() else { return }
        let displayID = LiveWindowInspector.displayID(for: screen)
        let liveLayers = LiveWindowInspector.currentLayers(on: displayID)
        currentLayerCount = liveLayers.count
        guard liveLayers.count >= 2 else { return }

        prewarmedExternal = (displayID: displayID, screen: screen, layers: liveLayers, timestamp: CACurrentMediaTime())
        animator.prewarmScene(
            screen: screen,
            displayID: displayID,
            layers: liveLayers,
            useLiveAnimation: useLiveAnimation
        )
    }

    func cancelExternalPrewarm() {
        prewarmedExternal = nil
        animator.clearPrewarm()
    }

    func beginExternalScrub(direction: SwipeDirection) {
        let cached = prewarmedExternal
        prewarmedExternal = nil

        animator.flushPendingCommit()
        if animator.isBusy {
            busySwipeDirection = direction
            return
        }
        queuedRapidDirections.removeAll()
        busySwipeDirection = nil
        guard WindowRaiser.isAccessibilityGranted() else {
            accessibilityGranted = false
            return
        }

        let screen: NSScreen
        let displayID: CGDirectDisplayID
        let liveLayers: [WindowLayer]
        if let cached,
           CACurrentMediaTime() - cached.timestamp < 0.4,
           !LiveWindowInspector.isFullScreenOrSystemSpace(on: cached.displayID) {
            screen = cached.screen
            displayID = cached.displayID
            liveLayers = cached.layers
        } else {
            guard let activeScreen = LiveWindowInspector.activeScreen() else { return }
            screen = activeScreen
            displayID = LiveWindowInspector.displayID(for: activeScreen)
            liveLayers = LiveWindowInspector.currentLayers(on: displayID)
        }
        currentLayerCount = liveLayers.count
        guard liveLayers.count >= 2 else {
            animator.clearPrewarm()
            return
        }

        let prepared = burstTracker.prepareSwipe(for: liveLayers, direction: direction, now: CACurrentMediaTime())
        activeLayers = prepared.layers
        activeScreenWidth = screen.frame.width

        animator.beginScrub(
            screen: screen,
            displayID: displayID,
            initialDirection: direction,
            layers: prepared.layers,
            useLiveAnimation: useLiveAnimation,
            originWindowIDs: prepared.originWindowIDs
        )
        animator.update(translationX: 0, velocityX: 0)
    }

    func updateExternalScrub(translationPoints: CGFloat, velocityPointsPerSec: CGFloat) {
        guard activeLayers.count >= 2 else { return }
        animator.update(translationX: translationPoints, velocityX: velocityPointsPerSec)
    }

    func endExternalScrub(translationPoints: CGFloat, velocityPointsPerSec: CGFloat) {
        if let queuedDir = busySwipeDirection {
            busySwipeDirection = nil
            let dir: SwipeDirection = abs(translationPoints) >= 12
                ? (translationPoints >= 0 ? .right : .left)
                : queuedDir
            if !animator.retargetFinishingSwipe(direction: dir) {
                enqueueRapidSwipe(dir)
            }
            return
        }
        guard activeLayers.count >= 2 else { return }
        activeLayers = []
        animator.end(translationX: translationPoints, velocityX: velocityPointsPerSec)
    }

    func cancelExternalScrub() {
        prewarmedExternal = nil
        activeLayers = []
        busySwipeDirection = nil
        animator.cancel()
    }

    func triggerSingleLayerSwipe(direction: SwipeDirection = .right) {
        let cached = prewarmedExternal
        prewarmedExternal = nil

        if animator.retargetFinishingSwipe(direction: direction) {
            return
        }
        animator.flushPendingCommit()
        if animator.isBusy {
            enqueueRapidSwipe(direction)
            return
        }
        guard WindowRaiser.isAccessibilityGranted() else {
            accessibilityGranted = false
            return
        }

        let screen: NSScreen
        let displayID: CGDirectDisplayID
        let liveLayers: [WindowLayer]
        if let cached,
           CACurrentMediaTime() - cached.timestamp < 0.4,
           !LiveWindowInspector.isFullScreenOrSystemSpace(on: cached.displayID) {
            screen = cached.screen
            displayID = cached.displayID
            liveLayers = cached.layers
        } else {
            guard let activeScreen = LiveWindowInspector.activeScreen() else { return }
            screen = activeScreen
            displayID = LiveWindowInspector.displayID(for: activeScreen)
            liveLayers = LiveWindowInspector.currentLayers(on: displayID)
        }
        currentLayerCount = liveLayers.count
        guard liveLayers.count >= 2 else {
            animator.clearPrewarm()
            return
        }

        let prepared = burstTracker.prepareSwipe(for: liveLayers, direction: direction, now: CACurrentMediaTime())
        activeLayers = []
        activeScreenWidth = screen.frame.width

        animator.beginScrub(
            screen: screen,
            displayID: displayID,
            initialDirection: direction,
            layers: prepared.layers,
            useLiveAnimation: useLiveAnimation,
            originWindowIDs: prepared.originWindowIDs
        )
        let sign = CGFloat(direction.rawValue)
        // Progress ~0.23 (< 0.35) + crisp flick velocity -> uses the full smooth 0.24s glide for 1 layer.
        animator.end(translationX: sign * 50, velocityX: sign * 340)
    }

    func triggerPreviousLayerSwipe() {
        triggerSingleLayerSwipe(direction: .left)
    }

    private func normalizedToPoints(_ normalized: Double) -> CGFloat {
        // Maps normalized trackpad delta (0..1) so a comfortable single sweep reaches 4-5 layers at 220pt/layer.
        CGFloat(normalized) * activeScreenWidth * 0.76
    }
}
