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

    private struct Stage1LeftScene: @unchecked Sendable {
        let displayID: CGDirectDisplayID
        let backWindowIDs: [CGWindowID]
        let backLayer: CapturedLayerSnapshot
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
        var stage1Right: Stage1Scene?
        var stage1Left: Stage1LeftScene?
        var stage2: Stage2Scene?
        var stage1RightTask: Task<(Stage1Scene, SCShareableContent)?, Never>?
        var stage1LeftTask: Task<(Stage1LeftScene, SCShareableContent)?, Never>?
        var stage2Task: Task<Stage2Scene?, Never>?

        init(displayID: CGDirectDisplayID, layerWindowIDs: [[CGWindowID]]) {
            self.displayID = displayID
            self.layerWindowIDs = layerWindowIDs
        }

        func cancel() {
            stage1RightTask?.cancel()
            stage1LeftTask?.cancel()
            stage2Task?.cancel()
        }
    }

    private struct ActiveSession {
        let id: UUID
        let screen: NSScreen
        let displayID: CGDirectDisplayID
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
    private var stage1BackContainer: CALayer?

    var onIdle: (@MainActor () -> Void)?

    var isBusy: Bool {
        if isReorderingWindows { return true }
        if let current = active, current.isFinishing, !current.reorderDone { return true }
        return false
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

        // Fetch SCShareableContent once, then launch minimal direction-specific Stage 1 captures in parallel:
        // Left Stage 1 = backLayer only (1 image, fastest); Right Stage 1 = displayMinusFront + frontLayer (2 images).
        let contentTask = Task<SCShareableContent?, Never> {
            try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        }

        state.stage1LeftTask = Task<(Stage1LeftScene, SCShareableContent)?, Never> { [weak self] in
            guard let content = await contentTask.value, !Task.isCancelled else { return nil }
            let result = await Self.captureStage1Left(
                content: content,
                displayID: displayID,
                backWindowIDs: allWindowIDs[allWindowIDs.count - 1],
                backingScale: scale
            )
            guard let self, let sceneLeft = result, !Task.isCancelled else { return nil }
            if self.prewarm?.id == stateID {
                state.stage1Left = sceneLeft
            }
            return (sceneLeft, content)
        }

        state.stage1RightTask = Task<(Stage1Scene, SCShareableContent)?, Never> { [weak self] in
            guard let content = await contentTask.value, !Task.isCancelled else { return nil }
            let result = await Self.captureStage1Right(
                content: content,
                displayID: displayID,
                screenSize: screenSize,
                frontWindowIDs: allWindowIDs[0],
                backingScale: scale
            )
            guard let self, let sceneRight = result, !Task.isCancelled else { return nil }
            if self.prewarm?.id == stateID {
                state.stage1Right = sceneRight
                state.stage2Task = Task<Stage2Scene?, Never> { [weak self] in
                    let preCapturedBack = await state.stage1LeftTask?.value?.0.backLayer
                    let scene2 = await Self.captureStage2(
                        content: content,
                        displayID: displayID,
                        screenSize: screenSize,
                        frontLayer: sceneRight.frontLayer,
                        backLayer: preCapturedBack,
                        allLayerWindowIDs: allWindowIDs,
                        backingScale: scale
                    )
                    if let self, let scene2, !Task.isCancelled, self.prewarm?.id == stateID {
                        state.stage2 = scene2
                    }
                    return scene2
                }
            }
            return (sceneRight, content)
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

        let progress = LayerScrubMath.signedProgress(
            translationPoints: endState.translationX,
            layerCount: current.layers.count,
            stepPoints: Self.stepPoints
        )
        let targetSteps = LayerScrubMath.targetStepsOnRelease(
            progress: progress,
            velocityPointsPerSec: endState.velocityX,
            layerCount: current.layers.count,
            stepPoints: Self.stepPoints
        )
        let effectiveRotation = LayerScrubMath.wrappedIndex(targetSteps, layerCount: current.layers.count)
        if effectiveRotation > 0 {
            isReorderingWindows = true
            WindowRaiser.rotateFrontLayersToBack(count: effectiveRotation, in: current.layers) { [weak self] in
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
        initialDirection: SwipeDirection = .right,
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

        let scale = screen.backingScaleFactor
        let screenSize = screen.frame.size

        // Fast path 2: Direction-specific Stage 1 already finished during prewarm (0ms lag).
        if initialDirection == .left, matchesPrewarm, let readyLeft = savedPrewarm?.stage1Left {
            mountStage1LeftScene(screen: screen, scene: readyLeft)
            if let existingStage2Task = savedPrewarm?.stage2Task {
                adoptStage2Upgrade(sessionID: sessionID, task: existingStage2Task)
            } else if let rightTask = savedPrewarm?.stage1RightTask {
                let upgradeTask = Task<Stage2Scene?, Never> {
                    guard let (sceneRight, content) = await rightTask.value else { return nil }
                    return await Self.captureStage2(
                        content: content,
                        displayID: displayID,
                        screenSize: screenSize,
                        frontLayer: sceneRight.frontLayer,
                        backLayer: readyLeft.backLayer,
                        allLayerWindowIDs: allWindowIDs,
                        backingScale: scale
                    )
                }
                adoptStage2Upgrade(sessionID: sessionID, task: upgradeTask)
            }
            return
        }

        if initialDirection == .right, matchesPrewarm, let readyRight = savedPrewarm?.stage1Right {
            mountStage1RightScene(screen: screen, scene: readyRight)
            if let existingStage2Task = savedPrewarm?.stage2Task {
                adoptStage2Upgrade(sessionID: sessionID, task: existingStage2Task)
            }
            return
        }

        // Fast path 3: Await ONLY the minimal Stage 1 capture needed for initialDirection.
        let adoptedLeftTask = matchesPrewarm ? savedPrewarm?.stage1LeftTask : nil
        let adoptedRightTask = matchesPrewarm ? savedPrewarm?.stage1RightTask : nil

        stage1Task = Task { [weak self] in
            if initialDirection == .left {
                let result: (Stage1LeftScene, SCShareableContent)?
                if let existing = adoptedLeftTask {
                    result = await existing.value
                } else {
                    result = await Self.captureStage1LeftStandalone(
                        displayID: displayID,
                        backWindowIDs: allWindowIDs[allWindowIDs.count - 1],
                        backingScale: scale
                    )
                }

                guard let self, let current = self.active, current.id == sessionID else { return }
                self.stage1Task = nil

                guard let (sceneLeft, content) = result else {
                    if let endState = current.pendingEnd {
                        self.finishFallback(current: current, translationX: endState.translationX, velocityX: endState.velocityX)
                        self.active = nil
                    }
                    return
                }

                self.mountStage1LeftScene(screen: current.screen, scene: sceneLeft)

                if let endState = self.active?.pendingEnd {
                    // Flush frame 0 of the newly-ordered overlay window, then run the full smooth glide on the next tick.
                    CATransaction.flush()
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.active?.id == sessionID else { return }
                        self.completeScrub(translationX: endState.translationX, velocityX: endState.velocityX)
                    }
                    return
                }

                if let latest = self.active {
                    self.animateCatchUp(to: latest.latestTranslationX)
                }

                let nextStage2Task: Task<Stage2Scene?, Never>
                if let existingStage2 = savedPrewarm?.stage2Task, matchesPrewarm {
                    nextStage2Task = existingStage2
                } else {
                    nextStage2Task = Task<Stage2Scene?, Never> {
                        await Self.captureStage2(
                            content: content,
                            displayID: displayID,
                            screenSize: screenSize,
                            frontLayer: nil,
                            backLayer: sceneLeft.backLayer,
                            allLayerWindowIDs: allWindowIDs,
                            backingScale: scale
                        )
                    }
                }
                self.adoptStage2Upgrade(sessionID: sessionID, task: nextStage2Task)
            } else {
                let result: (Stage1Scene, SCShareableContent)?
                if let existing = adoptedRightTask {
                    result = await existing.value
                } else {
                    result = await Self.captureStage1RightStandalone(
                        displayID: displayID,
                        screenSize: screenSize,
                        frontWindowIDs: allWindowIDs[0],
                        backingScale: scale
                    )
                }

                guard let self, let current = self.active, current.id == sessionID else { return }
                self.stage1Task = nil

                guard let (sceneRight, content) = result else {
                    if let endState = current.pendingEnd {
                        self.finishFallback(current: current, translationX: endState.translationX, velocityX: endState.velocityX)
                        self.active = nil
                    }
                    return
                }

                self.mountStage1RightScene(screen: current.screen, scene: sceneRight)

                if let endState = self.active?.pendingEnd {
                    // Flush frame 0 of the newly-ordered overlay window, then run the full smooth glide on the next tick.
                    CATransaction.flush()
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.active?.id == sessionID else { return }
                        self.completeScrub(translationX: endState.translationX, velocityX: endState.velocityX)
                    }
                    return
                }

                if let latest = self.active {
                    self.animateCatchUp(to: latest.latestTranslationX)
                }

                let nextStage2Task: Task<Stage2Scene?, Never>
                if let existingStage2 = savedPrewarm?.stage2Task, matchesPrewarm {
                    nextStage2Task = existingStage2
                } else {
                    nextStage2Task = Task<Stage2Scene?, Never> {
                        let preCapturedBack = await adoptedLeftTask?.value?.0.backLayer
                        return await Self.captureStage2(
                            content: content,
                            displayID: displayID,
                            screenSize: screenSize,
                            frontLayer: sceneRight.frontLayer,
                            backLayer: preCapturedBack,
                            allLayerWindowIDs: allWindowIDs,
                            backingScale: scale
                        )
                    }
                }
                self.adoptStage2Upgrade(sessionID: sessionID, task: nextStage2Task)
            }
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
            applyScrubLayout(progress: progress)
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
        let progress = clampedProgress(for: current, translationX: current.latestTranslationX)
        animateSnapBackToOrigin(fromProgress: progress)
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
                if abs(newProgress - prevProgress) > 0.06 {
                    self.animateUpgradeCatchUp(from: prevProgress, to: newProgress)
                } else {
                    self.applyScrubLayout(progress: newProgress)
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

    private func mountStage1RightScene(screen: NSScreen, scene: Stage1Scene) {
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
        stage1BackContainer = nil

        CATransaction.commit()
        overlayWindow?.orderFrontRegardless()

        current.isStage1Ready = true
        current.hasFullLayers = false
        active = current
    }

    private func mountStage1LeftScene(screen: NSScreen, scene: Stage1LeftScene) {
        guard var current = active, let rootLayer = ensureOverlayWindow(screen: screen) else { return }
        let bounds = CGRect(origin: .zero, size: screen.frame.size)
        let scale = screen.backingScaleFactor

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        backdropLayer = nil
        layerContainers = []

        let backContainer = makeLayerContainer(
            snapshot: scene.backLayer,
            bounds: bounds,
            scale: scale,
            zPosition: 200
        )
        let hiddenPullPose = LayerScrubMath.pullInPose(eased: 0, glideDistance: Self.glideDistance)
        backContainer.transform = makeTransform(tx: hiddenPullPose.translationX, scale: hiddenPullPose.scale)
        backContainer.opacity = hiddenPullPose.opacity
        rootLayer.addSublayer(backContainer)
        stage1BackContainer = backContainer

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

    /// Seamlessly upgrades either Stage 1 Right (`DisplayMinusL0 + L0`) or Stage 1 Left (`L_{n-1}` over live desktop)
    /// into the full `[Wallpaper2x, L0..Ln-1]` scene inside a single disabled-actions transaction.
    private func upgradeToFullScene(screen: NSScreen, scene: Stage2Scene) {
        guard var current = active, !current.hasFullLayers,
              let rootLayer = overlayWindow?.contentView?.layer else {
            return
        }

        let bounds = CGRect(origin: .zero, size: screen.frame.size)
        let scale = screen.backingScaleFactor
        let total = scene.layers.count
        guard total >= 2 else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if let bg = backdropLayer {
            bg.contents = scene.wallpaper
        } else {
            let bg = CALayer()
            bg.frame = bounds
            bg.contentsScale = scale
            bg.contentsGravity = .resize
            bg.contents = scene.wallpaper
            bg.zPosition = 0
            rootLayer.insertSublayer(bg, at: 0)
            backdropLayer = bg
        }

        let reusedFront = layerContainers.first
        let reusedBack = stage1BackContainer
        stage1BackContainer = nil

        var containers = Array<CALayer?>(repeating: nil, count: total)
        let frontContainer: CALayer
        if let existingFront = reusedFront {
            existingFront.zPosition = CGFloat(2 * total)
            frontContainer = existingFront
        } else {
            let c = makeLayerContainer(
                snapshot: scene.layers[0],
                bounds: bounds,
                scale: scale,
                zPosition: CGFloat(2 * total)
            )
            if let back = reusedBack {
                rootLayer.insertSublayer(c, below: back)
            } else {
                rootLayer.addSublayer(c)
            }
            frontContainer = c
        }
        containers[0] = frontContainer

        if let backContainer = reusedBack {
            containers[total - 1] = backContainer
        } else {
            let backContainer = makeLayerContainer(
                snapshot: scene.layers[total - 1],
                bounds: bounds,
                scale: scale,
                zPosition: CGFloat(total + 1)
            )
            rootLayer.insertSublayer(backContainer, below: frontContainer)
            containers[total - 1] = backContainer
        }

        if total >= 3 {
            for idx in stride(from: total - 2, through: 1, by: -1) {
                let c = makeLayerContainer(
                    snapshot: scene.layers[idx],
                    bounds: bounds,
                    scale: scale,
                    zPosition: CGFloat(2 * total - idx)
                )
                rootLayer.insertSublayer(c, below: frontContainer)
                containers[idx] = c
            }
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
        let raw = LayerScrubMath.signedProgress(
            translationPoints: translationX,
            layerCount: current.layers.count,
            stepPoints: Self.stepPoints
        )
        if !current.hasFullLayers {
            return max(-0.99, min(0.99, raw))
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

    private func applyScrubLayout(progress: CGFloat) {
        guard !layerContainers.isEmpty || stage1BackContainer != nil else { return }

        let total = layerContainers.count

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if total < 2 {
            // Stage 1: Right uses frontContainer over displayMinusFront; Left uses stage1BackContainer over live desktop.
            let front = layerContainers.first
            front?.removeAllAnimations()
            stage1BackContainer?.removeAllAnimations()

            if progress >= 0 {
                if let front {
                    let eased = LayerScrubMath.detentEasedFraction(min(1.0, progress))
                    let pose = glidingPose(for: eased, direction: .right)
                    front.transform = pose.transform
                    front.opacity = pose.opacity
                }
                if let back = stage1BackContainer {
                    let hidden = LayerScrubMath.pullInPose(eased: 0, glideDistance: Self.glideDistance)
                    back.transform = makeTransform(tx: hidden.translationX, scale: hidden.scale)
                    back.opacity = hidden.opacity
                }
            } else {
                front?.transform = CATransform3DIdentity
                front?.opacity = 1.0
                if let back = stage1BackContainer {
                    let eased = LayerScrubMath.detentEasedFraction(min(1.0, -progress))
                    let pose = LayerScrubMath.pullInPose(eased: eased, glideDistance: Self.glideDistance)
                    back.zPosition = 200
                    back.transform = makeTransform(tx: pose.translationX, scale: pose.scale)
                    back.opacity = pose.opacity
                }
            }
        } else if progress >= 0 {
            // Stage 2 forward (right swipe): looping card deck sending front layers to the back.
            let step = Int(floor(progress))
            let localT = progress - CGFloat(step)
            let eased = LayerScrubMath.detentEasedFraction(localT)
            let activeCard = LayerScrubMath.cardDeckPose(eased: eased, direction: .right)

            for (idx, container) in layerContainers.enumerated() {
                container.removeAllAnimations()
                let offset = LayerScrubMath.wrappedIndex(idx - step, layerCount: total)
                if offset == 0 {
                    container.zPosition = activeCard.isBehindStack ? CGFloat(total) : CGFloat(2 * total)
                    container.transform = makeTransform(tx: activeCard.translationX, scale: activeCard.scale)
                    container.opacity = activeCard.opacity
                } else {
                    // Underlying layers stay razor-sharp 1:1 native 2x Retina in their exact real desktop positions.
                    container.zPosition = CGFloat(2 * total - offset)
                    container.transform = CATransform3DIdentity
                    container.opacity = 1.0
                }
            }
        } else {
            // Stage 2 backward (left swipe): looping carousel pulling back layers in from the right onto the front.
            let negProgress = -progress
            let completedSteps = Int(floor(negProgress))
            let localT = negProgress - CGFloat(completedSteps)
            let eased = LayerScrubMath.detentEasedFraction(localT)
            let incomingPose = LayerScrubMath.pullInPose(eased: eased, glideDistance: Self.glideDistance)
            let baseTop = LayerScrubMath.wrappedIndex(-completedSteps, layerCount: total)

            for (idx, container) in layerContainers.enumerated() {
                container.removeAllAnimations()
                let offset = LayerScrubMath.wrappedIndex(idx - baseTop, layerCount: total)
                if offset == total - 1 {
                    if localT > 0.0001 {
                        container.zPosition = CGFloat(2 * total)
                        container.transform = makeTransform(tx: incomingPose.translationX, scale: incomingPose.scale)
                        container.opacity = incomingPose.opacity
                    } else {
                        container.zPosition = CGFloat(total)
                        container.transform = CATransform3DIdentity
                        container.opacity = 1.0
                    }
                } else {
                    container.zPosition = CGFloat(2 * total - 1 - offset)
                    container.transform = CATransform3DIdentity
                    container.opacity = 1.0
                }
            }
        }

        CATransaction.commit()
    }

    private func animateCatchUp(to translationX: CGFloat) {
        guard var current = active else { return }
        let progress = clampedProgress(for: current, translationX: translationX)
        if abs(progress) < 0.04 {
            applyScrubLayout(progress: progress)
            return
        }

        let duration: CFTimeInterval = 0.055
        let sessionID = current.id
        current.catchUpUntil = CACurrentMediaTime() + duration
        active = current

        let timing = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, var latest = self.active, latest.id == sessionID, !latest.isFinishing else { return }
            latest.catchUpUntil = 0
            self.active = latest
            let latestProgress = self.clampedProgress(for: latest, translationX: latest.latestTranslationX)
            self.applyScrubLayout(progress: latestProgress)
        }
        if progress > 0, let front = layerContainers.first {
            let eased = LayerScrubMath.detentEasedFraction(min(1.0, progress))
            let pose = glidingPose(for: eased, direction: .right)
            applyBasic(layer: front, keyPath: "transform", from: CATransform3DIdentity, to: pose.transform, duration: duration, timing: timing)
            applyBasic(layer: front, keyPath: "opacity", from: Float(1.0), to: pose.opacity, duration: duration, timing: timing)
        } else if progress < 0, let back = stage1BackContainer {
            let startPose = LayerScrubMath.pullInPose(eased: 0, glideDistance: Self.glideDistance)
            let eased = LayerScrubMath.detentEasedFraction(min(1.0, -progress))
            let targetPose = LayerScrubMath.pullInPose(eased: eased, glideDistance: Self.glideDistance)
            applyBasic(
                layer: back,
                keyPath: "transform",
                from: makeTransform(tx: startPose.translationX, scale: startPose.scale),
                to: makeTransform(tx: targetPose.translationX, scale: targetPose.scale),
                duration: duration,
                timing: timing
            )
            applyBasic(layer: back, keyPath: "opacity", from: startPose.opacity, to: targetPose.opacity, duration: duration, timing: timing)
        }
        CATransaction.commit()
    }

    private func animateUpgradeCatchUp(from prevProgress: CGFloat, to targetProgress: CGFloat) {
        guard var current = active, !layerContainers.isEmpty else { return }
        let total = layerContainers.count
        guard targetProgress >= 0 else {
            applyScrubLayout(progress: targetProgress)
            return
        }

        let step = Int(floor(targetProgress))
        guard step > 0 else {
            applyScrubLayout(progress: targetProgress)
            return
        }

        applyScrubLayout(progress: prevProgress)
        let localT = max(0, targetProgress - CGFloat(step))
        let eased = LayerScrubMath.detentEasedFraction(localT)
        let activeCard = LayerScrubMath.cardDeckPose(eased: eased, direction: .right)
        let activeTransform = makeTransform(tx: activeCard.translationX, scale: activeCard.scale)
        let activeIdx = LayerScrubMath.wrappedIndex(step, layerCount: total)

        let duration: CFTimeInterval = 0.055
        let sessionID = current.id
        current.catchUpUntil = CACurrentMediaTime() + duration
        active = current

        let timing = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (idx, container) in layerContainers.enumerated() {
            let offset = LayerScrubMath.wrappedIndex(idx - step, layerCount: total)
            if offset == 0 {
                container.zPosition = activeCard.isBehindStack ? CGFloat(total) : CGFloat(2 * total)
            } else {
                container.zPosition = CGFloat(2 * total - offset)
            }
        }
        CATransaction.commit()

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, var latest = self.active, latest.id == sessionID, !latest.isFinishing else { return }
            latest.catchUpUntil = 0
            self.active = latest
            let latestProgress = self.clampedProgress(for: latest, translationX: latest.latestTranslationX)
            self.applyScrubLayout(progress: latestProgress)
        }
        for (idx, container) in layerContainers.enumerated() {
            let fromT = container.presentation()?.transform ?? container.transform
            let fromO = container.presentation()?.opacity ?? container.opacity
            if idx == activeIdx {
                applyBasic(layer: container, keyPath: "transform", from: fromT, to: activeTransform, duration: duration, timing: timing)
                applyBasic(layer: container, keyPath: "opacity", from: fromO, to: activeCard.opacity, duration: duration, timing: timing)
            } else {
                applyBasic(layer: container, keyPath: "transform", from: fromT, to: CATransform3DIdentity, duration: duration, timing: timing)
                applyBasic(layer: container, keyPath: "opacity", from: fromO, to: Float(1.0), duration: duration, timing: timing)
            }
        }
        CATransaction.commit()
    }

    // MARK: - Release Settle + Hidden Background Z-Order Rotation

    private func completeScrub(translationX: CGFloat, velocityX: CGFloat) {
        guard var current = active, !current.isFinishing else { return }

        let progress = clampedProgress(for: current, translationX: translationX)
        let maxStepMag: Int? = current.hasFullLayers ? nil : 1
        let targetSteps = LayerScrubMath.targetStepsOnRelease(
            progress: progress,
            velocityPointsPerSec: velocityX,
            layerCount: current.layers.count,
            stepPoints: Self.stepPoints,
            maxStepMagnitude: maxStepMag
        )

        if targetSteps == 0 {
            animateSnapBackToOrigin(fromProgress: progress)
            return
        }

        // Cancel unneeded Stage 2 work if we are finishing a quick 1-layer flick.
        if !current.hasFullLayers {
            stage2Task?.cancel()
            stage2Task = nil
        }

        let effectiveRotation = LayerScrubMath.wrappedIndex(targetSteps, layerCount: current.layers.count)
        let deferReorderUntilLanded = (!current.hasFullLayers && targetSteps < 0 && backdropLayer == nil)
        current.isFinishing = true
        current.settleAnimDone = false
        current.reorderDone = (effectiveRotation == 0)
        current.fadeOverlayOnDismiss = !current.hasFullLayers && targetSteps > 0
        active = current

        let sessionID = current.id
        if targetSteps != current.lastDetentIndex {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }

        let startWindowReorder = { [weak self] in
            guard let self, effectiveRotation > 0 else { return }
            self.isReorderingWindows = true
            WindowRaiser.rotateFrontLayersToBack(count: effectiveRotation, in: current.layers) { [weak self] in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
                    guard let self else { return }
                    self.isReorderingWindows = false
                    guard var latest = self.active, latest.id == sessionID else {
                        self.notifyIdleIfReady()
                        return
                    }
                    latest.reorderDone = true
                    self.active = latest
                    self.tryDismissOverlay(sessionID: sessionID)
                    self.notifyIdleIfReady()
                }
            }
        }

        // Gate 1: Run verified Z-order rotation on a background queue while our opaque 2x overlay hides the desktop.
        // For Stage 1 Left (transparent overlay over live desktop), wait until the incoming layer lands opaque on top
        // before raising the real window so it never pops underneath mid-glide.
        if effectiveRotation > 0 && !deferReorderUntilLanded {
            startWindowReorder()
        }

        // Safety timer so the overlay can never get stuck if an app ignores AX IPC.
        let safety = DispatchWorkItem { [weak self] in
            guard let self, self.active?.id == sessionID else { return }
            self.isReorderingWindows = false
            self.active = nil
            self.tearDownOverlay()
            self.notifyIdleIfReady()
        }
        finishSafetyWorkItem = safety
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: safety)

        // Gate 2: Settle layers cleanly for either forward (right) or backward (left) carousel rotation.
        let easeOut = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.30, 1.0)
        let total = layerContainers.count

        if current.hasFullLayers {
            if targetSteps > 0 {
                let peakPose = LayerScrubMath.cardDeckPose(eased: LayerScrubMath.cardDeckSwapPoint, direction: .right)
                let peakTransform = makeTransform(tx: peakPose.translationX, scale: peakPose.scale)
                let startStep = max(0, Int(floor(progress)))
                var needsFlipIndices: [Int] = []
                if startStep < targetSteps {
                    for s in startStep..<targetSteps {
                        let idx = LayerScrubMath.wrappedIndex(s, layerCount: total)
                        if layerContainers[idx].zPosition > CGFloat(total), !needsFlipIndices.contains(idx) {
                            needsFlipIndices.append(idx)
                        }
                    }
                }
                let phase1Duration: CFTimeInterval = needsFlipIndices.isEmpty ? 0.13 : 0.11

                CATransaction.begin()
                CATransaction.setCompletionBlock { [weak self] in
                    self?.finishBackTuckAndMarkAnimDone(
                        sessionID: sessionID,
                        targetSteps: targetSteps,
                        needsFlipIndices: needsFlipIndices
                    )
                }
                for (idx, container) in layerContainers.enumerated() {
                    let fromT = container.presentation()?.transform ?? container.transform
                    let fromO = container.presentation()?.opacity ?? container.opacity
                    if needsFlipIndices.contains(idx) {
                        container.zPosition = CGFloat(2 * total + 1)
                        applyBasic(layer: container, keyPath: "transform", from: fromT, to: peakTransform, duration: phase1Duration, timing: easeOut)
                        applyBasic(layer: container, keyPath: "opacity", from: fromO, to: peakPose.opacity, duration: phase1Duration, timing: easeOut)
                    } else {
                        let finalOffset = LayerScrubMath.wrappedIndex(idx - targetSteps, layerCount: total)
                        container.zPosition = CGFloat(2 * total - finalOffset)
                        applyBasic(layer: container, keyPath: "transform", from: fromT, to: CATransform3DIdentity, duration: phase1Duration, timing: easeOut)
                        applyBasic(layer: container, keyPath: "opacity", from: fromO, to: Float(1.0), duration: phase1Duration, timing: easeOut)
                    }
                }
                CATransaction.commit()
            } else {
                // Backward settle (left swipe): glide the target layer smoothly onto top from the right.
                let finalTop = LayerScrubMath.wrappedIndex(targetSteps, layerCount: total)
                let hiddenPose = LayerScrubMath.pullInPose(eased: 0, glideDistance: Self.glideDistance)
                let hiddenTransform = makeTransform(tx: hiddenPose.translationX, scale: hiddenPose.scale)
                let negProgress = max(0, -progress)
                let completedSteps = Int(floor(negProgress))
                let localT = negProgress - CGFloat(completedSteps)
                let retractingIdx: Int? = (completedSteps == -targetSteps && localT > 0.0001)
                    ? LayerScrubMath.wrappedIndex(-(completedSteps + 1), layerCount: total)
                    : nil
                let settleDuration: CFTimeInterval = 0.15

                CATransaction.begin()
                CATransaction.setCompletionBlock { [weak self] in
                    self?.finishBackTuckAndMarkAnimDone(sessionID: sessionID, targetSteps: targetSteps, needsFlipIndices: [])
                }
                for (idx, container) in layerContainers.enumerated() {
                    let fromT = container.presentation()?.transform ?? container.transform
                    let fromO = container.presentation()?.opacity ?? container.opacity
                    if idx == retractingIdx {
                        container.zPosition = CGFloat(2 * total + 1)
                        applyBasic(layer: container, keyPath: "transform", from: fromT, to: hiddenTransform, duration: settleDuration, timing: easeOut)
                        applyBasic(layer: container, keyPath: "opacity", from: fromO, to: hiddenPose.opacity, duration: settleDuration, timing: easeOut)
                    } else if idx == finalTop {
                        let wasAlreadyPullingIn = (container.zPosition >= CGFloat(2 * total))
                        container.zPosition = CGFloat(2 * total)
                        let startT = wasAlreadyPullingIn ? fromT : hiddenTransform
                        let startO = wasAlreadyPullingIn ? fromO : hiddenPose.opacity
                        applyBasic(layer: container, keyPath: "transform", from: startT, to: CATransform3DIdentity, duration: settleDuration, timing: easeOut)
                        applyBasic(layer: container, keyPath: "opacity", from: startO, to: Float(1.0), duration: settleDuration, timing: easeOut)
                    } else {
                        let finalOffset = LayerScrubMath.wrappedIndex(idx - finalTop, layerCount: total)
                        container.zPosition = CGFloat(2 * total - finalOffset)
                        applyBasic(layer: container, keyPath: "transform", from: fromT, to: CATransform3DIdentity, duration: settleDuration, timing: easeOut)
                        applyBasic(layer: container, keyPath: "opacity", from: fromO, to: Float(1.0), duration: settleDuration, timing: easeOut)
                    }
                }
                CATransaction.commit()
            }
        } else if targetSteps > 0 {
            let exitPose = glidingPose(for: 1.0, direction: .right)
            let glideDuration: CFTimeInterval = abs(progress) < 0.35 ? 0.24 : 0.16

            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                self?.finishBackTuckAndMarkAnimDone(sessionID: sessionID, targetSteps: targetSteps, needsFlipIndices: [])
            }
            if let front = layerContainers.first {
                let fromT = front.presentation()?.transform ?? front.transform
                let fromO = front.presentation()?.opacity ?? front.opacity
                if fromO > 0.01 {
                    applyBasic(layer: front, keyPath: "transform", from: fromT, to: exitPose.transform, duration: glideDuration, timing: easeOut)
                    applyBasic(layer: front, keyPath: "opacity", from: fromO, to: Float(0.0), duration: glideDuration * 0.90, timing: easeOut)
                } else {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    front.transform = exitPose.transform
                    front.opacity = 0.0
                    CATransaction.commit()
                }
            }
            CATransaction.commit()
        } else {
            // Stage 1 quick backward flick: glide backContainer smoothly from the right onto the front.
            let glideDuration: CFTimeInterval = abs(progress) < 0.35 ? 0.24 : 0.16

            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                if deferReorderUntilLanded {
                    startWindowReorder()
                }
                self?.finishBackTuckAndMarkAnimDone(sessionID: sessionID, targetSteps: targetSteps, needsFlipIndices: [])
            }
            if let front = layerContainers.first {
                let fromT = front.presentation()?.transform ?? front.transform
                let fromO = front.presentation()?.opacity ?? front.opacity
                applyBasic(layer: front, keyPath: "transform", from: fromT, to: CATransform3DIdentity, duration: glideDuration, timing: easeOut)
                applyBasic(layer: front, keyPath: "opacity", from: fromO, to: Float(1.0), duration: glideDuration, timing: easeOut)
            }
            if let back = stage1BackContainer {
                back.zPosition = 200
                let fromT = back.presentation()?.transform ?? back.transform
                let fromO = back.presentation()?.opacity ?? back.opacity
                applyBasic(layer: back, keyPath: "transform", from: fromT, to: CATransform3DIdentity, duration: glideDuration, timing: easeOut)
                applyBasic(layer: back, keyPath: "opacity", from: fromO, to: Float(1.0), duration: glideDuration, timing: easeOut)
            }
            CATransaction.commit()
        }
    }

    private func finishBackTuckAndMarkAnimDone(sessionID: UUID, targetSteps: Int, needsFlipIndices: [Int]) {
        guard var current = active, current.id == sessionID else { return }

        if !current.hasFullLayers || needsFlipIndices.isEmpty {
            current.settleAnimDone = true
            active = current
            tryDismissOverlay(sessionID: sessionID)
            return
        }

        // Drop any remaining flicked layer behind the stack at its peak offset, then slide smoothly to rest.
        let ease = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        let peakPose = LayerScrubMath.cardDeckPose(eased: LayerScrubMath.cardDeckSwapPoint, direction: .right)
        let peakTransform = makeTransform(tx: peakPose.translationX, scale: peakPose.scale)
        let total = layerContainers.count
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for idx in needsFlipIndices where idx < total {
            let c = layerContainers[idx]
            let finalOffset = LayerScrubMath.wrappedIndex(idx - targetSteps, layerCount: total)
            c.removeAllAnimations()
            c.zPosition = CGFloat(2 * total - finalOffset)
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
                ctx.duration = 0.14
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                window.animator().alphaValue = 0.0
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self, self.active?.id == sessionID else { return }
                    self.active = nil
                    self.tearDownOverlay()
                    self.notifyIdleIfReady()
                }
            })
        } else {
            active = nil
            tearDownOverlay()
            notifyIdleIfReady()
        }
    }

    private func notifyIdleIfReady() {
        guard !isBusy else { return }
        onIdle?()
    }

    private func animateSnapBackToOrigin(fromProgress progress: CGFloat) {
        guard var current = active, !current.isFinishing else { return }
        current.isFinishing = true
        active = current
        let sessionID = current.id

        stage2Task?.cancel()
        stage2Task = nil

        guard !layerContainers.isEmpty || stage1BackContainer != nil else {
            active = nil
            tearDownOverlay()
            return
        }

        let duration: CFTimeInterval = 0.18
        let easeOut = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        let hiddenPose = LayerScrubMath.pullInPose(eased: 0, glideDistance: Self.glideDistance)
        let hiddenTransform = makeTransform(tx: hiddenPose.translationX, scale: hiddenPose.scale)

        let total = layerContainers.count
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.active?.id == sessionID else { return }
            self.active = nil
            self.tearDownOverlay()
        }
        if progress < 0 {
            if !current.hasFullLayers, let back = stage1BackContainer {
                let fromT = back.presentation()?.transform ?? back.transform
                let fromO = back.presentation()?.opacity ?? back.opacity
                applyBasic(layer: back, keyPath: "transform", from: fromT, to: hiddenTransform, duration: duration, timing: easeOut)
                applyBasic(layer: back, keyPath: "opacity", from: fromO, to: hiddenPose.opacity, duration: duration, timing: easeOut)
            } else {
                let backIdx = total - 1
                for (idx, container) in layerContainers.enumerated() {
                    let fromT = container.presentation()?.transform ?? container.transform
                    let fromO = container.presentation()?.opacity ?? container.opacity
                    if idx == backIdx && container.zPosition >= CGFloat(2 * total) {
                        applyBasic(layer: container, keyPath: "transform", from: fromT, to: hiddenTransform, duration: duration, timing: easeOut)
                        applyBasic(layer: container, keyPath: "opacity", from: fromO, to: hiddenPose.opacity, duration: duration, timing: easeOut)
                    } else {
                        container.zPosition = CGFloat(2 * total - 1 - idx)
                        applyBasic(layer: container, keyPath: "transform", from: fromT, to: CATransform3DIdentity, duration: duration, timing: easeOut)
                        applyBasic(layer: container, keyPath: "opacity", from: fromO, to: Float(1.0), duration: duration, timing: easeOut)
                    }
                }
            }
        } else {
            for (idx, container) in layerContainers.enumerated() {
                container.zPosition = CGFloat(2 * total - idx)
                let fromT = container.presentation()?.transform ?? container.transform
                let fromO = container.presentation()?.opacity ?? container.opacity
                applyBasic(layer: container, keyPath: "transform", from: fromT, to: CATransform3DIdentity, duration: duration, timing: easeOut)
                applyBasic(layer: container, keyPath: "opacity", from: fromO, to: Float(1.0), duration: duration, timing: easeOut)
            }
        }
        CATransaction.commit()
    }

    private func finishFallback(current: ActiveSession, translationX: CGFloat, velocityX: CGFloat) {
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
        let effectiveRotation = LayerScrubMath.wrappedIndex(targetSteps, layerCount: current.layers.count)
        if effectiveRotation > 0 {
            isReorderingWindows = true
            WindowRaiser.rotateFrontLayersToBack(count: effectiveRotation, in: current.layers) { [weak self] in
                self?.isReorderingWindows = false
            }
        }
    }

    private func tearDownOverlay() {
        for c in layerContainers {
            c.removeAllAnimations()
        }
        stage1BackContainer?.removeAllAnimations()
        stage1BackContainer = nil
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

    private nonisolated static func captureStage1LeftStandalone(
        displayID: CGDirectDisplayID,
        backWindowIDs: [CGWindowID],
        backingScale: CGFloat
    ) async -> (Stage1LeftScene, SCShareableContent)? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        ) else {
            return nil
        }
        guard let scene = await captureStage1Left(
            content: content,
            displayID: displayID,
            backWindowIDs: backWindowIDs,
            backingScale: backingScale
        ) else {
            return nil
        }
        return (scene, content)
    }

    private nonisolated static func captureStage1Left(
        content: SCShareableContent,
        displayID: CGDirectDisplayID,
        backWindowIDs: [CGWindowID],
        backingScale: CGFloat
    ) async -> Stage1LeftScene? {
        do {
            let byID = Dictionary(uniqueKeysWithValues: content.windows.map { ($0.windowID, $0) })
            let backSCWindows = backWindowIDs.compactMap { byID[$0] }
            guard !backSCWindows.isEmpty else { return nil }

            let displayBounds = CGDisplayBounds(displayID)
            let scale = max(1.0, backingScale)
            let backSnapshot = try await captureWindowGroup(
                scWindows: backSCWindows,
                windowIDs: backWindowIDs,
                displayBounds: displayBounds,
                scale: scale
            )
            return Stage1LeftScene(
                displayID: displayID,
                backWindowIDs: backWindowIDs,
                backLayer: backSnapshot
            )
        } catch {
            return nil
        }
    }

    private nonisolated static func captureStage1RightStandalone(
        displayID: CGDirectDisplayID,
        screenSize: CGSize,
        frontWindowIDs: [CGWindowID],
        backingScale: CGFloat
    ) async -> (Stage1Scene, SCShareableContent)? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        ) else {
            return nil
        }
        guard let scene = await captureStage1Right(
            content: content,
            displayID: displayID,
            screenSize: screenSize,
            frontWindowIDs: frontWindowIDs,
            backingScale: backingScale
        ) else {
            return nil
        }
        return (scene, content)
    }

    private nonisolated static func captureStage1Right(
        content: SCShareableContent,
        displayID: CGDirectDisplayID,
        screenSize: CGSize,
        frontWindowIDs: [CGWindowID],
        backingScale: CGFloat
    ) async -> Stage1Scene? {
        do {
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
            return Stage1Scene(
                displayID: displayID,
                frontWindowIDs: frontWindowIDs,
                displayMinusFront: bg,
                frontLayer: front
            )
        } catch {
            return nil
        }
    }

    private nonisolated static func captureStage2(
        content: SCShareableContent,
        displayID: CGDirectDisplayID,
        screenSize: CGSize,
        frontLayer: CapturedLayerSnapshot?,
        backLayer: CapturedLayerSnapshot?,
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

            let total = allLayerWindowIDs.count
            var preCaptured: [Int: CapturedLayerSnapshot] = [:]
            if let frontLayer { preCaptured[0] = frontLayer }
            if let backLayer, total >= 2 { preCaptured[total - 1] = backLayer }

            var missingIndices: [Int] = []
            for layerIdx in 0..<total where preCaptured[layerIdx] == nil {
                let ids = allLayerWindowIDs[layerIdx]
                let scWins = ids.compactMap { byID[$0] }
                if scWins.count != ids.count {
                    return nil
                }
                missingIndices.append(layerIdx)
            }

            let capturedMissing: [(Int, CapturedLayerSnapshot)]
            if !missingIndices.isEmpty {
                capturedMissing = try await withThrowingTaskGroup(of: (Int, CapturedLayerSnapshot).self) { group in
                    for layerIdx in missingIndices {
                        let ids = allLayerWindowIDs[layerIdx]
                        let scWins = ids.compactMap { byID[$0] }
                        group.addTask {
                            let snap = try await captureWindowGroup(
                                scWindows: scWins,
                                windowIDs: ids,
                                displayBounds: displayBounds,
                                scale: scale
                            )
                            return (layerIdx, snap)
                        }
                    }

                    var pairs: [(Int, CapturedLayerSnapshot)] = []
                    pairs.reserveCapacity(missingIndices.count)
                    for try await pair in group {
                        pairs.append(pair)
                    }
                    return pairs
                }
            } else {
                capturedMissing = []
            }

            for (idx, snap) in capturedMissing {
                preCaptured[idx] = snap
            }

            var ordered: [CapturedLayerSnapshot] = []
            ordered.reserveCapacity(total)
            for idx in 0..<total {
                guard let snap = preCaptured[idx] else { return nil }
                ordered.append(snap)
            }

            let wallpaper = try await wallpaperImg
            return Stage2Scene(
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
