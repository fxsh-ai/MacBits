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
                direction: direction,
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
            guard activeLayers.count >= 2 else { return }
            activeLayers = []
            animator.end(
                translationX: normalizedToPoints(normalizedDeltaX),
                velocityX: normalizedToPoints(normalizedVelocityX)
            )

        case .cancelled:
            activeLayers = []
            animator.cancel()
        }
    }

    private func normalizedToPoints(_ normalized: Double) -> CGFloat {
        // Maps normalized trackpad delta (0..1) so a comfortable single sweep reaches 4-5 layers at 220pt/layer.
        CGFloat(normalized) * activeScreenWidth * 0.76
    }
}
