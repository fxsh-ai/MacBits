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

    private var activeLayers: [WindowLayer] = []
    private var activeScreenWidth: CGFloat = 1440
    private var queuedRapidDirections: [SwipeDirection] = []
    private var busySwipeDirection: SwipeDirection?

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
        animator.onIdle = { [weak self] in
            self?.drainQueuedRapidSwipeIfNeeded()
        }

        refreshStatus()
        if isEnabled {
            start()
        }
    }

    deinit {
        tracker.stop()
    }

    func start() {
        tracker.start()
        attachedTrackpadCount = tracker.attachedDeviceCount
    }

    func stop() {
        tracker.stop()
        animator.cancelAll()
        activeLayers = []
        queuedRapidDirections = []
        busySwipeDirection = nil
        attachedTrackpadCount = 0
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
            guard !animator.isBusy else { return }
            animator.flushPendingCommit()
            guard WindowRaiser.isAccessibilityGranted() else { return }
            guard let screen = LiveWindowInspector.activeScreen() else { return }
            let displayID = LiveWindowInspector.displayID(for: screen)
            let liveLayers = LiveWindowInspector.currentLayers(on: displayID)
            currentLayerCount = liveLayers.count
            guard liveLayers.count >= 2 else { return }

            animator.prewarmScene(
                screen: screen,
                displayID: displayID,
                layers: liveLayers,
                useLiveAnimation: useLiveAnimation
            )

        case .began(let direction, let normalizedDeltaX):
            if animator.isBusy {
                busySwipeDirection = direction
                return
            }
            queuedRapidDirections.removeAll()
            busySwipeDirection = nil
            animator.flushPendingCommit()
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

            activeLayers = liveLayers
            activeScreenWidth = screen.frame.width

            animator.beginScrub(
                screen: screen,
                displayID: displayID,
                initialDirection: direction,
                layers: liveLayers,
                useLiveAnimation: useLiveAnimation
            )
            animator.update(translationX: normalizedToPoints(normalizedDeltaX), velocityX: 0)

        case .changed(let normalizedDeltaX, let normalizedVelocityX):
            guard activeLayers.count >= 2 else { return }
            animator.update(
                translationX: normalizedToPoints(normalizedDeltaX),
                velocityX: normalizedToPoints(normalizedVelocityX)
            )

        case .ended(let normalizedDeltaX, let normalizedVelocityX):
            if let queuedDir = busySwipeDirection {
                busySwipeDirection = nil
                let dir: SwipeDirection
                if abs(normalizedDeltaX) >= 0.01 {
                    dir = normalizedDeltaX >= 0 ? .right : .left
                } else {
                    dir = queuedDir
                }
                enqueueRapidSwipe(dir)
                return
            }
            guard activeLayers.count >= 2 else { return }
            activeLayers = []
            animator.end(
                translationX: normalizedToPoints(normalizedDeltaX),
                velocityX: normalizedToPoints(normalizedVelocityX)
            )

        case .quickFlick(let direction):
            activeLayers = []
            busySwipeDirection = nil
            if animator.isBusy {
                enqueueRapidSwipe(direction)
            } else {
                triggerSingleLayerSwipe(direction: direction)
            }

        case .cancelled:
            activeLayers = []
            busySwipeDirection = nil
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
        guard !animator.isBusy else { return }
        animator.flushPendingCommit()
        guard WindowRaiser.isAccessibilityGranted() else { return }
        guard let screen = LiveWindowInspector.activeScreen() else { return }
        let displayID = LiveWindowInspector.displayID(for: screen)
        let liveLayers = LiveWindowInspector.currentLayers(on: displayID)
        currentLayerCount = liveLayers.count
        guard liveLayers.count >= 2 else { return }

        animator.prewarmScene(
            screen: screen,
            displayID: displayID,
            layers: liveLayers,
            useLiveAnimation: useLiveAnimation
        )
    }

    func cancelExternalPrewarm() {
        animator.clearPrewarm()
    }

    func beginExternalScrub(direction: SwipeDirection) {
        guard !animator.isBusy else { return }
        animator.flushPendingCommit()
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

        activeLayers = liveLayers
        activeScreenWidth = screen.frame.width

        animator.beginScrub(
            screen: screen,
            displayID: displayID,
            initialDirection: direction,
            layers: liveLayers,
            useLiveAnimation: useLiveAnimation
        )
        animator.update(translationX: 0, velocityX: 0)
    }

    func updateExternalScrub(translationPoints: CGFloat, velocityPointsPerSec: CGFloat) {
        guard activeLayers.count >= 2 else { return }
        animator.update(translationX: translationPoints, velocityX: velocityPointsPerSec)
    }

    func endExternalScrub(translationPoints: CGFloat, velocityPointsPerSec: CGFloat) {
        guard activeLayers.count >= 2 else { return }
        activeLayers = []
        animator.end(translationX: translationPoints, velocityX: velocityPointsPerSec)
    }

    func cancelExternalScrub() {
        activeLayers = []
        animator.cancel()
    }

    func triggerSingleLayerSwipe(direction: SwipeDirection = .right) {
        guard !animator.isBusy else { return }
        animator.flushPendingCommit()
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

        activeLayers = []
        activeScreenWidth = screen.frame.width

        animator.beginScrub(
            screen: screen,
            displayID: displayID,
            initialDirection: direction,
            layers: liveLayers,
            useLiveAnimation: useLiveAnimation
        )
        let sign = CGFloat(direction.rawValue)
        // Progress ~0.59 + velocity projection ~0.27 -> always snaps cleanly to exactly 1 layer.
        animator.end(translationX: sign * 130, velocityX: sign * 420)
    }

    func triggerPreviousLayerSwipe() {
        triggerSingleLayerSwipe(direction: .left)
    }

    private func normalizedToPoints(_ normalized: Double) -> CGFloat {
        // Maps normalized trackpad delta (0..1) so a comfortable single sweep reaches 4-5 layers at 220pt/layer.
        CGFloat(normalized) * activeScreenWidth * 0.76
    }
}
