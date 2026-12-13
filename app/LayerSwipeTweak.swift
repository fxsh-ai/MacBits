import AppKit
import Combine
import CoreGraphics
import Foundation

/// Coordinates 3-finger trackpad swipes, window-layer detection, live CoreAnimation transitions,
/// and Accessibility window raising.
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
    private let session = LayerSwipeSession(sessionTimeout: 4.5)
    private let animator = LayerSwipeAnimator()

    private var appActivateObserver: NSObjectProtocol?
    private var suppressAppActivationUntil: TimeInterval = 0
    private var activeScreenWidth: CGFloat = 1440
    private var activePlan: LayerPlanOutcome = .unavailable
    private var activeDirection: SwipeDirection = .right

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
        if let obs = appActivateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
    }

    func start() {
        tracker.start()
        attachedTrackpadCount = tracker.attachedDeviceCount

        if appActivateObserver == nil {
            appActivateObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let now = ProcessInfo.processInfo.systemUptime
                    if now > self.suppressAppActivationUntil {
                        self.session.reset()
                    }
                }
            }
        }
    }

    func stop() {
        tracker.stop()
        animator.cancelAll()
        session.reset()
        attachedTrackpadCount = 0

        if let obs = appActivateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            appActivateObserver = nil
        }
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

    // MARK: - Swipe Event Pipeline

    private func handleSwipeEvent(_ event: ThreeFingerSwipeEvent) {
        guard isEnabled else { return }

        switch event {
        case .began(let direction, let normalizedDeltaX):
            // Commit any fast flick still awaiting capture before inspecting layers and planning the next swipe.
            animator.flushPendingCommit()

            guard WindowRaiser.isAccessibilityGranted() else {
                accessibilityGranted = false
                return
            }
            guard let screen = LiveWindowInspector.activeScreen() else { return }
            let displayID = LiveWindowInspector.displayID(for: screen)
            let liveLayers = LiveWindowInspector.currentLayers(on: displayID)
            currentLayerCount = liveLayers.count

            let now = ProcessInfo.processInfo.systemUptime
            let outcome = session.planSwipe(
                direction: direction,
                liveLayers: liveLayers,
                displayID: displayID,
                now: now
            )

            activePlan = outcome
            activeDirection = direction
            activeScreenWidth = screen.frame.width

            guard outcome != .unavailable else { return }

            animator.beginTransition(
                screen: screen,
                displayID: displayID,
                direction: direction,
                outcome: outcome,
                useLiveAnimation: useLiveAnimation
            )
            let tx = normalizedToPoints(normalizedDeltaX)
            animator.update(translationX: tx, velocityX: 0)

        case .changed(let normalizedDeltaX, let normalizedVelocityX):
            guard activePlan != .unavailable else { return }
            let tx = normalizedToPoints(normalizedDeltaX)
            let vx = normalizedToPoints(normalizedVelocityX)
            animator.update(translationX: tx, velocityX: vx)

        case .ended(let normalizedDeltaX, let normalizedVelocityX):
            guard activePlan != .unavailable else { return }
            let tx = normalizedToPoints(normalizedDeltaX)
            let vx = normalizedToPoints(normalizedVelocityX)
            let plan = activePlan
            let direction = activeDirection
            activePlan = .unavailable

            animator.end(translationX: tx, velocityX: vx) { [weak self] in
                guard let self else { return }
                guard case .transition(_, let incoming, let targetIndex, _, _) = plan else { return }
                let now = ProcessInfo.processInfo.systemUptime
                self.suppressAppActivationUntil = now + 0.75
                self.session.commitTransition(toIndex: targetIndex, direction: direction, now: now)
                WindowRaiser.bringLayerToFront(incoming)
            }

        case .cancelled:
            activePlan = .unavailable
            animator.cancel()
        }
    }

    private func normalizedToPoints(_ normalized: Double) -> CGFloat {
        // Maps normalized trackpad delta (0..1) into natural screen points.
        CGFloat(normalized) * activeScreenWidth * 0.76
    }
}
