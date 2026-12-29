import AppKit
import CoreGraphics
import Foundation
import QuartzCore
import ScreenCaptureKit

private final class PassiveOverlayWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Renders a locked-120fps, full native 2x Retina CoreAnimation multi-layer swipe overlay with
/// zero Accessibility calls during the drag, Force Touch haptic detents, unified full-scene
/// capture (so quick flicks and manual drags use the exact same multi-layer tuck path), and
/// live retargeting for rapid swipes without tearing down the overlay.
@MainActor
final class LayerSwipeAnimator {
    private static let stepPoints: CGFloat = LayerScrubMath.defaultStepPoints

    struct CapturedWindow: @unchecked Sendable {
        let image: CGImage
        let localFrame: CGRect
    }

    struct CapturedLayerSnapshot: @unchecked Sendable {
        let windowIDs: [CGWindowID]
        let windows: [CapturedWindow]
    }

    struct CapturedScene: @unchecked Sendable {
        let displayID: CGDirectDisplayID
        let layerWindowIDs: [[CGWindowID]]
        let wallpaper: CGImage
        let layers: [CapturedLayerSnapshot]
    }

    private final class PrewarmState {
        let id = UUID()
        let displayID: CGDirectDisplayID
        let layerWindowIDs: [[CGWindowID]]
        let createdAt: CFTimeInterval
        var scene: CapturedScene?
        var task: Task<CapturedScene?, Never>?

        init(displayID: CGDirectDisplayID, layerWindowIDs: [[CGWindowID]], createdAt: CFTimeInterval = CACurrentMediaTime()) {
            self.displayID = displayID
            self.layerWindowIDs = layerWindowIDs
            self.createdAt = createdAt
        }

        func cancel() {
            task?.cancel()
        }
    }

    private struct ActiveSession {
        let id: UUID
        let screen: NSScreen
        let displayID: CGDirectDisplayID
        let layers: [WindowLayer]
        let originWindowIDs: [CGWindowID]?

        var capturedScene: CapturedScene?
        var isSceneReady: Bool = false
        var isFinishing: Bool = false
        var latestTranslationX: CGFloat = 0
        var latestVelocityX: CGFloat = 0
        /// Exact eased progress currently painted on screen so release/retarget handoffs are 100% continuous.
        var displayedVisualProgress: CGFloat = 0
        var lastDetentIndex: Int = 0
        var pendingEnd: (translationX: CGFloat, velocityX: CGFloat)?

        var targetSteps: Int = 0
        var committedSteps: Int = 0
        var appliedArbitraryOrder: Bool = false
        var pendingReorderTokens: Set<UUID> = []
        var settleAnimDone: Bool = false
    }

    private struct DisplayLinkDriver {
        let sessionID: UUID
        let startProgress: CGFloat
        let targetProgress: CGFloat
        var startTime: CFTimeInterval
        let duration: CFTimeInterval
        let initialSlope: CGFloat
        let waitOneFrame: Bool
        let promoteStartOpacity: CGFloat
        let onComplete: @MainActor () -> Void
    }

    private var prewarm: PrewarmState?
    private var active: ActiveSession?
    private var captureTask: Task<Void, Never>?
    private var captureFallbackWorkItem: DispatchWorkItem?
    private var finishSafetyWorkItem: DispatchWorkItem?
    private var activeReorderTokens: Set<UUID> = []
    private var displayLink: CADisplayLink?
    private var displayLinkDriver: DisplayLinkDriver?

    private var overlayWindow: PassiveOverlayWindow?
    private var backdropLayer: CALayer?
    private var layerContainers: [CALayer] = []
    private var originPromoteLayer: CALayer?
    private var originPromoteFrontIndex: Int?
    private var originPromoteSlot1Index: Int?

    var onIdle: (@MainActor () -> Void)?
    var onCommitLanded: (@MainActor ([CGWindowID]) -> Void)?

    /// True while any window-reorder AX work is running OR while a finishing settle animation is still on screen.
    var isBusy: Bool {
        if !activeReorderTokens.isEmpty { return true }
        if let current = active, current.isFinishing { return true }
        return false
    }

    deinit {
        displayLink?.invalidate()
        prewarm?.cancel()
        captureTask?.cancel()
        captureFallbackWorkItem?.cancel()
        finishSafetyWorkItem?.cancel()
    }

    nonisolated static func isPrewarmFresh(
        createdAt: CFTimeInterval,
        now: CFTimeInterval,
        maxAge: CFTimeInterval = 1.5
    ) -> Bool {
        let age = now - createdAt
        return age >= 0 && age <= maxAge
    }

    static func isScreenRecordingGranted() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    static func requestScreenRecordingPermission() {
        _ = CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Pure decision helper: whether an in-flight finishing swipe can be retargeted cleanly
    /// inside the active overlay without tearing down or crossing zero.
    nonisolated static func retargetedStepTarget(
        currentTarget: Int,
        deltaSteps: Int,
        layerCount: Int
    ) -> Int? {
        guard layerCount >= 2, currentTarget != 0, deltaSteps != 0 else { return nil }
        let nextTarget = currentTarget + deltaSteps
        let maxMagnitude = max(layerCount * 2, 4)
        guard abs(nextTarget) <= maxMagnitude else { return nil }
        if currentTarget > 0 && nextTarget >= 0 { return nextTarget }
        if currentTarget < 0 && nextTarget <= 0 { return nextTarget }
        return nil
    }

    /// Captures wallpaper + all window layers in parallel on 3-finger touch down so both quick flicks
    /// and slow drags have the full multi-layer scene ready immediately.
    func prewarmScene(
        screen: NSScreen,
        displayID: CGDirectDisplayID,
        layers: [WindowLayer],
        useLiveAnimation: Bool
    ) {
        clearPrewarm()
        guard active == nil, activeReorderTokens.isEmpty, layers.count >= 2 else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard useLiveAnimation, !reduceMotion, Self.isScreenRecordingGranted() else { return }

        let allWindowIDs = layers.map(\.windowIDs)
        let state = PrewarmState(displayID: displayID, layerWindowIDs: allWindowIDs)
        let scale = screen.backingScaleFactor
        let screenSize = screen.frame.size
        let stateID = state.id

        state.task = Task<CapturedScene?, Never> { [weak self] in
            let scene = await Self.captureFullScene(
                displayID: displayID,
                screenSize: screenSize,
                allLayerWindowIDs: allWindowIDs,
                backingScale: scale
            )
            if let self, let scene, !Task.isCancelled, self.prewarm?.id == stateID {
                state.scene = scene
            }
            return scene
        }

        prewarm = state
    }

    func clearPrewarm() {
        prewarm?.cancel()
        prewarm = nil
    }

    func flushPendingCommit() {
        guard let current = active, !current.isFinishing, let endState = current.pendingEnd else { return }
        captureTask?.cancel()
        captureTask = nil
        captureFallbackWorkItem?.cancel()
        captureFallbackWorkItem = nil
        finishSafetyWorkItem?.cancel()
        finishSafetyWorkItem = nil
        active = nil
        tearDownOverlay()

        commitFallbackOrder(current: current, translationX: endState.translationX, velocityX: endState.velocityX)
    }

    func cancelAll() {
        clearPrewarm()
        captureTask?.cancel()
        captureTask = nil
        captureFallbackWorkItem?.cancel()
        captureFallbackWorkItem = nil
        finishSafetyWorkItem?.cancel()
        finishSafetyWorkItem = nil
        if active != nil || !activeReorderTokens.isEmpty {
            WindowRaiser.cancelPendingReorders()
        }
        activeReorderTokens.removeAll()
        active = nil
        tearDownOverlay()
    }

    /// Retargets an active finishing swipe inside the live overlay (zero teardown, zero re-capture,
    /// zero disappearance). Returns `true` if handled live, or `false` if the caller should queue it.
    @discardableResult
    func retargetFinishingSwipe(direction: SwipeDirection) -> Bool {
        guard var current = active, current.isFinishing, current.isSceneReady, overlayWindow != nil else {
            return false
        }
        guard let newTarget = Self.retargetedStepTarget(
            currentTarget: current.targetSteps,
            deltaSteps: direction.rawValue,
            layerCount: current.layers.count
        ) else {
            return false
        }

        let sessionID = current.id
        current.targetSteps = newTarget
        current.settleAnimDone = false
        active = current

        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        scheduleSafetyTimeout(sessionID: sessionID)
        dispatchDeltaReorder(sessionID: sessionID, newTarget: newTarget)

        let startProgress = current.displayedVisualProgress
        let targetProgress = CGFloat(newTarget)
        let remaining = abs(targetProgress - startProgress)
        let minDuration = originPromoteLayer != nil ? 0.22 : 0.18
        let duration = max(minDuration, min(0.32, 0.24 * Double(remaining)))

        startDisplayLink(
            sessionID: sessionID,
            from: startProgress,
            to: targetProgress,
            duration: duration,
            initialSlope: 1.35,
            waitOneFrame: false
        ) { [weak self] in
            self?.markSettleAnimDone(sessionID: sessionID)
        }
        return true
    }

    func beginScrub(
        screen: NSScreen,
        displayID: CGDirectDisplayID,
        initialDirection: SwipeDirection = .right,
        layers: [WindowLayer],
        useLiveAnimation: Bool,
        originWindowIDs: [CGWindowID]? = nil
    ) {
        _ = initialDirection
        let savedPrewarm = prewarm
        prewarm = nil

        captureTask?.cancel()
        captureTask = nil
        captureFallbackWorkItem?.cancel()
        captureFallbackWorkItem = nil
        finishSafetyWorkItem?.cancel()
        finishSafetyWorkItem = nil
        active = nil
        tearDownOverlay()

        guard layers.count >= 2 else {
            savedPrewarm?.cancel()
            return
        }

        let sessionID = UUID()
        active = ActiveSession(
            id: sessionID,
            screen: screen,
            displayID: displayID,
            layers: layers,
            originWindowIDs: originWindowIDs
        )

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard useLiveAnimation, !reduceMotion, Self.isScreenRecordingGranted() else {
            savedPrewarm?.cancel()
            return
        }

        let allWindowIDs = layers.map(\.windowIDs)
        let now = CACurrentMediaTime()
        let matchesPrewarm = savedPrewarm.map {
            $0.displayID == displayID
                && $0.layerWindowIDs == allWindowIDs
                && Self.isPrewarmFresh(createdAt: $0.createdAt, now: now)
        } ?? false
        if !matchesPrewarm {
            savedPrewarm?.cancel()
        }

        // Fast path 1: Full scene already captured during touch-down prewarm (0ms lag).
        if matchesPrewarm, let readyScene = savedPrewarm?.scene {
            mountFullScene(screen: screen, scene: readyScene)
            return
        }

        // Fast path 2: Adopt in-flight prewarm task or launch a single parallel full-scene capture.
        let adoptedTask = matchesPrewarm ? savedPrewarm?.task : nil
        let scale = screen.backingScaleFactor
        let screenSize = screen.frame.size

        captureTask = Task { [weak self] in
            let scene: CapturedScene?
            if let existing = adoptedTask {
                scene = await withTaskCancellationHandler {
                    await existing.value
                } onCancel: {
                    existing.cancel()
                }
            } else {
                scene = await Self.captureFullScene(
                    displayID: displayID,
                    screenSize: screenSize,
                    allLayerWindowIDs: allWindowIDs,
                    backingScale: scale
                )
            }

            guard let self, let current = self.active, current.id == sessionID else { return }
            self.captureTask = nil
            self.captureFallbackWorkItem?.cancel()
            self.captureFallbackWorkItem = nil

            guard let scene else {
                if let endState = current.pendingEnd {
                    self.commitFallbackOrder(current: current, translationX: endState.translationX, velocityX: endState.velocityX)
                    self.active = nil
                }
                return
            }

            self.mountFullScene(screen: current.screen, scene: scene)

            if let endState = self.active?.pendingEnd {
                self.completeScrub(
                    translationX: endState.translationX,
                    velocityX: endState.velocityX,
                    justMountedOverlay: true
                )
                return
            }

            if let latest = self.active {
                let targetProgress = self.signedProgress(for: latest, translationX: latest.latestTranslationX)
                if abs(targetProgress) < 0.04 {
                    self.applyScrubLayout(progress: targetProgress, applyDetent: true)
                } else {
                    let targetVisual = self.visualProgress(fromRaw: targetProgress)
                    self.startDisplayLink(
                        sessionID: sessionID,
                        from: 0,
                        to: targetVisual,
                        duration: 0.055,
                        initialSlope: 1.5,
                        waitOneFrame: true
                    ) { [weak self] in
                        guard let self, let refreshed = self.active, refreshed.id == sessionID, !refreshed.isFinishing else {
                            return
                        }
                        let liveProgress = self.signedProgress(for: refreshed, translationX: refreshed.latestTranslationX)
                        self.applyScrubLayout(progress: liveProgress, applyDetent: true)
                    }
                }
            }
        }
    }

    func update(translationX: CGFloat, velocityX: CGFloat) {
        guard var current = active, !current.isFinishing else { return }
        current.latestTranslationX = translationX
        current.latestVelocityX = velocityX

        let progress = signedProgress(for: current, translationX: translationX)
        let detent = LayerScrubMath.detentIndex(for: progress, layerCount: current.layers.count)
        if detent != current.lastDetentIndex {
            current.lastDetentIndex = detent
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        active = current

        if current.isSceneReady && displayLink == nil {
            applyScrubLayout(progress: progress, applyDetent: true)
        }
    }

    func end(translationX: CGFloat, velocityX: CGFloat) {
        guard var current = active, !current.isFinishing else { return }
        current.latestTranslationX = translationX
        current.latestVelocityX = velocityX
        active = current

        if !current.isSceneReady {
            if captureTask != nil {
                current.pendingEnd = (translationX, velocityX)
                active = current
                scheduleCaptureFallbackTimeout(sessionID: current.id)
                return
            }
            commitFallbackOrder(current: current, translationX: translationX, velocityX: velocityX)
            active = nil
            return
        }

        completeScrub(translationX: translationX, velocityX: velocityX, justMountedOverlay: false)
    }

    private func scheduleCaptureFallbackTimeout(sessionID: UUID) {
        captureFallbackWorkItem?.cancel()
        let fallback = DispatchWorkItem { [weak self] in
            guard let self, let current = self.active, current.id == sessionID, !current.isSceneReady else { return }
            self.captureFallbackWorkItem = nil
            self.flushPendingCommit()
        }
        captureFallbackWorkItem = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: fallback)
    }

    func cancel() {
        clearPrewarm()
        guard let current = active else { return }
        if !current.isSceneReady {
            if current.pendingEnd != nil {
                flushPendingCommit()
            } else {
                cancelAll()
            }
            return
        }
        if current.isFinishing { return }
        animateSnapBackToOrigin()
    }

    // MARK: - Overlay Mounting

    private func ensureOverlayWindow(screen: NSScreen) -> CALayer? {
        if let rootLayer = overlayWindow?.contentView?.layer {
            return rootLayer
        }

        let window = PassiveOverlayWindow(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.animationBehavior = .none
        window.ignoresMouseEvents = true
        window.sharingType = .none
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.normalWindow)) + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]

        let rootView = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        rootView.wantsLayer = true
        rootView.layer?.backgroundColor = NSColor.clear.cgColor

        // Clip below the Menu Bar so the real translucent Menu Bar stays live.
        let visibleTop = max(0, min(screen.frame.height, screen.visibleFrame.maxY - screen.frame.minY))
        if visibleTop < screen.frame.height {
            let mask = CALayer()
            mask.backgroundColor = NSColor.black.cgColor
            mask.frame = CGRect(x: 0, y: 0, width: screen.frame.width, height: visibleTop)
            rootView.layer?.mask = mask
        }

        window.contentView = rootView
        window.setFrame(screen.frame, display: false)
        overlayWindow = window
        return rootView.layer
    }

    private func mountFullScene(screen: NSScreen, scene: CapturedScene) {
        guard var current = active, let rootLayer = ensureOverlayWindow(screen: screen) else { return }
        let bounds = CGRect(origin: .zero, size: screen.frame.size)
        let scale = screen.backingScaleFactor

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let bg = CALayer()
        bg.frame = bounds
        bg.contentsScale = scale
        bg.contentsGravity = .resize
        bg.contents = scene.wallpaper
        bg.zPosition = 0
        rootLayer.addSublayer(bg)
        backdropLayer = bg

        var containers = Array<CALayer?>(repeating: nil, count: scene.layers.count)
        for idx in stride(from: scene.layers.count - 1, through: 0, by: -1) {
            let c = makeLayerContainer(
                snapshot: scene.layers[idx],
                bounds: bounds,
                scale: scale,
                zPosition: CGFloat(2 * scene.layers.count - idx)
            )
            rootLayer.addSublayer(c)
            containers[idx] = c
        }
        layerContainers = containers.compactMap { $0 }

        CATransaction.commit()
        overlayWindow?.orderFrontRegardless()

        current.capturedScene = scene
        current.isSceneReady = true
        current.displayedVisualProgress = 0
        active = current
    }

    private func makeLayerContainer(
        snapshot: CapturedLayerSnapshot,
        bounds: CGRect,
        scale: CGFloat,
        zPosition: CGFloat
    ) -> CALayer {
        let container = CALayer()
        container.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        container.bounds = bounds
        container.position = CGPoint(x: bounds.midX, y: bounds.midY)
        container.zPosition = zPosition

        populateLayerContainer(container, with: snapshot, scale: scale)
        return container
    }

    private func populateLayerContainer(
        _ container: CALayer,
        with snapshot: CapturedLayerSnapshot,
        scale: CGFloat
    ) {
        container.sublayers?.forEach { $0.removeFromSuperlayer() }
        for win in snapshot.windows.reversed() {
            let layer = CALayer()
            layer.frame = win.localFrame
            layer.contentsScale = scale
            layer.contentsGravity = .resize
            layer.contents = win.image
            layer.shadowColor = NSColor.black.cgColor
            layer.shadowOpacity = 0.22
            layer.shadowRadius = 18
            layer.shadowOffset = CGSize(width: 0, height: -8)
            layer.shadowPath = CGPath(
                roundedRect: CGRect(origin: .zero, size: win.localFrame.size),
                cornerWidth: 10,
                cornerHeight: 10,
                transform: nil
            )
            container.addSublayer(layer)
        }
    }

    // MARK: - 120fps Pure-GPU Scrub Layout (Zero AX Calls)

    private func signedProgress(for current: ActiveSession, translationX: CGFloat) -> CGFloat {
        LayerScrubMath.signedProgress(
            translationPoints: translationX,
            layerCount: current.layers.count,
            stepPoints: Self.stepPoints
        )
    }

    private func visualProgress(fromRaw progress: CGFloat) -> CGFloat {
        if progress >= 0 {
            let step = floor(progress)
            let localT = progress - step
            return step + LayerScrubMath.detentEasedFraction(localT)
        } else {
            let neg = -progress
            let completed = floor(neg)
            let localT = neg - completed
            return -(completed + LayerScrubMath.detentEasedFraction(localT))
        }
    }

    private func applyScrubLayout(progress: CGFloat, applyDetent: Bool, promoteOpacity: Float? = nil) {
        let total = layerContainers.count
        guard total >= 2 else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let visualProgress: CGFloat
        if progress >= 0 {
            let step = Int(floor(progress))
            let localT = progress - CGFloat(step)
            let eased = applyDetent ? LayerScrubMath.detentEasedFraction(localT) : localT
            visualProgress = CGFloat(step) + eased
            let activeCard = LayerScrubMath.cardDeckPose(eased: eased, direction: .right)

            for (idx, container) in layerContainers.enumerated() {
                container.removeAllAnimations()
                let offset = LayerScrubMath.wrappedIndex(idx - step, layerCount: total)
                if offset == 0 {
                    container.zPosition = activeCard.isBehindStack ? CGFloat(total) : CGFloat(2 * total)
                    container.transform = makeTransform(tx: activeCard.translationX, scale: activeCard.scale)
                    container.opacity = activeCard.opacity
                } else {
                    container.zPosition = CGFloat(2 * total - offset)
                    container.transform = CATransform3DIdentity
                    container.opacity = 1.0
                }
            }
        } else {
            let negProgress = -progress
            let completedSteps = Int(floor(negProgress))
            let localT = negProgress - CGFloat(completedSteps)
            let eased = applyDetent ? LayerScrubMath.detentEasedFraction(localT) : localT
            visualProgress = -(CGFloat(completedSteps) + eased)
            let incomingPose = LayerScrubMath.pullInPose(eased: eased)
            let baseTop = LayerScrubMath.wrappedIndex(-completedSteps, layerCount: total)

            for (idx, container) in layerContainers.enumerated() {
                container.removeAllAnimations()
                let offset = LayerScrubMath.wrappedIndex(idx - baseTop, layerCount: total)
                if offset == total - 1 {
                    container.zPosition = incomingPose.isBehindStack ? CGFloat(total) : CGFloat(2 * total)
                    container.transform = makeTransform(tx: incomingPose.translationX, scale: incomingPose.scale)
                    container.opacity = incomingPose.opacity
                } else {
                    container.zPosition = CGFloat(2 * total - 1 - offset)
                    container.transform = CATransform3DIdentity
                    container.opacity = 1.0
                }
            }
        }

        if let promote = originPromoteLayer,
           let frontIdx = originPromoteFrontIndex,
           layerContainers.indices.contains(frontIdx) {
            promote.zPosition = layerContainers[frontIdx].zPosition - 0.5
            if let promoteOpacity {
                promote.opacity = min(1.0, max(0.0, promoteOpacity))
            }
        }

        CATransaction.commit()
        active?.displayedVisualProgress = visualProgress
    }

    // MARK: - VSync DisplayLink Settle + Hidden Background Z-Order Rotation

    private func completeScrub(translationX: CGFloat, velocityX: CGFloat, justMountedOverlay: Bool) {
        guard var current = active, !current.isFinishing else { return }
        stopDisplayLink()

        let rawProgress = signedProgress(for: current, translationX: translationX)
        let targetSteps = LayerScrubMath.targetStepsOnRelease(
            progress: rawProgress,
            velocityPointsPerSec: velocityX,
            layerCount: current.layers.count,
            stepPoints: Self.stepPoints
        )

        if targetSteps == 0 {
            animateSnapBackToOrigin()
            return
        }

        let sessionID = current.id
        current.isFinishing = true
        current.targetSteps = targetSteps
        current.committedSteps = 0
        current.pendingReorderTokens = []
        current.settleAnimDone = false
        active = current

        if targetSteps != current.lastDetentIndex {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }

        // Gate 1: Run verified Z-order rotation on a background queue while the overlay hides the desktop.
        dispatchDeltaReorder(sessionID: sessionID, newTarget: targetSteps)
        scheduleSafetyTimeout(sessionID: sessionID)

        // Gate 2: Drive the exact same `applyScrubLayout` path as manual dragging from the exact
        // currently-displayed progress (0.0 on a quick flick!) with zero double-easing and zero jump.
        let startProgress = current.displayedVisualProgress
        let targetProgress = CGFloat(targetSteps)
        let remaining = abs(targetProgress - startProgress)
        let minDuration = originPromoteLayer != nil ? 0.22 : 0.18
        let duration = max(minDuration, min(0.32, 0.25 * Double(remaining)))

        let signedDir: CGFloat = targetProgress >= startProgress ? 1.0 : -1.0
        let directedVelStepsPerSec = (velocityX * signedDir) / Self.stepPoints
        let rawSlope = remaining > 0.01 ? (directedVelStepsPerSec * CGFloat(duration)) / remaining : 1.2
        let initialSlope = min(1.8, max(0.95, rawSlope))

        startDisplayLink(
            sessionID: sessionID,
            from: startProgress,
            to: targetProgress,
            duration: duration,
            initialSlope: initialSlope,
            waitOneFrame: justMountedOverlay
        ) { [weak self] in
            self?.markSettleAnimDone(sessionID: sessionID)
        }
    }

    private func dispatchDeltaReorder(sessionID: UUID, newTarget: Int) {
        guard var current = active, current.id == sessionID else { return }
        let delta = newTarget - current.committedSteps
        let effectiveRotation = LayerScrubMath.wrappedIndex(delta, layerCount: current.layers.count)
        let baseLayers = WindowLayerEngine.rotated(current.layers, by: current.committedSteps)
        let pureOrder = WindowLayerEngine.rotated(current.layers, by: newTarget)
        let desiredOrder = WindowLayerEngine.rotatedWithOriginAdjacent(
            current.layers,
            by: newTarget,
            originWindowIDs: current.originWindowIDs
        )
        let isReordered = desiredOrder.map(\.windowIDs) != pureOrder.map(\.windowIDs)
        let needsArbitraryOrder = current.appliedArbitraryOrder || isReordered

        current.committedSteps = newTarget
        if let landedIDs = desiredOrder.first?.windowIDs, newTarget != 0 {
            onCommitLanded?(landedIDs)
        }

        if isReordered {
            mountOriginPromoteLayer(for: desiredOrder, targetSteps: newTarget, in: current)
        } else {
            clearOriginPromoteLayer()
        }

        if needsArbitraryOrder {
            current.appliedArbitraryOrder = true
            runTrackedSessionReorder(sessionID: sessionID, current: &current) { completion in
                WindowRaiser.applyLayerOrder(desiredOrder, completion: completion)
            }
            return
        }

        guard effectiveRotation > 0 else {
            active = current
            tryDismissOverlay(sessionID: sessionID)
            return
        }

        runTrackedSessionReorder(sessionID: sessionID, current: &current) { completion in
            WindowRaiser.rotateFrontLayersToBack(count: effectiveRotation, in: baseLayers, completion: completion)
        }
    }

    private func runTrackedSessionReorder(
        sessionID: UUID,
        current: inout ActiveSession,
        execute: (@escaping @MainActor @Sendable () -> Void) -> Void
    ) {
        let token = UUID()
        current.pendingReorderTokens.insert(token)
        active = current
        activeReorderTokens.insert(token)

        execute { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
                guard let self else { return }
                self.activeReorderTokens.remove(token)
                guard var latest = self.active, latest.id == sessionID else {
                    self.notifyIdleIfReady()
                    return
                }
                latest.pendingReorderTokens.remove(token)
                self.active = latest
                self.tryDismissOverlay(sessionID: sessionID)
                self.notifyIdleIfReady()
            }
        }
    }

    private func scheduleSafetyTimeout(sessionID: UUID) {
        finishSafetyWorkItem?.cancel()
        let safety = DispatchWorkItem { [weak self] in
            guard let self, let current = self.active, current.id == sessionID else { return }
            self.finishSafetyWorkItem = nil
            // Dismiss the frozen overlay without aborting the bounded AX reorder job mid-flight.
            self.activeReorderTokens.subtract(current.pendingReorderTokens)
            self.active = nil
            self.tearDownOverlay()
            self.notifyIdleIfReady()
        }
        finishSafetyWorkItem = safety
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: safety)
    }

    private func markSettleAnimDone(sessionID: UUID) {
        guard var latest = active, latest.id == sessionID else { return }
        latest.settleAnimDone = true
        active = latest
        tryDismissOverlay(sessionID: sessionID)
    }

    private func tryDismissOverlay(sessionID: UUID) {
        guard let current = active, current.id == sessionID else { return }
        guard current.settleAnimDone && current.pendingReorderTokens.isEmpty else { return }

        finishSafetyWorkItem?.cancel()
        finishSafetyWorkItem = nil
        active = nil
        tearDownOverlay()
        notifyIdleIfReady()
    }

    private func notifyIdleIfReady() {
        guard !isBusy else { return }
        onIdle?()
    }

    private func animateSnapBackToOrigin() {
        guard var current = active, !current.isFinishing else { return }
        stopDisplayLink()
        current.isFinishing = true
        current.targetSteps = 0
        current.settleAnimDone = false
        active = current
        let sessionID = current.id

        let startProgress = current.displayedVisualProgress
        guard !layerContainers.isEmpty, abs(startProgress) > 0.001 else {
            active = nil
            tearDownOverlay()
            notifyIdleIfReady()
            return
        }

        let duration = max(0.12, min(0.22, 0.20 * Double(abs(startProgress))))
        startDisplayLink(
            sessionID: sessionID,
            from: startProgress,
            to: 0.0,
            duration: duration,
            initialSlope: 1.0,
            waitOneFrame: false
        ) { [weak self] in
            guard let self, self.active?.id == sessionID else { return }
            self.active = nil
            self.tearDownOverlay()
            self.notifyIdleIfReady()
        }
    }

    private func startDisplayLink(
        sessionID: UUID,
        from startProgress: CGFloat,
        to targetProgress: CGFloat,
        duration: CFTimeInterval,
        initialSlope: CGFloat,
        waitOneFrame: Bool,
        onComplete: @escaping @MainActor () -> Void
    ) {
        stopDisplayLink()
        applyScrubLayout(progress: startProgress, applyDetent: false)

        guard let window = overlayWindow,
              duration > 0.001,
              (abs(targetProgress - startProgress) > 0.0005 || originPromoteLayer != nil) else {
            applyScrubLayout(progress: targetProgress, applyDetent: false, promoteOpacity: 1.0)
            onComplete()
            return
        }

        displayLinkDriver = DisplayLinkDriver(
            sessionID: sessionID,
            startProgress: startProgress,
            targetProgress: targetProgress,
            startTime: waitOneFrame ? 0 : CACurrentMediaTime(),
            duration: duration,
            initialSlope: initialSlope,
            waitOneFrame: waitOneFrame,
            promoteStartOpacity: CGFloat(originPromoteLayer?.opacity ?? 0.0),
            onComplete: onComplete
        )

        let link = window.displayLink(target: self, selector: #selector(handleDisplayLink(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        displayLinkDriver = nil
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        guard var driver = displayLinkDriver else {
            stopDisplayLink()
            return
        }
        guard active?.id == driver.sessionID else {
            stopDisplayLink()
            return
        }

        let now = link.timestamp
        if driver.startTime == 0 {
            driver.startTime = now
            displayLinkDriver = driver
            applyScrubLayout(progress: driver.startProgress, applyDetent: false)
            return
        }

        let rawT = CGFloat((now - driver.startTime) / driver.duration)
        if rawT >= 1.0 {
            let completion = driver.onComplete
            stopDisplayLink()
            applyScrubLayout(progress: driver.targetProgress, applyDetent: false, promoteOpacity: 1.0)
            completion()
            return
        }

        let easedT = LayerScrubMath.settleCurve(max(0, rawT), initialSlope: driver.initialSlope)
        let currentProgress = driver.startProgress + (driver.targetProgress - driver.startProgress) * easedT
        let promoteOpacity: Float? = originPromoteLayer != nil
            ? LayerScrubMath.originPromoteOpacity(
                progress: currentProgress,
                startProgress: driver.startProgress,
                targetProgress: driver.targetProgress,
                rawT: rawT,
                startOpacity: driver.promoteStartOpacity
            )
            : nil
        applyScrubLayout(progress: currentProgress, applyDetent: false, promoteOpacity: promoteOpacity)
    }

    /// Mounts a lightweight dissolve copy of the promoted slot-1 layer (reusing the already-captured
    /// snapshot) directly behind the landed front layer (`frontZ - 0.5`) so reordering glides
    /// smoothly over the settle curve without a 1-frame Z-pop or blinking non-overlapping regions.
    private func mountOriginPromoteLayer(for desiredOrder: [WindowLayer], targetSteps: Int, in current: ActiveSession) {
        guard desiredOrder.count >= 2,
              let scene = current.capturedScene,
              let rootLayer = overlayWindow?.contentView?.layer,
              let frontIdx = current.layers.firstIndex(where: { $0.windowIDs == desiredOrder[0].windowIDs }),
              let slot1Idx = current.layers.firstIndex(where: { $0.windowIDs == desiredOrder[1].windowIDs }),
              layerContainers.indices.contains(frontIdx),
              scene.layers.indices.contains(slot1Idx) else {
            clearOriginPromoteLayer()
            return
        }

        let frontZ = layerContainers[frontIdx].zPosition
        if let existing = originPromoteLayer, originPromoteSlot1Index == slot1Idx {
            originPromoteFrontIndex = frontIdx
            let canKeepOpacity = targetSteps > 0
                || current.displayedVisualProgress <= CGFloat(targetSteps) + (1.0 - LayerScrubMath.pullInSwapPoint)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            existing.zPosition = frontZ - 0.5
            if !canKeepOpacity {
                existing.opacity = 0.0
            }
            CATransaction.commit()
            return
        }

        clearOriginPromoteLayer()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let promote = makeLayerContainer(
            snapshot: scene.layers[slot1Idx],
            bounds: CGRect(origin: .zero, size: current.screen.frame.size),
            scale: current.screen.backingScaleFactor,
            zPosition: frontZ - 0.5
        )
        promote.opacity = 0.0
        rootLayer.addSublayer(promote)
        CATransaction.commit()
        originPromoteLayer = promote
        originPromoteFrontIndex = frontIdx
        originPromoteSlot1Index = slot1Idx
    }

    private func clearOriginPromoteLayer() {
        originPromoteLayer?.removeFromSuperlayer()
        originPromoteLayer = nil
        originPromoteFrontIndex = nil
        originPromoteSlot1Index = nil
    }

    private func commitFallbackOrder(current: ActiveSession, translationX: CGFloat, velocityX: CGFloat) {
        let progress = LayerScrubMath.signedProgress(
            translationPoints: translationX,
            layerCount: current.layers.count,
            stepPoints: Self.stepPoints
        )
        let targetSteps = LayerScrubMath.targetStepsOnRelease(
            progress: progress,
            velocityPointsPerSec: velocityX,
            layerCount: current.layers.count,
            stepPoints: Self.stepPoints
        )
        guard targetSteps != 0 else { return }

        let pureOrder = WindowLayerEngine.rotated(current.layers, by: targetSteps)
        let desiredOrder = WindowLayerEngine.rotatedWithOriginAdjacent(
            current.layers,
            by: targetSteps,
            originWindowIDs: current.originWindowIDs
        )
        if let landedIDs = desiredOrder.first?.windowIDs {
            onCommitLanded?(landedIDs)
        }

        let token = UUID()
        if desiredOrder.map(\.windowIDs) != pureOrder.map(\.windowIDs) {
            activeReorderTokens.insert(token)
            WindowRaiser.applyLayerOrder(desiredOrder) { [weak self] in
                guard let self else { return }
                self.activeReorderTokens.remove(token)
                self.notifyIdleIfReady()
            }
            return
        }

        let effectiveRotation = LayerScrubMath.wrappedIndex(targetSteps, layerCount: current.layers.count)
        if effectiveRotation > 0 {
            activeReorderTokens.insert(token)
            WindowRaiser.rotateFrontLayersToBack(count: effectiveRotation, in: current.layers) { [weak self] in
                guard let self else { return }
                self.activeReorderTokens.remove(token)
                self.notifyIdleIfReady()
            }
        }
    }

    private func tearDownOverlay() {
        stopDisplayLink()
        clearOriginPromoteLayer()
        for c in layerContainers {
            c.removeAllAnimations()
        }
        layerContainers.removeAll()
        backdropLayer = nil
        overlayWindow?.orderOut(nil)
        overlayWindow = nil
    }

    private func makeTransform(tx: CGFloat, scale: CGFloat) -> CATransform3D {
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, tx, 0, 0)
        t = CATransform3DScale(t, scale, scale, 1.0)
        return t
    }

    // MARK: - Parallel Full-Scene Native 2x Retina ScreenCaptureKit Capture

    private nonisolated static func captureFullScene(
        displayID: CGDirectDisplayID,
        screenSize: CGSize,
        allLayerWindowIDs: [[CGWindowID]],
        backingScale: CGFloat
    ) async -> CapturedScene? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            )
            guard !Task.isCancelled else { return nil }
            guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else {
                return nil
            }

            let byID = Dictionary(content.windows.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
            let allNormalIDs = Set(allLayerWindowIDs.flatMap { $0 })
            let excludedAll = content.windows.filter { allNormalIDs.contains($0.windowID) || $0.windowLayer > 0 }
            let displayBounds = CGDisplayBounds(displayID)
            let scale = max(1.0, backingScale)

            async let wallpaperImg = captureDisplayImage(
                display: scDisplay,
                excluding: excludedAll,
                screenSize: screenSize,
                scale: scale
            )

            let total = allLayerWindowIDs.count
            let capturedPairs: [(Int, CapturedLayerSnapshot)] = await withTaskGroup(
                of: (Int, CapturedLayerSnapshot).self
            ) { group in
                for layerIdx in 0..<total {
                    let ids = allLayerWindowIDs[layerIdx]
                    let scWins = ids.compactMap { byID[$0] }
                    guard !scWins.isEmpty else { continue }
                    group.addTask {
                        let snap = await captureWindowGroup(
                            scWindows: scWins,
                            windowIDs: ids,
                            displayBounds: displayBounds,
                            scale: scale
                        )
                        return (layerIdx, snap)
                    }
                }
                var results: [(Int, CapturedLayerSnapshot)] = []
                results.reserveCapacity(total)
                for await pair in group {
                    results.append(pair)
                }
                return results
            }

            guard !Task.isCancelled else { return nil }
            var byLayerIdx: [Int: CapturedLayerSnapshot] = [:]
            for (idx, snap) in capturedPairs {
                byLayerIdx[idx] = snap
            }

            var ordered: [CapturedLayerSnapshot] = []
            ordered.reserveCapacity(total)
            for idx in 0..<total {
                if let snap = byLayerIdx[idx] {
                    ordered.append(snap)
                } else {
                    ordered.append(CapturedLayerSnapshot(windowIDs: allLayerWindowIDs[idx], windows: []))
                }
            }
            guard ordered.count >= 2, !ordered[0].windows.isEmpty else { return nil }

            let wallpaper = try await wallpaperImg
            return CapturedScene(
                displayID: displayID,
                layerWindowIDs: allLayerWindowIDs,
                wallpaper: wallpaper,
                layers: ordered
            )
        } catch {
            return nil
        }
    }

    private nonisolated static func captureDisplayImage(
        display: SCDisplay,
        excluding: [SCWindow],
        screenSize: CGSize,
        scale: CGFloat
    ) async throws -> CGImage {
        let filter = SCContentFilter(display: display, excludingWindows: excluding)
        let config = SCStreamConfiguration()
        config.width = max(1, Int((screenSize.width * scale).rounded()))
        config.height = max(1, Int((screenSize.height * scale).rounded()))
        config.showsCursor = false
        config.captureResolution = .best
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    private nonisolated static func captureWindowGroup(
        scWindows: [SCWindow],
        windowIDs: [CGWindowID],
        displayBounds: CGRect,
        scale: CGFloat
    ) async -> CapturedLayerSnapshot {
        let captured: [CapturedWindow] = await withTaskGroup(of: (Int, CapturedWindow?).self) { group in
            for (idx, scWin) in scWindows.enumerated() {
                group.addTask {
                    let filter = SCContentFilter(desktopIndependentWindow: scWin)
                    let config = SCStreamConfiguration()
                    config.width = max(1, Int((scWin.frame.width * scale).rounded()))
                    config.height = max(1, Int((scWin.frame.height * scale).rounded()))
                    config.showsCursor = false
                    config.shouldBeOpaque = false
                    config.ignoreShadowsSingleWindow = true
                    config.captureResolution = .best
                    guard let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else {
                        return (idx, nil)
                    }
                    let localFrame = WindowLayerEngine.quartzToLocalAppKitFrame(scWin.frame, inDisplayQuartzBounds: displayBounds)
                    return (idx, CapturedWindow(image: img, localFrame: localFrame))
                }
            }
            var ordered = Array<CapturedWindow?>(repeating: nil, count: scWindows.count)
            for await (idx, cap) in group {
                ordered[idx] = cap
            }
            return ordered.compactMap { $0 }
        }
        return CapturedLayerSnapshot(windowIDs: windowIDs, windows: captured)
    }
}
