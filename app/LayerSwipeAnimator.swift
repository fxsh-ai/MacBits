import AppKit
import CoreGraphics
import Foundation
import QuartzCore
import ScreenCaptureKit
import SwiftUI

private final class PassiveOverlayWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Manages the 120fps GPU-composited "peel and tuck behind" CoreAnimation overlay
/// using ScreenCaptureKit snapshots, plus a clean frosted HUD fallback when Screen Recording
/// is unavailable or Reduce Motion is enabled.
@MainActor
final class LayerSwipeAnimator {
    private struct CapturedScene: @unchecked Sendable {
        let backdrop: CGImage
        let outgoing: CGImage
        let incoming: CGImage?
    }

    private struct ActiveSession {
        let id: UUID
        let screen: NSScreen
        let direction: SwipeDirection
        let isReturning: Bool
        let isBoundary: Bool
        let outgoingLayer: WindowLayer
        let incomingLayer: WindowLayer?
        let targetIndex: Int?
        let totalLayers: Int

        var isReady: Bool = false
        var isFinishing: Bool = false
        var latestTranslationX: CGFloat = 0
        var latestVelocityX: CGFloat = 0
        var pendingEnd: (translationX: CGFloat, velocityX: CGFloat)?
        var pendingCancel: Bool = false
    }

    private var active: ActiveSession?
    private var captureTask: Task<Void, Never>?
    private var cleanupWorkItem: DispatchWorkItem?

    private var overlayWindow: PassiveOverlayWindow?
    private var backdropCALayer: CALayer?
    private var incomingCALayer: CALayer?
    private var outgoingCALayer: CALayer?

    private var hudWindow: PassiveOverlayWindow?
    private var hudDismissWorkItem: DispatchWorkItem?

    deinit {
        captureTask?.cancel()
        cleanupWorkItem?.cancel()
        hudDismissWorkItem?.cancel()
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

    /// Executes any already-released fast-flick commit that was waiting on capture, then tears down.
    /// Call before planning a subsequent swipe so the session reflects the committed layer index.
    func flushPendingCommit() {
        guard active?.pendingEnd != nil, let handler = pendingCommitHandler else { return }
        pendingCommitHandler = nil
        captureTask?.cancel()
        captureTask = nil
        cleanupWorkItem?.cancel()
        cleanupWorkItem = nil
        active = nil
        tearDownOverlay()
        handler()
    }

    func cancelAll() {
        captureTask?.cancel()
        captureTask = nil
        cleanupWorkItem?.cancel()
        cleanupWorkItem = nil
        pendingCommitHandler = nil
        active = nil
        tearDownOverlay()
    }

    /// Starts an interactive 3-finger layer swipe animation on `screen`.
    func beginTransition(
        screen: NSScreen,
        displayID: CGDirectDisplayID,
        direction: SwipeDirection,
        outcome: LayerPlanOutcome,
        useLiveAnimation: Bool
    ) {
        cancelAll()

        let outgoing: WindowLayer
        let incoming: WindowLayer?
        let targetIndex: Int?
        let totalLayers: Int
        let isReturning: Bool
        let isBoundary: Bool

        switch outcome {
        case .transition(let out, let inc, let idx, let total, let returning):
            outgoing = out
            incoming = inc
            targetIndex = idx
            totalLayers = total
            isReturning = returning
            isBoundary = false
        case .boundary(let current, let total):
            outgoing = current
            incoming = nil
            targetIndex = nil
            totalLayers = total
            isReturning = false
            isBoundary = true
        case .unavailable:
            return
        }

        let sessionID = UUID()
        active = ActiveSession(
            id: sessionID,
            screen: screen,
            direction: direction,
            isReturning: isReturning,
            isBoundary: isBoundary,
            outgoingLayer: outgoing,
            incomingLayer: incoming,
            targetIndex: targetIndex,
            totalLayers: totalLayers
        )

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard useLiveAnimation, !reduceMotion, Self.isScreenRecordingGranted() else {
            // Fallback mode: no live capture overlay; commits on finger release.
            return
        }

        let outIDs = Set(outgoing.windowIDs)
        let inIDs = Set(incoming?.windowIDs ?? [])
        let backingScale = screen.backingScaleFactor
        let screenFrame = screen.frame

        captureTask = Task { [weak self] in
            let scene = await Self.captureScene(
                displayID: displayID,
                screenFrame: screenFrame,
                backingScale: backingScale,
                outgoingIDs: outIDs,
                incomingIDs: inIDs
            )

            guard let self, var current = self.active, current.id == sessionID else { return }
            self.captureTask = nil

            if current.pendingCancel {
                self.pendingCommitHandler = nil
                self.active = nil
                return
            }

            guard let scene else {
                if current.pendingEnd != nil {
                    let handler = self.pendingCommitHandler
                    self.pendingCommitHandler = nil
                    handler?()
                    self.showLayerHUDIfApplicable(for: current)
                    self.active = nil
                }
                return
            }

            self.mountOverlay(screen: current.screen, scene: scene)
            current.isReady = true
            self.active = current

            if let endState = current.pendingEnd {
                self.completeGesture(
                    translationX: endState.translationX,
                    velocityX: endState.velocityX,
                    onCommit: self.pendingCommitHandler
                )
            } else {
                self.applyInteractiveTransform(translationX: current.latestTranslationX)
            }
        }
    }

    private var pendingCommitHandler: (() -> Void)?

    func update(translationX: CGFloat, velocityX: CGFloat) {
        guard var current = active, !current.isFinishing else { return }
        current.latestTranslationX = translationX
        current.latestVelocityX = velocityX
        active = current

        if current.isReady {
            applyInteractiveTransform(translationX: translationX)
        }
    }

    func end(
        translationX: CGFloat,
        velocityX: CGFloat,
        onCommit: @escaping () -> Void
    ) {
        guard var current = active, !current.isFinishing else { return }
        current.latestTranslationX = translationX
        current.latestVelocityX = velocityX
        active = current

        let shouldCommit = !current.isBoundary && HorizontalThreeFingerRecognizer.shouldCommit(
            translationPoints: translationX,
            velocityPointsPerSec: velocityX,
            initialDirection: current.direction
        )

        if !current.isReady {
            // Either capture is still in flight (~15ms) or we are in fallback/Reduce-Motion mode.
            if captureTask != nil && shouldCommit {
                current.pendingEnd = (translationX, velocityX)
                pendingCommitHandler = onCommit
                active = current
                return
            }

            // Fallback mode (no Screen Recording or Reduce Motion): perform clean immediate switch + HUD.
            captureTask?.cancel()
            captureTask = nil
            if shouldCommit {
                onCommit()
                showLayerHUDIfApplicable(for: current)
            }
            active = nil
            return
        }

        completeGesture(translationX: translationX, velocityX: velocityX, onCommit: onCommit)
    }

    func cancel() {
        guard var current = active else { return }
        if !current.isReady {
            current.pendingCancel = true
            active = current
            cancelAll()
            return
        }
        if current.isFinishing { return }
        animateCancel()
    }

    // MARK: - CoreAnimation Interactive Tracking & Deck-Shuffle Choreography

    private func mountOverlay(screen: NSScreen, scene: CapturedScene) {
        tearDownOverlay()

        let window = PassiveOverlayWindow(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.sharingType = .none
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.normalWindow)) + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]

        let rootView = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        rootView.wantsLayer = true
        guard let rootLayer = rootView.layer else { return }
        rootLayer.backgroundColor = NSColor.clear.cgColor

        let bounds = rootView.bounds
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let scale = screen.backingScaleFactor

        func makeFullLayer(image: CGImage, zPosition: CGFloat) -> CALayer {
            let layer = CALayer()
            layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            layer.bounds = bounds
            layer.position = center
            layer.contentsScale = scale
            layer.contentsGravity = .resize
            layer.contents = image
            layer.zPosition = zPosition
            return layer
        }

        let backdrop = makeFullLayer(image: scene.backdrop, zPosition: 0)
        rootLayer.addSublayer(backdrop)
        backdropCALayer = backdrop

        if let incomingImage = scene.incoming {
            let incoming = makeFullLayer(image: incomingImage, zPosition: 10)
            rootLayer.addSublayer(incoming)
            incomingCALayer = incoming
        }

        let outgoing = makeFullLayer(image: scene.outgoing, zPosition: 20)
        rootLayer.addSublayer(outgoing)
        outgoingCALayer = outgoing

        window.contentView = rootView
        window.setFrame(screen.frame, display: true)
        window.orderFrontRegardless()
        overlayWindow = window
    }

    private struct PeelTargets {
        let outTransform: CATransform3D
        let inTransform: CATransform3D
        let outOpacity: Float
        let inOpacity: Float
    }

    private func peelTargets(tx: CGFloat, isReturning: Bool) -> PeelTargets {
        let progress = min(1.0, abs(tx) / 260.0)
        if isReturning {
            // Pulling the previously pushed layer back out from behind on the opposite edge.
            return PeelTargets(
                outTransform: makeTransform(tx: tx * 0.52, scale: 1.0 - 0.03 * progress),
                inTransform: makeTransform(tx: -tx * 0.58, scale: 0.968 + 0.032 * progress),
                outOpacity: Float(1.0 - 0.08 * progress),
                inOpacity: Float(0.92 + 0.08 * progress)
            )
        } else {
            // Pushing the top layer aside to uncover the layer behind it.
            return PeelTargets(
                outTransform: makeTransform(tx: tx, scale: 1.0 - 0.035 * progress),
                inTransform: makeTransform(tx: -tx * 0.14, scale: 0.965 + 0.035 * progress),
                outOpacity: Float(1.0 - 0.08 * progress),
                inOpacity: Float(0.90 + 0.10 * progress)
            )
        }
    }

    private func applyInteractiveTransform(translationX: CGFloat) {
        guard let current = active, let outLayer = outgoingCALayer else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        if current.isBoundary {
            let rb = HorizontalThreeFingerRecognizer.rubberBand(translationX, dimension: 180, coefficient: 0.45)
            outLayer.transform = makeTransform(tx: rb, scale: 1.0)
            outLayer.opacity = 1.0
            return
        }

        let maxTravel = current.screen.frame.width * 0.42
        let clampedTx = softClamp(translationX, limit: maxTravel)
        let targets = peelTargets(tx: clampedTx, isReturning: current.isReturning)

        outLayer.transform = targets.outTransform
        outLayer.opacity = targets.outOpacity
        if let inLayer = incomingCALayer {
            inLayer.transform = targets.inTransform
            inLayer.opacity = targets.inOpacity
        }
    }

    private func completeGesture(
        translationX: CGFloat,
        velocityX: CGFloat,
        onCommit: (() -> Void)?
    ) {
        guard var current = active, !current.isFinishing else { return }
        pendingCommitHandler = nil

        let shouldCommit = !current.isBoundary && HorizontalThreeFingerRecognizer.shouldCommit(
            translationPoints: translationX,
            velocityPointsPerSec: velocityX,
            initialDirection: current.direction
        )

        guard shouldCommit else {
            animateCancel()
            return
        }

        current.isFinishing = true
        active = current

        let sessionID = current.id
        let sign = CGFloat(current.direction.rawValue)
        let currentAbs = abs(translationX)
        let minPeak: CGFloat = 185
        let maxPeak: CGFloat = min(300, current.screen.frame.width * 0.24)
        let targetPeakAbs = min(maxPeak, max(minPeak, currentAbs + abs(velocityX) * 0.05))
        let peakTx = sign * targetPeakAbs

        if currentAbs < minPeak * 0.88 {
            // Phase A: Crisp quick peel out so fast flicks clearly show the layer parting before tucking behind.
            let peelDuration: CFTimeInterval = 0.09
            animatePeelPhase(
                toTx: peakTx,
                isReturning: current.isReturning,
                duration: peelDuration
            ) { [weak self] in
                guard let self, self.active?.id == sessionID else { return }
                self.animateSwapAndTuckBehind(sessionID: sessionID, onCommit: onCommit)
            }
        } else {
            animateSwapAndTuckBehind(sessionID: sessionID, onCommit: onCommit)
        }
    }

    private func animatePeelPhase(
        toTx: CGFloat,
        isReturning: Bool,
        duration: CFTimeInterval,
        completion: @escaping () -> Void
    ) {
        guard let outLayer = outgoingCALayer else {
            completion()
            return
        }

        let targets = peelTargets(tx: toTx, isReturning: isReturning)
        let timing = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

        let outFromT = outLayer.presentation()?.transform ?? outLayer.transform
        let outFromO = outLayer.presentation()?.opacity ?? outLayer.opacity

        CATransaction.begin()
        CATransaction.setCompletionBlock(completion)

        applyBasic(layer: outLayer, keyPath: "transform", from: outFromT, to: targets.outTransform, duration: duration, timing: timing)
        applyBasic(layer: outLayer, keyPath: "opacity", from: outFromO, to: targets.outOpacity, duration: duration, timing: timing)

        if let inLayer = incomingCALayer {
            let inFromT = inLayer.presentation()?.transform ?? inLayer.transform
            let inFromO = inLayer.presentation()?.opacity ?? inLayer.opacity
            applyBasic(layer: inLayer, keyPath: "transform", from: inFromT, to: targets.inTransform, duration: duration, timing: timing)
            applyBasic(layer: inLayer, keyPath: "opacity", from: inFromO, to: targets.inOpacity, duration: duration, timing: timing)
        }

        CATransaction.commit()
    }

    private func animateSwapAndTuckBehind(sessionID: UUID, onCommit: (() -> Void)?) {
        guard let outLayer = outgoingCALayer, let inLayer = incomingCALayer else {
            onCommit?()
            finishAndDismiss(sessionID: sessionID)
            return
        }

        // Flip Z-order: incoming layer rises to the front, outgoing layer drops behind it.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        inLayer.zPosition = 30
        outLayer.zPosition = 10
        CATransaction.commit()

        // Raise the real macOS windows behind the opaque overlay so they are already live when overlay clears.
        onCommit?()

        // Phase B: Critically damped spring brings incoming cleanly to identity on top
        // while outgoing tucks smoothly back to identity behind it.
        let outFromT = outLayer.presentation()?.transform ?? outLayer.transform
        let outFromO = outLayer.presentation()?.opacity ?? outLayer.opacity
        let inFromT = inLayer.presentation()?.transform ?? inLayer.transform
        let inFromO = inLayer.presentation()?.opacity ?? inLayer.opacity

        let springDuration = applySpring(
            layer: outLayer,
            keyPath: "transform",
            from: outFromT,
            to: CATransform3DIdentity,
            stiffness: 270,
            damping: 33.0
        )
        _ = applySpring(
            layer: inLayer,
            keyPath: "transform",
            from: inFromT,
            to: CATransform3DIdentity,
            stiffness: 310,
            damping: 35.2
        )
        let timing = CAMediaTimingFunction(controlPoints: 0.25, 1.0, 0.5, 1.0)
        applyBasic(layer: outLayer, keyPath: "opacity", from: outFromO, to: Float(1.0), duration: 0.20, timing: timing)
        applyBasic(layer: inLayer, keyPath: "opacity", from: inFromO, to: Float(1.0), duration: 0.16, timing: timing)

        let dismissDelay = min(0.32, max(0.22, springDuration * 0.62))
        scheduleDismiss(sessionID: sessionID, after: dismissDelay)
    }

    private func animateCancel() {
        guard var current = active else { return }
        current.isFinishing = true
        active = current
        let sessionID = current.id

        guard let outLayer = outgoingCALayer else {
            finishAndDismiss(sessionID: sessionID)
            return
        }

        let outFromT = outLayer.presentation()?.transform ?? outLayer.transform
        let outFromO = outLayer.presentation()?.opacity ?? outLayer.opacity
        let springDuration = applySpring(
            layer: outLayer,
            keyPath: "transform",
            from: outFromT,
            to: CATransform3DIdentity,
            stiffness: 330,
            damping: 36.4
        )
        let timing = CAMediaTimingFunction(controlPoints: 0.25, 1.0, 0.5, 1.0)
        applyBasic(layer: outLayer, keyPath: "opacity", from: outFromO, to: Float(1.0), duration: 0.18, timing: timing)

        if let inLayer = incomingCALayer {
            let inFromT = inLayer.presentation()?.transform ?? inLayer.transform
            let inFromO = inLayer.presentation()?.opacity ?? inLayer.opacity
            _ = applySpring(
                layer: inLayer,
                keyPath: "transform",
                from: inFromT,
                to: CATransform3DIdentity,
                stiffness: 330,
                damping: 36.4
            )
            applyBasic(layer: inLayer, keyPath: "opacity", from: inFromO, to: Float(1.0), duration: 0.18, timing: timing)
        }

        let dismissDelay = min(0.26, max(0.18, springDuration * 0.55))
        scheduleDismiss(sessionID: sessionID, after: dismissDelay)
    }

    private func scheduleDismiss(sessionID: UUID, after delay: TimeInterval) {
        cleanupWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.finishAndDismiss(sessionID: sessionID)
        }
        cleanupWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func finishAndDismiss(sessionID: UUID) {
        guard active?.id == sessionID else { return }
        active = nil
        tearDownOverlay()
    }

    private func tearDownOverlay() {
        backdropCALayer?.removeAllAnimations()
        incomingCALayer?.removeAllAnimations()
        outgoingCALayer?.removeAllAnimations()
        backdropCALayer = nil
        incomingCALayer = nil
        outgoingCALayer = nil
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

    private func softClamp(_ value: CGFloat, limit: CGFloat) -> CGFloat {
        let absVal = abs(value)
        if absVal <= limit * 0.75 { return value }
        let excess = absVal - limit * 0.75
        let damped = limit * 0.75 + HorizontalThreeFingerRecognizer.rubberBand(excess, dimension: limit * 0.4, coefficient: 0.55)
        return value >= 0 ? damped : -damped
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

    @discardableResult
    private func applySpring<T>(
        layer: CALayer,
        keyPath: String,
        from: T,
        to: T,
        stiffness: CGFloat,
        damping: CGFloat
    ) -> CFTimeInterval {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.setValue(to, forKeyPath: keyPath)
        CATransaction.commit()

        let anim = CASpringAnimation(keyPath: keyPath)
        anim.mass = 1.0
        anim.stiffness = stiffness
        anim.damping = damping
        anim.fromValue = from
        anim.toValue = to
        anim.duration = anim.settlingDuration
        layer.add(anim, forKey: "macbits.\(keyPath)")
        return anim.settlingDuration
    }

    // MARK: - Fallback Frosted HUD (when Screen Recording is off or Reduce Motion is on)

    private func showLayerHUDIfApplicable(for session: ActiveSession) {
        guard let incoming = session.incomingLayer, let idx = session.targetIndex else { return }
        showLayerHUD(
            screen: session.screen,
            title: incoming.summary.isEmpty ? "Layer \(idx + 1)" : incoming.summary,
            subtitle: "Layer \(idx + 1) of \(session.totalLayers)"
        )
    }

    private func showLayerHUD(screen: NSScreen, title: String, subtitle: String) {
        hudDismissWorkItem?.cancel()
        hudWindow?.orderOut(nil)

        let cardSize = NSSize(width: 240, height: 54)
        let origin = NSPoint(
            x: screen.frame.midX - cardSize.width / 2,
            y: screen.visibleFrame.minY + 46
        )
        let window = PassiveOverlayWindow(
            contentRect: NSRect(origin: origin, size: cardSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.ignoresMouseEvents = true
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        window.contentView = NSHostingView(rootView: LayerHUDView(title: title, subtitle: subtitle))
        window.alphaValue = 0
        window.orderFrontRegardless()
        hudWindow = window

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            window.animator().alphaValue = 1
        }

        let dismiss = DispatchWorkItem { [weak self, weak window] in
            guard let window else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                window.animator().alphaValue = 0
            }, completionHandler: {
                Task { @MainActor [weak self] in
                    window.orderOut(nil)
                    if self?.hudWindow === window {
                        self?.hudWindow = nil
                    }
                }
            })
        }
        hudDismissWorkItem = dismiss
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.72, execute: dismiss)
    }

    // MARK: - ScreenCaptureKit Parallel Layer Capture

    private static func captureScene(
        displayID: CGDirectDisplayID,
        screenFrame: CGRect,
        backingScale: CGFloat,
        outgoingIDs: Set<CGWindowID>,
        incomingIDs: Set<CGWindowID>
    ) async -> CapturedScene? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            )
            guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else {
                return nil
            }

            let outgoingSC = content.windows.filter { outgoingIDs.contains($0.windowID) }
            let incomingSC = content.windows.filter { incomingIDs.contains($0.windowID) }
            guard !outgoingSC.isEmpty else { return nil }
            if !incomingIDs.isEmpty && incomingSC.isEmpty { return nil }

            let pixelWidth = max(1, Int((screenFrame.width * backingScale).rounded()))
            let pixelHeight = max(1, Int((screenFrame.height * backingScale).rounded()))

            let backdropConfig = SCStreamConfiguration()
            backdropConfig.width = pixelWidth
            backdropConfig.height = pixelHeight
            backdropConfig.showsCursor = false
            backdropConfig.shouldBeOpaque = true
            backdropConfig.ignoreShadowsDisplay = false
            backdropConfig.captureResolution = .best

            let layerConfig = SCStreamConfiguration()
            layerConfig.width = pixelWidth
            layerConfig.height = pixelHeight
            layerConfig.showsCursor = false
            layerConfig.shouldBeOpaque = false
            layerConfig.ignoreShadowsDisplay = false
            layerConfig.captureResolution = .best

            let excludedForBackdrop = outgoingSC + incomingSC
            let backdropFilter = SCContentFilter(display: scDisplay, excludingWindows: excludedForBackdrop)
            let outgoingFilter = SCContentFilter(display: scDisplay, including: outgoingSC)

            async let backdropTask = SCScreenshotManager.captureImage(
                contentFilter: backdropFilter,
                configuration: backdropConfig
            )
            async let outgoingTask = SCScreenshotManager.captureImage(
                contentFilter: outgoingFilter,
                configuration: layerConfig
            )

            if !incomingSC.isEmpty {
                let incomingFilter = SCContentFilter(display: scDisplay, including: incomingSC)
                async let incomingTask = SCScreenshotManager.captureImage(
                    contentFilter: incomingFilter,
                    configuration: layerConfig
                )
                let (b, o, i) = try await (backdropTask, outgoingTask, incomingTask)
                return CapturedScene(backdrop: b, outgoing: o, incoming: i)
            }
            let (b, o) = try await (backdropTask, outgoingTask)
            return CapturedScene(backdrop: b, outgoing: o, incoming: nil)
        } catch {
            return nil
        }
    }
}

private struct LayerHUDView: View {
    let title: String
    let subtitle: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "square.2.layers.3d.top.filled")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.primary)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(width: 240, height: 54)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
        )
    }
}
