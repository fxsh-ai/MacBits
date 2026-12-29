import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import os

private typealias AXGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

/// Raises and reorders macOS window layers via Accessibility (matching exact CGWindowIDs).
/// Performs background-queue stack rotations using activate-top-first + silent `kAXRaiseAction`
/// so the Menu Bar switches once with zero flicker and zero main-thread stalls.
enum WindowRaiser {
    private static let logger = Logger(subsystem: "com.macbits.app", category: "WindowRaiser")
    private static let axQueue = DispatchQueue(label: "com.macbits.windowraiser", qos: .userInteractive)
    private static let axMessagingTimeout: Float = 0.25
    private static let generationLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    private struct AXAppCache {
        var appsByPID: [pid_t: AXUIElement] = [:]
        var windowsByPID: [pid_t: [AXUIElement]] = [:]

        mutating func appElement(for pid: pid_t) -> AXUIElement {
            if let existing = appsByPID[pid] {
                return existing
            }
            let el = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(el, WindowRaiser.axMessagingTimeout)
            appsByPID[pid] = el
            return el
        }

        mutating func windows(for pid: pid_t) -> (AXUIElement, [AXUIElement]) {
            let appEl = appElement(for: pid)
            if let cached = windowsByPID[pid] {
                return (appEl, cached)
            }
            let list = WindowRaiser.fetchAXWindows(for: appEl)
            windowsByPID[pid] = list
            return (appEl, list)
        }
    }

    private static func currentGeneration() -> UInt64 {
        generationLock.withLock { $0 }
    }

    private static func isGenerationValid(_ generation: UInt64) -> Bool {
        generationLock.withLock { $0 == generation }
    }

    /// Cancels any queued or in-flight background reorders so timed-out or superseded jobs never
    /// mutate windows after an overlay has already been dismissed.
    static func cancelPendingReorders() {
        generationLock.withLock { $0 &+= 1 }
    }

    private static let axGetWindow: AXGetWindowFn? = {
        guard let sym = dlsym(dlopen(nil, RTLD_LAZY), "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(sym, to: AXGetWindowFn.self)
    }()

    static func isAccessibilityGranted() -> Bool {
        AXIsProcessTrusted()
    }

    static func requestAccessibilityPermission() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Raises every window in `layer` to the front and activates its primary window asynchronously on `axQueue`.
    static func bringLayerToFrontAsync(_ layer: WindowLayer) {
        let generation = currentGeneration()
        axQueue.async {
            guard isGenerationValid(generation) else { return }
            bringLayerToFrontSync(layer, activateApp: true)
        }
    }

    /// Raises every window in `layer` to the front and activates its primary window.
    @MainActor
    static func bringLayerToFront(_ layer: WindowLayer) {
        bringLayerToFrontSync(layer, activateApp: true)
    }

    /// Rotates `count` front layers (`layers[0..<count]`) to the back of the desktop stack on a
    /// background queue so `layers[count]` lands focused on top and `layers[0..<count]` sit behind
    /// all other layers, without blocking the main thread or flickering the Menu Bar.
    static func rotateFrontLayersToBack(
        count: Int,
        in layers: [WindowLayer],
        completion: (@MainActor @Sendable () -> Void)? = nil
    ) {
        guard layers.count >= 2 else {
            if let completion {
                Task { @MainActor in completion() }
            }
            return
        }
        let steps = ((count % layers.count) + layers.count) % layers.count
        guard steps > 0 else {
            if let completion {
                Task { @MainActor in completion() }
            }
            return
        }

        let targetTop = layers[steps]
        let middleLayers = Array(layers[(steps + 1)...])
        let sentToBack = Array(layers[..<steps])
        let generation = currentGeneration()

        axQueue.async {
            if isGenerationValid(generation) {
                applyRotationSync(
                    targetTop: targetTop,
                    middleLayers: middleLayers,
                    sentToBack: sentToBack,
                    generation: generation
                )
            }
            if let completion {
                Task { @MainActor in completion() }
            }
        }
    }

    /// Reorders macOS windows into an arbitrary front-to-back layer stack (`orderedLayers[0]` on top,
    /// `orderedLayers.last` at the back) using minimal Accessibility raises on the background queue.
    static func applyLayerOrder(
        _ orderedLayers: [WindowLayer],
        completion: (@MainActor @Sendable () -> Void)? = nil
    ) {
        guard orderedLayers.count >= 2 else {
            if let completion {
                Task { @MainActor in completion() }
            }
            return
        }

        let generation = generationLock.withLock { state -> UInt64 in
            state &+= 1
            return state
        }

        axQueue.async {
            if isGenerationValid(generation) {
                applyLayerOrderSync(orderedLayers, generation: generation)
            }
            if let completion {
                Task { @MainActor in completion() }
            }
        }
    }

    /// Synchronous convenience used when restoring or falling back without a live overlay.
    @MainActor
    static func sendLayerToBack(_ outgoing: WindowLayer, revealing remainingLayers: [WindowLayer]) {
        guard let targetTop = remainingLayers.first else { return }
        let middle = Array(remainingLayers.dropFirst())
        applyRotationSync(
            targetTop: targetTop,
            middleLayers: middle,
            sentToBack: [outgoing],
            generation: currentGeneration()
        )
    }

    private static func applyLayerOrderSync(_ orderedLayers: [WindowLayer], generation: UInt64) {
        guard isAccessibilityGranted() else {
            logger.error("Skipped applying layer order: Accessibility permission not granted")
            return
        }
        guard orderedLayers.count >= 2, let topLayer = orderedLayers.first, let bottomLayer = orderedLayers.last else {
            return
        }

        var cache = AXAppCache()
        let allTrackedIDs = Set(orderedLayers.flatMap(\.windowIDs))
        let topPIDs = Set(topLayer.windows.map(\.ownerPID))
        let otherPIDs = Set(orderedLayers.dropFirst().flatMap { $0.windows.map(\.ownerPID) })
        let sharesPIDWithTop = !topPIDs.isDisjoint(with: otherPIDs)

        if !sharesPIDWithTop, let primary = topLayer.windows.first {
            // Switch active app once upfront if top layer is changing, then fix out-of-order layers underneath.
            let initialOrder = currentZOrder(for: allTrackedIDs)
            let othersSet = allTrackedIDs.subtracting([primary.windowID])
            if !isWindow(primary.windowID, aboveAllOf: othersSet, inOrder: initialOrder) {
                raiseSingleWindowSync(primary, activateApp: true, cache: &cache)
                _ = waitForWindow(primary.windowID, aboveAllOf: othersSet, inTracked: allTrackedIDs, timeout: 0.16, generation: generation)
            }

            var belowIDs = Set(bottomLayer.windowIDs)
            var usedActivationFallback = false

            // Raise out-of-order middle layers and secondary top windows from bottom up.
            for layerIdx in stride(from: orderedLayers.count - 2, through: 0, by: -1) {
                let windowsInLayer: [WindowDescriptor] = (layerIdx == 0)
                    ? Array(orderedLayers[0].windows.dropFirst().reversed())
                    : Array(orderedLayers[layerIdx].windows.reversed())

                for descriptor in windowsInLayer {
                    guard isGenerationValid(generation) else { return }
                    let liveOrder = currentZOrder(for: allTrackedIDs)
                    if !isWindow(descriptor.windowID, aboveAllOf: belowIDs, inOrder: liveOrder) {
                        raiseSingleWindowSync(descriptor, activateApp: false, cache: &cache)
                        if !waitForWindow(descriptor.windowID, aboveAllOf: belowIDs, inTracked: allTrackedIDs, timeout: 0.06, generation: generation) {
                            guard isGenerationValid(generation) else { return }
                            raiseSingleWindowSync(descriptor, activateApp: true, cache: &cache)
                            _ = waitForWindow(descriptor.windowID, aboveAllOf: belowIDs, inTracked: allTrackedIDs, timeout: 0.12, generation: generation)
                            usedActivationFallback = true
                        }
                    }
                    belowIDs.insert(descriptor.windowID)
                }
            }

            guard isGenerationValid(generation) else { return }
            let finalOrder = currentZOrder(for: allTrackedIDs)
            if usedActivationFallback || !isWindow(primary.windowID, aboveAllOf: belowIDs, inOrder: finalOrder) {
                raiseSingleWindowSync(primary, activateApp: true, cache: &cache)
                _ = waitForWindow(primary.windowID, aboveAllOf: belowIDs, inTracked: allTrackedIDs, timeout: 0.16, generation: generation)
            } else {
                // Ensure the topmost layer's primary window has keyboard focus.
                raiseSingleWindowSync(primary, activateApp: true, cache: &cache)
            }
        } else {
            var belowIDs = Set(bottomLayer.windowIDs)
            for layerIdx in stride(from: orderedLayers.count - 2, through: 0, by: -1) {
                for descriptor in orderedLayers[layerIdx].windows.reversed() {
                    guard isGenerationValid(generation) else { return }
                    let liveOrder = currentZOrder(for: allTrackedIDs)
                    if !isWindow(descriptor.windowID, aboveAllOf: belowIDs, inOrder: liveOrder) {
                        raiseSingleWindowSync(descriptor, activateApp: true, cache: &cache)
                        _ = waitForWindow(descriptor.windowID, aboveAllOf: belowIDs, inTracked: allTrackedIDs, timeout: 0.14, generation: generation)
                    }
                    belowIDs.insert(descriptor.windowID)
                }
            }
            if isGenerationValid(generation), let primary = topLayer.windows.first {
                raiseSingleWindowSync(primary, activateApp: true, cache: &cache)
            }
        }
    }

    private static func applyRotationSync(
        targetTop: WindowLayer,
        middleLayers: [WindowLayer],
        sentToBack: [WindowLayer],
        generation: UInt64
    ) {
        guard isAccessibilityGranted() else {
            logger.error("Skipped rotating layers: Accessibility permission not granted")
            return
        }

        var cache = AXAppCache()
        let topPIDs = Set(targetTop.windows.map(\.ownerPID))
        let backPIDs = Set(sentToBack.flatMap { $0.windows.map(\.ownerPID) })
        let backWindowIDs = Set(sentToBack.flatMap(\.windowIDs))
        let allTrackedIDs = Set(
            targetTop.windowIDs
                + middleLayers.flatMap(\.windowIDs)
                + sentToBack.flatMap(\.windowIDs)
        )
        let sharesPIDWithTop = !topPIDs.isDisjoint(with: backPIDs)

        if !sharesPIDWithTop {
            // Cross-app fast path: activate `targetTop`'s primary window once and wait until
            // WindowServer commits it above `sentToBack`, then silently raise middle layers and
            // secondary top windows beneath it, confirming each step to prevent IPC races.
            if let primary = targetTop.windows.first {
                guard isGenerationValid(generation) else { return }
                raiseSingleWindowSync(primary, activateApp: true, cache: &cache)
                _ = waitForWindow(primary.windowID, aboveAllOf: backWindowIDs, inTracked: allTrackedIDs, timeout: 0.16, generation: generation)
            }

            let orderedBeneathPrimary = middleLayers.reversed().flatMap { $0.windows.reversed() }
                + Array(targetTop.windows.dropFirst().reversed())
            let (lastRaisedID, usedActivationFallback) = raiseSequentially(
                orderedBeneathPrimary,
                aboveAllOf: backWindowIDs,
                inTracked: allTrackedIDs,
                preferSilent: true,
                generation: generation,
                cache: &cache
            )

            if usedActivationFallback, isGenerationValid(generation), let primary = targetTop.windows.first {
                var mustBeAbove = backWindowIDs
                if let prev = lastRaisedID { mustBeAbove.insert(prev) }
                raiseSingleWindowSync(primary, activateApp: true, cache: &cache)
                _ = waitForWindow(primary.windowID, aboveAllOf: mustBeAbove, inTracked: allTrackedIDs, timeout: 0.16, generation: generation)
            }
        } else {
            // Same-app edge case: activating `targetTop` first keeps `sentToBack`'s app active and
            // blocks silent raises of other apps, so raise middle layers then `targetTop` in order.
            let orderedAll = middleLayers.reversed().flatMap { $0.windows.reversed() }
                + Array(targetTop.windows.reversed())
            _ = raiseSequentially(
                orderedAll,
                aboveAllOf: backWindowIDs,
                inTracked: allTrackedIDs,
                preferSilent: false,
                generation: generation,
                cache: &cache
            )
        }
    }

    private static func raiseSequentially(
        _ descriptors: [WindowDescriptor],
        aboveAllOf baseBelow: Set<CGWindowID>,
        inTracked tracked: Set<CGWindowID>,
        preferSilent: Bool,
        generation: UInt64,
        cache: inout AXAppCache
    ) -> (lastRaisedID: CGWindowID?, usedActivationFallback: Bool) {
        var lastRaisedID: CGWindowID?
        var usedFallback = false
        for descriptor in descriptors {
            guard isGenerationValid(generation) else { break }
            var mustBeAbove = baseBelow
            if let prev = lastRaisedID { mustBeAbove.insert(prev) }

            let liveOrder = currentZOrder(for: tracked)
            if isWindow(descriptor.windowID, aboveAllOf: mustBeAbove, inOrder: liveOrder) {
                lastRaisedID = descriptor.windowID
                continue
            }

            if preferSilent {
                raiseSingleWindowSync(descriptor, activateApp: false, cache: &cache)
                if !waitForWindow(descriptor.windowID, aboveAllOf: mustBeAbove, inTracked: tracked, timeout: 0.06, generation: generation) {
                    guard isGenerationValid(generation) else { break }
                    raiseSingleWindowSync(descriptor, activateApp: true, cache: &cache)
                    _ = waitForWindow(descriptor.windowID, aboveAllOf: mustBeAbove, inTracked: tracked, timeout: 0.12, generation: generation)
                    usedFallback = true
                }
            } else {
                raiseSingleWindowSync(descriptor, activateApp: true, cache: &cache)
                _ = waitForWindow(descriptor.windowID, aboveAllOf: mustBeAbove, inTracked: tracked, timeout: 0.14, generation: generation)
            }
            lastRaisedID = descriptor.windowID
        }
        return (lastRaisedID, usedFallback)
    }

    private static func raiseSingleWindowSync(
        _ descriptor: WindowDescriptor,
        activateApp: Bool,
        cache: inout AXAppCache
    ) {
        let (appEl, candidates) = cache.windows(for: descriptor.ownerPID)
        if let axWin = matchAXWindow(for: descriptor, in: candidates) {
            raiseWindow(axWin, inApp: appEl, descriptor: descriptor, activateApp: activateApp)
        } else if activateApp {
            logger.warning("Could not match AX window \(descriptor.windowID) for \(descriptor.ownerName, privacy: .public)")
            bringAppFrontmost(appEl, pid: descriptor.ownerPID)
        }
    }

    /// Polls `CGWindowListCopyWindowInfo` until `windowID` appears strictly above every window in
    /// `requiredBelow` (within `tracked`), or until `timeout` elapses or generation is cancelled.
    private static func waitForWindow(
        _ windowID: CGWindowID,
        aboveAllOf requiredBelow: Set<CGWindowID>,
        inTracked tracked: Set<CGWindowID>,
        timeout: TimeInterval,
        generation: UInt64
    ) -> Bool {
        guard !requiredBelow.isEmpty else { return true }
        let deadline = CFAbsoluteTimeGetCurrent() + timeout
        while isGenerationValid(generation) {
            let order = currentZOrder(for: tracked)
            if isWindow(windowID, aboveAllOf: requiredBelow, inOrder: order) {
                return true
            }
            if CFAbsoluteTimeGetCurrent() >= deadline {
                return false
            }
            Thread.sleep(forTimeInterval: 0.004)
        }
        return false
    }

    static func isWindow(
        _ windowID: CGWindowID,
        aboveAllOf requiredBelow: Set<CGWindowID>,
        inOrder order: [CGWindowID]
    ) -> Bool {
        guard let targetPos = order.firstIndex(of: windowID) else { return false }
        for belowID in requiredBelow where belowID != windowID {
            if let belowPos = order.firstIndex(of: belowID), belowPos < targetPos {
                return false
            }
        }
        return true
    }

    private static func currentZOrder(for tracked: Set<CGWindowID>) -> [CGWindowID] {
        guard let rawList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }
        var order: [CGWindowID] = []
        order.reserveCapacity(tracked.count)
        for info in rawList {
            guard let num = info[kCGWindowNumber as String] as? UInt32 else { continue }
            let id = CGWindowID(num)
            if tracked.contains(id) {
                order.append(id)
                if order.count == tracked.count { break }
            }
        }
        return order
    }

    private static func bringLayerToFrontSync(_ layer: WindowLayer, activateApp: Bool) {
        guard !layer.windows.isEmpty else { return }
        guard isAccessibilityGranted() else {
            logger.error("Skipped raising layer: Accessibility permission not granted")
            return
        }

        var axAppsByPID: [pid_t: AXUIElement] = [:]
        var axWindowsByPID: [pid_t: [AXUIElement]] = [:]
        let uniquePIDs = Set(layer.windows.map(\.ownerPID))
        for pid in uniquePIDs {
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, axMessagingTimeout)
            axAppsByPID[pid] = appEl
            axWindowsByPID[pid] = fetchAXWindows(for: appEl)
        }

        // Raise in reverse order so layer.windows[0] ends up as the topmost focused window.
        for descriptor in layer.windows.reversed() {
            let appEl: AXUIElement
            if let cached = axAppsByPID[descriptor.ownerPID] {
                appEl = cached
            } else {
                let created = AXUIElementCreateApplication(descriptor.ownerPID)
                AXUIElementSetMessagingTimeout(created, axMessagingTimeout)
                appEl = created
            }
            let candidates = axWindowsByPID[descriptor.ownerPID] ?? []
            if let axWin = matchAXWindow(for: descriptor, in: candidates) {
                raiseWindow(axWin, inApp: appEl, descriptor: descriptor, activateApp: activateApp)
            } else if activateApp {
                logger.warning("Could not match AX window \(descriptor.windowID) for \(descriptor.ownerName, privacy: .public)")
                bringAppFrontmost(appEl, pid: descriptor.ownerPID)
            }
        }

        if activateApp,
           let primary = layer.windows.first,
           let appEl = axAppsByPID[primary.ownerPID],
           let axWin = matchAXWindow(for: primary, in: axWindowsByPID[primary.ownerPID] ?? []) {
            raiseWindow(axWin, inApp: appEl, descriptor: primary, activateApp: true)
        }
    }

    private static func raiseWindow(
        _ axWin: AXUIElement,
        inApp appEl: AXUIElement,
        descriptor: WindowDescriptor,
        activateApp: Bool
    ) {
        if activateApp {
            _ = AXUIElementSetAttributeValue(axWin, kAXMainAttribute as CFString, kCFBooleanTrue)
        }
        let raiseErr = AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
        if raiseErr != .success && !activateApp {
            logger.warning("Silent AX raise failed for \(descriptor.ownerName, privacy: .public) (err=\(raiseErr.rawValue))")
        }
        if activateApp {
            bringAppFrontmost(appEl, pid: descriptor.ownerPID)
        }
    }

    private static func bringAppFrontmost(_ appEl: AXUIElement, pid: pid_t) {
        let frontErr = AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        if frontErr != .success {
            let activated = NSRunningApplication(processIdentifier: pid)?.activate() ?? false
            if !activated {
                logger.warning("Failed to bring PID \(pid) frontmost (ax=\(frontErr.rawValue))")
            }
        }
    }

    private static func fetchAXWindows(for appEl: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &value)
        guard err == .success, let list = value as? [AXUIElement] else {
            return []
        }
        for axWin in list {
            AXUIElementSetMessagingTimeout(axWin, axMessagingTimeout)
        }
        return list
    }

    private static func matchAXWindow(
        for target: WindowDescriptor,
        in candidates: [AXUIElement]
    ) -> AXUIElement? {
        if let getWindow = axGetWindow {
            for axWin in candidates {
                var winID: CGWindowID = 0
                if getWindow(axWin, &winID) == .success && winID == target.windowID {
                    return axWin
                }
            }
        }

        var bestMatch: AXUIElement?
        var bestScore: CGFloat = .greatestFiniteMagnitude

        for axWin in candidates {
            guard let frame = axFrame(of: axWin) else { continue }
            let delta = abs(frame.origin.x - target.frame.origin.x)
                + abs(frame.origin.y - target.frame.origin.y)
                + abs(frame.width - target.frame.width)
                + abs(frame.height - target.frame.height)
            if delta < 32 && delta < bestScore {
                bestScore = delta
                bestMatch = axWin
            }
        }
        return bestMatch
    }

    private static func axFrame(of element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, CFGetTypeID(posVal) == AXValueGetTypeID(),
              let sizeVal = sizeRef, CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }

        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }
}
