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
/// zero Accessibility calls during the drag, Force Touch haptic detents, and seamless
/// background-queue Z-order rotation hidden behind the settle animation.
@MainActor
final class LayerSwipeAnimator {
    private static let stepPoints: CGFloat = LayerScrubMath.defaultStepPoints
    private static let glideDistance: CGFloat = 280

    private struct CapturedWindow: @unchecked Sendable {
        let image: CGImage
        let localFrame: CGRect
    }

    private struct CapturedLayerSnapshot: @unchecked Sendable {
        let windowIDs: [CGWindowID]
        let windows: [CapturedWindow]
    }

    private struct Stage1Scene: @unchecked Sendable {
        let displayID: CGDirectDisplayID
        let frontWindowIDs: [CGWindowID]
        let displayMinusFront: CGImage
        let frontLayer: CapturedLayerSnapshot
    }

    private struct Stage2Scene: @unchecked Sendable {
        let displayID: CGDirectDisplayID
        let layerWindowIDs: [[CGWindowID]]
        let wallpaper: CGImage
        let layers: [CapturedLayerSnapshot]
    }

    private final class PrewarmState {
        let id = UUID()
        let displayID: CGDirectDisplayID
        let layerWindowIDs: [[CGWindowID]]
        var stage1: Stage1Scene?
        var stage2: Stage2Scene?
        var stage1Task: Task<(Stage1Scene, SCShareableContent)?, Never>?
        var stage2Task: Task<Stage2Scene?, Never>?

        init(displayID: CGDirectDisplayID, layerWindowIDs: [[CGWindowID]]) {
            self.displayID = displayID
            self.layerWindowIDs = layerWindowIDs
        }

        func cancel() {
            stage1Task?.cancel()
            stage2Task?.cancel()
        }
    }

    private struct ActiveSession {
        let id: UUID
        let screen: NSScreen
        let displayID: CGDirectDisplayID
        let direction: SwipeDirection
        let layers: [WindowLayer]

        var isStage1Ready: Bool = false
        var hasFullLayers: Bool = false
        var isFinishing: Bool = false
        var catchUpUntil: CFTimeInterval = 0
        var latestTranslationX: CGFloat = 0
        var latestVelocityX: CGFloat = 0
        var lastDetentIndex: Int = 0
        var pendingEnd: (translationX: CGFloat, velocityX: CGFloat)?

        var settleAnimDone: Bool = false
        var reorderDone: Bool = false
        var fadeOverlayOnDismiss: Bool = false
    }

    private var prewarm: PrewarmState?
    private var active: ActiveSession?
    private var stage1Task: Task<Void, Never>?
    private var stage2Task: Task<Void, Never>?
    private var finishSafetyWorkItem: DispatchWorkItem?
    private var isReorderingWindows: Bool = false

    private var overlayWindow: PassiveOverlayWindow?
    private var backdropLayer: CALayer?
    private var layerContainers: [CALayer] = []

    var isBusy: Bool {
        active?.isFinishing == true || isReorderingWindows
    }

    deinit {
        prewarm?.cancel()
        stage1Task?.cancel()
        stage2Task?.cancel()
        finishSafetyWorkItem?.cancel()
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

    /// Starts two-stage native 2x Retina capture on 3-finger touch down:
    /// Stage 1 (~65ms): DisplayMinusL0 + L0 (instant smooth start with all underlying windows intact).
    /// Stage 2 (~120ms): Wallpaper + L1..Ln-1 reusing the same SCShareableContent for multi-layer scrub.
    func prewarmScene(
        screen: NSScreen,
        displayID: CGDirectDisplayID,
        layers: [WindowLayer],
        useLiveAnimation: Bool
    ) {
        clearPrewarm()
        guard active == nil, !isReorderingWindows, layers.count >= 2 else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard useLiveAnimation, !reduceMotion, Self.isScreenRecordingGranted() else { return }

        let allWindowIDs = layers.map(\.windowIDs)
        let state = PrewarmState(displayID: displayID, layerWindowIDs: allWindowIDs)
        let scale = screen.backingScaleFactor
        let screenSize = screen.frame.size
        let stateID = state.id

        state.stage1Task = Task<(Stage1Scene, SCShareableContent)?, Never> { [weak self] in
            let result = await Self.captureStage1(
                displayID: displayID,
                screenSize: screenSize,
                frontWindowIDs: allWindowIDs[0],
                backingScale: scale
            )
            guard let self, let (scene1, content) = result, !Task.isCancelled else { return nil }
            if self.prewarm?.id == stateID {
                state.stage1 = scene1
                state.stage2Task = Task<Stage2Scene?, Never> { [weak self] in
                    let scene2 = await Self.captureStage2(
                        content: content,
                        displayID: displayID,
                        screenSize: screenSize,
                        stage1: scene1,
                        allLayerWindowIDs: allWindowIDs,
                        backingScale: scale
                    )
                    if let self, let scene2, !Task.isCancelled, self.prewarm?.id == stateID {
                        state.stage2 = scene2
                    }
                    return scene2
                }
            }
            return (scene1, content)
        }

        prewarm = state
    }

    func clearPrewarm() {
        prewarm?.cancel()
        prewarm = nil
    }

    func flushPendingCommit() {
        guard let current = active, !current.isFinishing, let endState = current.pendingEnd else { return }
        stage1Task?.cancel()
        stage1Task = nil
        stage2Task?.cancel()
        stage2Task = nil
        finishSafetyWorkItem?.cancel()
        finishSafetyWorkItem = nil
        active = nil
        tearDownOverlay()

        let progress = LayerScrubMath.continuousProgress(
            translationPoints: endState.translationX,
            direction: current.direction,
            layerCount: current.layers.count,
            stepPoints: Self.stepPoints
        )
        let target = LayerScrubMath.targetIndexOnRelease(
            progress: progress,
            velocityPointsPerSec: endState.velocityX,
            direction: current.direction,
            layerCount: current.layers.count,
            stepPoints: Self.stepPoints
        )
        if target > 0 {
            isReorderingWindows = true
            WindowRaiser.rotateFrontLayersToBack(count: target, in: current.layers) { [weak self] in
                self?.isReorderingWindows = false
            }
        }
    }

    func cancelAll() {
        clearPrewarm()
        stage1Task?.cancel()
        stage1Task = nil
        stage2Task?.cancel()
        stage2Task = nil
        finishSafetyWorkItem?.cancel()
        finishSafetyWorkItem = nil
        active = nil
        tearDownOverlay()
    }

    func beginScrub(
        screen: NSScreen,
        displayID: CGDirectDisplayID,
        direction: SwipeDirection,
        layers: [WindowLayer],
        useLiveAnimation: Bool
    ) {
        let savedPrewarm = prewarm
        prewarm = nil

        stage1Task?.cancel()
        stage1Task = nil
        stage2Task?.cancel()
        stage2Task = nil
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
            direction: direction,
            layers: layers
        )

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard useLiveAnimation, !reduceMotion, Self.isScreenRecordingGranted() else {
            savedPrewarm?.cancel()
            return
        }

        let allWindowIDs = layers.map(\.windowIDs)
        let matchesPrewarm = (savedPrewarm?.displayID == displayID && savedPrewarm?.layerWindowIDs == allWindowIDs)
        if !matchesPrewarm {
            savedPrewarm?.cancel()
        }

        // Fast path 1: Full Stage 2 already finished during touch-down prewarm (0ms lag).
        if matchesPrewarm, let readyStage2 = savedPrewarm?.stage2 {
            mountFullScene(screen: screen, scene: readyStage2)
            return
        }

        // Fast path 2: Stage 1 already finished during prewarm; mount now (0ms lag) and await Stage 2 upgrade.
        if matchesPrewarm, let readyStage1 = savedPrewarm?.stage1 {
            mountStage1Scene(screen: screen, scene: readyStage1)
            if let existingStage2Task = savedPrewarm?.stage2Task {
                adoptStage2Upgrade(sessionID: sessionID, task: existingStage2Task)
            }
            return
        }

        // Fast path 3: Stage 1 is still in flight (or needs fresh capture).
        let adoptedStage1Task = matchesPrewarm ? savedPrewarm?.stage1Task : nil
        let scale = screen.backingScaleFactor
        let screenSize = screen.frame.size

        stage1Task = Task { [weak self] in
            let result: (Stage1Scene, SCShareableContent)?
            if let existing = adoptedStage1Task {
                result = await existing.value
            } else {
                result = await Self.captureStage1(
                    displayID: displayID,
                    screenSize: screenSize,
                    frontWindowIDs: allWindowIDs[0],
                    backingScale: scale
                )
            }

            guard let self, let current = self.active, current.id == sessionID else { return }
            self.stage1Task = nil

            guard let (scene1, content) = result else {
                if let endState = current.pendingEnd {
                    self.finishFallback(current: current, translationX: endState.translationX, velocityX: endState.velocityX)
                    self.active = nil
                }
                return
            }

            self.mountStage1Scene(screen: current.screen, scene: scene1)

            // If user already lifted fingers for a fast flick, finish right away with Stage 1.
            if let endState = self.active?.pendingEnd {
                self.completeScrub(translationX: endState.translationX, velocityX: endState.velocityX)
                return
            }

            if let latest = self.active {
                self.animateCatchUp(to: latest.latestTranslationX)
            }

            // Launch or adopt Stage 2 background upgrade for multi-layer scrubbing.
            let nextStage2Task: Task<Stage2Scene?, Never>
            if let existingStage2 = savedPrewarm?.stage2Task, matchesPrewarm {
                nextStage2Task = existingStage2
            } else {
                nextStage2Task = Task<Stage2Scene?, Never> {
                    await Self.captureStage2(
                        content: content,
                        displayID: displayID,
                        screenSize: screenSize,
                        stage1: scene1,
                        allLayerWindowIDs: allWindowIDs,
                        backingScale: scale
                    )
                }
            }
            self.adoptStage2Upgrade(sessionID: sessionID, task: nextStage2Task)
        }
    }

    func update(translationX: CGFloat, velocityX: CGFloat) {
        guard var current = active, !current.isFinishing else { return }
        current.latestTranslationX = translationX
        current.latestVelocityX = velocityX

        let progress = clampedProgress(for: current, translationX: translationX)
        let detent = LayerScrubMath.detentIndex(for: progress, layerCount: current.layers.count)
        if detent != current.lastDetentIndex {
            current.lastDetentIndex = detent
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        active = current

        if current.isStage1Ready && CACurrentMediaTime() >= current.catchUpUntil {
            applyScrubLayout(progress: progress, direction: current.direction)
        }
    }

    func end(translationX: CGFloat, velocityX: CGFloat) {
        guard var current = active, !current.isFinishing else { return }
        current.latestTranslationX = translationX
        current.latestVelocityX = velocityX
        active = current

        if !current.isStage1Ready {
            if stage1Task != nil {
                current.pendingEnd = (translationX, velocityX)
                active = current
                return
            }
            finishFallback(current: current, translationX: translationX, velocityX: velocityX)
            active = nil
            return
        }

        completeScrub(translationX: translationX, velocityX: velocityX)
    }

    func cancel() {
        clearPrewarm()
        guard let current = active else { return }
        if !current.isStage1Ready {
            cancelAll()
            return
        }
        if current.isFinishing { return }
        animateSnapBackToOrigin()
    }

    // MARK: - Overlay Mounting & Seamless Stage 1 -> Stage 2 Upgrade

    private func adoptStage2Upgrade(sessionID: UUID, task: Task<Stage2Scene?, Never>) {
        stage2Task?.cancel()
        stage2Task = Task { [weak self] in
            let scene2 = await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
            guard let self, var current = self.active, current.id == sessionID else { return }
            self.stage2Task = nil
            guard !current.isFinishing, let scene2 else { return }
            let prevProgress = self.clampedProgress(for: current, translationX: current.latestTranslationX)
            self.upgradeToFullScene(screen: current.screen, scene: scene2)
            current = self.active ?? current
            let newProgress = self.clampedProgress(for: current, translationX: current.latestTranslationX)
            if CACurrentMediaTime() >= current.catchUpUntil {
                if newProgress - prevProgress > 0.06 {
                    self.animateUpgradeCatchUp(from: prevProgress, to: newProgress)
                } else {
                    self.applyScrubLayout(progress: newProgress, direction: current.direction)
                }
            }
        }
    }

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

        // Clip below the Menu Bar so the real translucent Menu Bar always sits directly over live
        // wallpaper and never shows stale menu text from the previously active app behind it.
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

    private func mountStage1Scene(screen: NSScreen, scene: Stage1Scene) {
        guard var current = active, let rootLayer = ensureOverlayWindow(screen: screen) else { return }
        let bounds = CGRect(origin: .zero, size: screen.frame.size)
        let scale = screen.backingScaleFactor

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let bg = CALayer()
        bg.frame = bounds
        bg.contentsScale = scale
        bg.contentsGravity = .resize
        bg.contents = scene.displayMinusFront
        bg.zPosition = 0
        rootLayer.addSublayer(bg)
        backdropLayer = bg

        let frontContainer = makeLayerContainer(
            snapshot: scene.frontLayer,
            bounds: bounds,
            scale: scale,
            zPosition: 100
        )
        rootLayer.addSublayer(frontContainer)
        layerContainers = [frontContainer]

        CATransaction.commit()
        overlayWindow?.orderFrontRegardless()

        current.isStage1Ready = true
        current.hasFullLayers = false
        active = current
    }

    private func mountFullScene(screen: NSScreen, scene: Stage2Scene) {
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
        // Add sublayers strictly back-to-front so both GPU zPosition and sublayer order match macOS stacking.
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

        current.isStage1Ready = true
        current.hasFullLayers = true
        active = current
    }

    /// Seamlessly swaps `DisplayMinusL0` behind `layerContainers[0]` for `[Wallpaper2x, L1..Ln-1]`
    /// inside a single disabled-actions transaction (pixel-for-pixel identical at 1:1 scale).
    private func upgradeToFullScene(screen: NSScreen, scene: Stage2Scene) {
        guard var current = active, !current.hasFullLayers,
              let rootLayer = overlayWindow?.contentView?.layer,
              let frontContainer = layerContainers.first else {
            return
        }

        let bounds = CGRect(origin: .zero, size: screen.frame.size)
        let scale = screen.backingScaleFactor

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        backdropLayer?.contents = scene.wallpaper
        let total = scene.layers.count
        frontContainer.zPosition = CGFloat(2 * total)
        var containers = Array<CALayer?>(repeating: nil, count: total)
        containers[0] = frontContainer
        // Insert L_{n-1} ... L_1 strictly back-to-front right beneath frontContainer.
        for idx in stride(from: total - 1, through: 1, by: -1) {
            let c = makeLayerContainer(
                snapshot: scene.layers[idx],
                bounds: bounds,
                scale: scale,
                zPosition: CGFloat(2 * total - idx)
            )
            rootLayer.insertSublayer(c, below: frontContainer)
            containers[idx] = c
        }
        layerContainers = containers.compactMap { $0 }

        CATransaction.commit()

        current.hasFullLayers = true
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
        return container
    }

    // MARK: - 120fps Pure-GPU Scrub Layout (Zero AX Calls)

    private func clampedProgress(for current: ActiveSession, translationX: CGFloat) -> CGFloat {
        let raw = LayerScrubMath.continuousProgress(
            translationPoints: translationX,
            direction: current.direction,
            layerCount: current.layers.count,
            stepPoints: Self.stepPoints
        )
        if !current.hasFullLayers {
            return min(0.99, raw)
        }
        return raw
    }

    private func glidingPose(
        for eased: CGFloat,
        direction: SwipeDirection
    ) -> (transform: CATransform3D, opacity: Float) {
        let sign = CGFloat(direction.rawValue)
        let tx = sign * eased * Self.glideDistance
        let scale = 1.0 - 0.025 * eased
        // Keep the sliding layer 100% solid opaque across the first half of the glide (no text bleed),
        // then smoothly dissolve as it clears out of the way.
        let fade = LayerScrubMath.smoothstep(edge0: 0.50, edge1: 1.0, x: eased)
        let opacity = Float(max(0.0, 1.0 - fade))
        return (makeTransform(tx: tx, scale: scale), opacity)
    }

    private func applyScrubLayout(progress: CGFloat, direction: SwipeDirection) {
        guard !layerContainers.isEmpty else { return }

        let total = layerContainers.count
        let baseIndex = min(total - 1, max(0, Int(floor(progress))))
        let localT = max(0, progress - CGFloat(baseIndex))
        let eased = LayerScrubMath.detentEasedFraction(localT)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if total == 1 {
            // Stage 1 (only front layer separated): glide + fade until Stage 2 upgrades.
            let pose = glidingPose(for: eased, direction: direction)
            let front = layerContainers[0]
            front.removeAllAnimations()
            front.transform = pose.transform
            front.opacity = pose.opacity
        } else {
            // Stage 2 (full card deck): layers slide out, drop behind the stack at the midpoint,
            // and tuck smoothly into the back live while scrubbing.
            let activeCard = LayerScrubMath.cardDeckPose(eased: eased, direction: direction)
            for (idx, container) in layerContainers.enumerated() {
                container.removeAllAnimations()
                if idx < baseIndex {
                    container.zPosition = CGFloat(total - idx)
                    container.transform = CATransform3DIdentity
                    container.opacity = 1.0
                } else if idx == baseIndex && progress < CGFloat(total - 1) {
                    container.zPosition = activeCard.isBehindStack ? CGFloat(total - idx) : CGFloat(2 * total - idx)
                    container.transform = makeTransform(tx: activeCard.translationX, scale: activeCard.scale)
                    container.opacity = activeCard.opacity
                } else {
                    // Underlying layers stay razor-sharp 1:1 native 2x Retina in their exact real desktop positions.
                    container.zPosition = CGFloat(2 * total - idx)
                    container.transform = CATransform3DIdentity
                    container.opacity = 1.0
                }
            }
        }

        CATransaction.commit()
    }

    private func animateCatchUp(to translationX: CGFloat) {
        guard var current = active, let front = layerContainers.first else { return }
        let progress = clampedProgress(for: current, translationX: translationX)
        if progress < 0.04 {
            applyScrubLayout(progress: progress, direction: current.direction)
            return
        }

        let duration: CFTimeInterval = 0.055
        let sessionID = current.id
        current.catchUpUntil = CACurrentMediaTime() + duration
        active = current

        let eased = LayerScrubMath.detentEasedFraction(min(1.0, progress))
        let pose = glidingPose(for: eased, direction: current.direction)
        let timing = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, var latest = self.active, latest.id == sessionID, !latest.isFinishing else { return }
            latest.catchUpUntil = 0
            self.active = latest
            let latestProgress = self.clampedProgress(for: latest, translationX: latest.latestTranslationX)
            self.applyScrubLayout(progress: latestProgress, direction: latest.direction)
        }
        applyBasic(layer: front, keyPath: "transform", from: CATransform3DIdentity, to: pose.transform, duration: duration, timing: timing)
        applyBasic(layer: front, keyPath: "opacity", from: Float(1.0), to: pose.opacity, duration: duration, timing: timing)
        CATransaction.commit()
    }

    private func animateUpgradeCatchUp(from prevProgress: CGFloat, to targetProgress: CGFloat) {
        guard var current = active, !layerContainers.isEmpty else { return }
        let total = layerContainers.count
        let baseIndex = min(total - 1, max(0, Int(floor(targetProgress))))
        guard baseIndex > 0 else {
            applyScrubLayout(progress: targetProgress, direction: current.direction)
            return
        }

        applyScrubLayout(progress: prevProgress, direction: current.direction)
        let localT = max(0, targetProgress - CGFloat(baseIndex))
        let eased = LayerScrubMath.detentEasedFraction(localT)
        let activeCard = LayerScrubMath.cardDeckPose(eased: eased, direction: current.direction)
        let activeTransform = makeTransform(tx: activeCard.translationX, scale: activeCard.scale)

        let duration: CFTimeInterval = 0.055
        let sessionID = current.id
        current.catchUpUntil = CACurrentMediaTime() + duration
        active = current

        let timing = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for idx in 0..<baseIndex {
            layerContainers[idx].zPosition = CGFloat(total - idx)
        }
        if baseIndex < total {
            layerContainers[baseIndex].zPosition = activeCard.isBehindStack ? CGFloat(total - baseIndex) : CGFloat(2 * total - baseIndex)
        }
        CATransaction.commit()

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, var latest = self.active, latest.id == sessionID, !latest.isFinishing else { return }
            latest.catchUpUntil = 0
            self.active = latest
            let latestProgress = self.clampedProgress(for: latest, translationX: latest.latestTranslationX)
            self.applyScrubLayout(progress: latestProgress, direction: latest.direction)
        }
        for idx in 0..<baseIndex {
            let c = layerContainers[idx]
            let fromT = c.presentation()?.transform ?? c.transform
            let fromO = c.presentation()?.opacity ?? c.opacity
            applyBasic(layer: c, keyPath: "transform", from: fromT, to: CATransform3DIdentity, duration: duration, timing: timing)
            applyBasic(layer: c, keyPath: "opacity", from: fromO, to: Float(1.0), duration: duration, timing: timing)
        }
        if baseIndex < total {
            let activeLayer = layerContainers[baseIndex]
            applyBasic(layer: activeLayer, keyPath: "transform", from: CATransform3DIdentity, to: activeTransform, duration: duration, timing: timing)
            applyBasic(layer: activeLayer, keyPath: "opacity", from: Float(1.0), to: activeCard.opacity, duration: duration, timing: timing)
        }
        CATransaction.commit()
    }

    // MARK: - Release Settle + Hidden Background Z-Order Rotation

    private func completeScrub(translationX: CGFloat, velocityX: CGFloat) {
        guard var current = active, !current.isFinishing else { return }

        let progress = clampedProgress(for: current, translationX: translationX)
        let selectableCount = current.hasFullLayers ? current.layers.count : 2
        let targetIndex = LayerScrubMath.targetIndexOnRelease(
            progress: progress,
            velocityPointsPerSec: velocityX,
            direction: current.direction,
            layerCount: selectableCount,
            stepPoints: Self.stepPoints
        )

        if targetIndex == 0 {
            animateSnapBackToOrigin()
            return
        }

        // Cancel unneeded Stage 2 work if we are finishing a quick 1-layer flick.
        if !current.hasFullLayers {
            stage2Task?.cancel()
            stage2Task = nil
        }

        current.isFinishing = true
        current.settleAnimDone = false
        current.reorderDone = false
        current.fadeOverlayOnDismiss = !current.hasFullLayers
        active = current

        let sessionID = current.id
        if targetIndex != current.lastDetentIndex {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }

        // Gate 1: Run verified Z-order rotation on a background queue while our opaque 2x overlay hides the desktop.
        // Wait 1 vsync (16ms) after WindowRaiser confirms the new Z-order so WindowServer finishes compositing.
        isReorderingWindows = true
        WindowRaiser.rotateFrontLayersToBack(count: targetIndex, in: current.layers) { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
                guard let self else { return }
                self.isReorderingWindows = false
                guard var latest = self.active, latest.id == sessionID else { return }
                latest.reorderDone = true
                self.active = latest
                self.tryDismissOverlay(sessionID: sessionID)
            }
        }

        // Safety timer so the overlay can never get stuck if an app ignores AX IPC.
        let safety = DispatchWorkItem { [weak self] in
            guard let self, self.active?.id == sessionID else { return }
            self.isReorderingWindows = false
            self.active = nil
            self.tearDownOverlay()
        }
        finishSafetyWorkItem = safety
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: safety)

        // Gate 2: Settle layers cleanly.
        // In Stage 2 (full card deck), layers already behind the stack glide straight home while any
        // layer still in front (e.g. a fast short flick) arcs out to peak and then tucks behind.
        let easeOut = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        let total = layerContainers.count

        if current.hasFullLayers {
            let peakPose = LayerScrubMath.cardDeckPose(eased: LayerScrubMath.cardDeckSwapPoint, direction: current.direction)
            let peakTransform = makeTransform(tx: peakPose.translationX, scale: peakPose.scale)
            var needsFlipIndices: [Int] = []
            for idx in 0..<min(targetIndex, total) {
                if layerContainers[idx].zPosition > CGFloat(total) {
                    needsFlipIndices.append(idx)
                }
            }
            let phase1Duration: CFTimeInterval = needsFlipIndices.isEmpty ? 0.13 : 0.11

            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                self?.finishBackTuckAndMarkAnimDone(
                    sessionID: sessionID,
                    targetIndex: targetIndex,
                    needsFlipIndices: needsFlipIndices
                )
            }
            for (idx, container) in layerContainers.enumerated() {
                let fromT = container.presentation()?.transform ?? container.transform
                let fromO = container.presentation()?.opacity ?? container.opacity
                if idx < targetIndex {
                    if needsFlipIndices.contains(idx) {
                        applyBasic(layer: container, keyPath: "transform", from: fromT, to: peakTransform, duration: phase1Duration, timing: easeOut)
                        applyBasic(layer: container, keyPath: "opacity", from: fromO, to: peakPose.opacity, duration: phase1Duration, timing: easeOut)
                    } else {
                        // Already tucked behind the stack during live scrubbing; glide cleanly to rest.
                        applyBasic(layer: container, keyPath: "transform", from: fromT, to: CATransform3DIdentity, duration: phase1Duration, timing: easeOut)
                        applyBasic(layer: container, keyPath: "opacity", from: fromO, to: Float(1.0), duration: phase1Duration, timing: easeOut)
                    }
                } else {
                    container.zPosition = CGFloat(2 * total - idx)
                    applyBasic(layer: container, keyPath: "transform", from: fromT, to: CATransform3DIdentity, duration: phase1Duration, timing: easeOut)
                    applyBasic(layer: container, keyPath: "opacity", from: fromO, to: Float(1.0), duration: phase1Duration, timing: easeOut)
                }
            }
            CATransaction.commit()
        } else {
            let exitPose = glidingPose(for: 1.0, direction: current.direction)
            let glideDuration: CFTimeInterval = 0.15

            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                self?.finishBackTuckAndMarkAnimDone(sessionID: sessionID, targetIndex: targetIndex, needsFlipIndices: [])
            }
            for (idx, container) in layerContainers.enumerated() {
                let fromT = container.presentation()?.transform ?? container.transform
                let fromO = container.presentation()?.opacity ?? container.opacity
                if idx < targetIndex {
                    if fromO > 0.01 {
                        applyBasic(layer: container, keyPath: "transform", from: fromT, to: exitPose.transform, duration: glideDuration, timing: easeOut)
                        applyBasic(layer: container, keyPath: "opacity", from: fromO, to: Float(0.0), duration: glideDuration * 0.85, timing: easeOut)
                    } else {
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        container.transform = exitPose.transform
                        container.opacity = 0.0
                        CATransaction.commit()
                    }
                } else {
                    applyBasic(layer: container, keyPath: "transform", from: fromT, to: CATransform3DIdentity, duration: glideDuration, timing: easeOut)
                    applyBasic(layer: container, keyPath: "opacity", from: fromO, to: Float(1.0), duration: glideDuration, timing: easeOut)
                }
            }
            CATransaction.commit()
        }
    }

    private func finishBackTuckAndMarkAnimDone(sessionID: UUID, targetIndex: Int, needsFlipIndices: [Int]) {
        guard var current = active, current.id == sessionID else { return }

        if !current.hasFullLayers || needsFlipIndices.isEmpty {
            current.settleAnimDone = true
            active = current
            tryDismissOverlay(sessionID: sessionID)
            return
        }

        // Drop any remaining flicked layer behind the stack at its peak offset, then slide smoothly to rest.
        let ease = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        let peakPose = LayerScrubMath.cardDeckPose(eased: LayerScrubMath.cardDeckSwapPoint, direction: current.direction)
        let peakTransform = makeTransform(tx: peakPose.translationX, scale: peakPose.scale)
        let total = layerContainers.count
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for idx in needsFlipIndices where idx < total {
            let c = layerContainers[idx]
            c.removeAllAnimations()
            c.zPosition = CGFloat(total - idx)
            c.transform = peakTransform
            c.opacity = peakPose.opacity
        }
        CATransaction.commit()

        let tuckDuration: CFTimeInterval = 0.14
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, var latest = self.active, latest.id == sessionID else { return }
            latest.settleAnimDone = true
            self.active = latest
            self.tryDismissOverlay(sessionID: sessionID)
        }
        for idx in needsFlipIndices where idx < total {
            let c = layerContainers[idx]
            applyBasic(layer: c, keyPath: "transform", from: peakTransform, to: CATransform3DIdentity, duration: tuckDuration, timing: ease)
            applyBasic(layer: c, keyPath: "opacity", from: peakPose.opacity, to: Float(1.0), duration: tuckDuration, timing: ease)
        }
        CATransaction.commit()
    }

    private func tryDismissOverlay(sessionID: UUID) {
        guard let current = active, current.id == sessionID else { return }
        guard current.settleAnimDone && current.reorderDone else { return }

        finishSafetyWorkItem?.cancel()
        finishSafetyWorkItem = nil

        if current.fadeOverlayOnDismiss, let window = overlayWindow {
            // Stage 1 quick-flick path: smooth dissolve eases any exposed back-sliver of L0 into place.
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                window.animator().alphaValue = 0.0
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self, self.active?.id == sessionID else { return }
                    self.active = nil
                    self.tearDownOverlay()
                }
            })
        } else {
            active = nil
            tearDownOverlay()
        }
    }

    private func animateSnapBackToOrigin() {
        guard var current = active, !current.isFinishing else { return }
        current.isFinishing = true
        active = current
        let sessionID = current.id

        stage2Task?.cancel()
        stage2Task = nil

        guard !layerContainers.isEmpty else {
            active = nil
            tearDownOverlay()
            return
        }

        let duration: CFTimeInterval = 0.18
        let easeOut = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

        let total = layerContainers.count
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.active?.id == sessionID else { return }
            self.active = nil
            self.tearDownOverlay()
        }
        for (idx, container) in layerContainers.enumerated() {
            container.zPosition = CGFloat(2 * total - idx)
            let fromT = container.presentation()?.transform ?? container.transform
            let fromO = container.presentation()?.opacity ?? container.opacity
            applyBasic(layer: container, keyPath: "transform", from: fromT, to: CATransform3DIdentity, duration: duration, timing: easeOut)
            applyBasic(layer: container, keyPath: "opacity", from: fromO, to: Float(1.0), duration: duration, timing: easeOut)
        }
        CATransaction.commit()
    }

    private func finishFallback(current: ActiveSession, translationX: CGFloat, velocityX: CGFloat) {
        let progress = LayerScrubMath.continuousProgress(
            translationPoints: translationX,
            direction: current.direction,
            layerCount: current.layers.count,
            stepPoints: Self.stepPoints
        )
        let target = LayerScrubMath.targetIndexOnRelease(
            progress: progress,
            velocityPointsPerSec: velocityX,
            direction: current.direction,
            layerCount: current.layers.count,
            stepPoints: Self.stepPoints
        )
        if target > 0 {
            isReorderingWindows = true
            WindowRaiser.rotateFrontLayersToBack(count: target, in: current.layers) { [weak self] in
                self?.isReorderingWindows = false
            }
        }
    }

    private func tearDownOverlay() {
        for c in layerContainers {
            c.removeAllAnimations()
        }
        layerContainers.removeAll()
        backdropLayer = nil
        overlayWindow?.orderOut(nil)
        overlayWindow = nil
    }

    // MARK: - CoreAnimation Helpers

    private func makeTransform(tx: CGFloat, scale: CGFloat) -> CATransform3D {
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, tx, 0, 0)
        t = CATransform3DScale(t, scale, scale, 1.0)
        return t
    }

    private func applyBasic<T>(
        layer: CALayer,
        keyPath: String,
        from: T,
        to: T,
        duration: CFTimeInterval,
        timing: CAMediaTimingFunction
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.setValue(to, forKeyPath: keyPath)
        CATransaction.commit()

        let anim = CABasicAnimation(keyPath: keyPath)
        anim.fromValue = from
        anim.toValue = to
        anim.duration = duration
        anim.timingFunction = timing
        layer.add(anim, forKey: "macbits.\(keyPath)")
    }

    // MARK: - Two-Stage Full Native 2x Retina ScreenCaptureKit Pipeline

    private static func captureStage1(
        displayID: CGDirectDisplayID,
        screenSize: CGSize,
        frontWindowIDs: [CGWindowID],
        backingScale: CGFloat
    ) async -> (Stage1Scene, SCShareableContent)? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            )
            guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else {
                return nil
            }
            let byID = Dictionary(uniqueKeysWithValues: content.windows.map { ($0.windowID, $0) })
            let frontSet = Set(frontWindowIDs)
            // Exclude front layer windows plus all above-normal system/floating windows (Menu Bar, Dock,
            // floating status overlays) so they never get baked behind moving windows or the live Menu Bar.
            let excludedFront = content.windows.filter { frontSet.contains($0.windowID) || $0.windowLayer > 0 }
            let frontSCWindows = frontWindowIDs.compactMap { byID[$0] }
            guard !frontSCWindows.isEmpty else { return nil }

            let displayBounds = CGDisplayBounds(displayID)
            let scale = max(1.0, backingScale)

            async let backdropImage = captureDisplayImage(
                display: scDisplay,
                excluding: excludedFront,
                screenSize: screenSize,
                scale: scale
            )
            async let frontSnapshot = captureWindowGroup(
                scWindows: frontSCWindows,
                windowIDs: frontWindowIDs,
                displayBounds: displayBounds,
                scale: scale
            )

            let (bg, front) = try await (backdropImage, frontSnapshot)
            let scene = Stage1Scene(
                displayID: displayID,
                frontWindowIDs: frontWindowIDs,
                displayMinusFront: bg,
                frontLayer: front
            )
            return (scene, content)
        } catch {
            return nil
        }
    }

    private static func captureStage2(
        content: SCShareableContent,
        displayID: CGDirectDisplayID,
        screenSize: CGSize,
        stage1: Stage1Scene,
        allLayerWindowIDs: [[CGWindowID]],
        backingScale: CGFloat
    ) async -> Stage2Scene? {
        do {
            guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else {
                return nil
            }
            let byID = Dictionary(uniqueKeysWithValues: content.windows.map { ($0.windowID, $0) })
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

            let restCount = max(0, allLayerWindowIDs.count - 1)
            for layerIdx in 1..<allLayerWindowIDs.count {
                let ids = allLayerWindowIDs[layerIdx]
                let scWins = ids.compactMap { byID[$0] }
                if scWins.count != ids.count {
                    return nil
                }
            }

            let restLayers: [CapturedLayerSnapshot] = try await withThrowingTaskGroup(of: (Int, CapturedLayerSnapshot).self) { group in
                for layerIdx in 1..<allLayerWindowIDs.count {
                    let ids = allLayerWindowIDs[layerIdx]
                    let scWins = ids.compactMap { byID[$0] }
                    group.addTask {
                        let snap = try await captureWindowGroup(
                            scWindows: scWins,
                            windowIDs: ids,
                            displayBounds: displayBounds,
                            scale: scale
                        )
                        return (layerIdx - 1, snap)
                    }
                }

                var ordered = Array<CapturedLayerSnapshot?>(repeating: nil, count: restCount)
                for try await (idx, snap) in group {
                    ordered[idx] = snap
                }
                return ordered.compactMap { $0 }
            }
            guard restLayers.count == restCount else { return nil }

            let wallpaper = try await wallpaperImg
            return Stage2Scene(
                displayID: displayID,
                layerWindowIDs: allLayerWindowIDs,
                wallpaper: wallpaper,
                layers: [stage1.frontLayer] + restLayers
            )
        } catch {
            return nil
        }
    }

    private static func captureDisplayImage(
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

    private static func captureWindowGroup(
        scWindows: [SCWindow],
        windowIDs: [CGWindowID],
        displayBounds: CGRect,
        scale: CGFloat
    ) async throws -> CapturedLayerSnapshot {
        let captured: [CapturedWindow] = try await withThrowingTaskGroup(of: (Int, CapturedWindow).self) { group in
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
                    let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                    let localFrame = WindowLayerEngine.quartzToLocalAppKitFrame(scWin.frame, inDisplayQuartzBounds: displayBounds)
                    return (idx, CapturedWindow(image: img, localFrame: localFrame))
                }
            }
            var ordered = Array<CapturedWindow?>(repeating: nil, count: scWindows.count)
            for try await (idx, cap) in group {
                ordered[idx] = cap
            }
            return ordered.compactMap { $0 }
        }
        return CapturedLayerSnapshot(windowIDs: windowIDs, windows: captured)
    }
}
