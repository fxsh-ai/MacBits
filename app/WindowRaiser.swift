import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import os

private typealias AXGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

/// Raises a specific macOS window layer cleanly using Accessibility (matching exact CGWindowIDs).
enum WindowRaiser {
    private static let logger = Logger(subsystem: "com.macbits.app", category: "WindowRaiser")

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

    /// Raises every window in `layer` in front of previous layers while preserving the layer's
    /// primary window as the focused key window.
    /// Uses AX `kAXFrontmostAttribute` (not solely macOS 14+ cooperative `NSRunningApplication.activate()`)
    /// so cross-app layers reliably come forward from a background menu bar process.
    @MainActor
    static func bringLayerToFront(_ layer: WindowLayer) {
        guard !layer.windows.isEmpty else { return }
        guard isAccessibilityGranted() else {
            logger.error("Skipped raising layer: Accessibility permission not granted")
            return
        }

        // Cache AX app elements and windows per PID so each app is queried once.
        var axAppsByPID: [pid_t: AXUIElement] = [:]
        var axWindowsByPID: [pid_t: [AXUIElement]] = [:]
        let uniquePIDs = Set(layer.windows.map(\.ownerPID))
        for pid in uniquePIDs {
            let appEl = AXUIElementCreateApplication(pid)
            axAppsByPID[pid] = appEl
            axWindowsByPID[pid] = fetchAXWindows(for: appEl)
        }

        // Raise in reverse order so layer.windows[0] ends up as the topmost focused window.
        for descriptor in layer.windows.reversed() {
            let appEl = axAppsByPID[descriptor.ownerPID] ?? AXUIElementCreateApplication(descriptor.ownerPID)
            let candidates = axWindowsByPID[descriptor.ownerPID] ?? []
            if let axWin = matchAXWindow(for: descriptor, in: candidates) {
                raiseWindow(axWin, inApp: appEl, descriptor: descriptor)
            } else {
                logger.warning("Could not match AX window \(descriptor.windowID) for \(descriptor.ownerName, privacy: .public)")
                bringAppFrontmost(appEl, pid: descriptor.ownerPID)
            }
        }

        // Reinforce the primary window so multi-window same-app switches focus the exact window.
        if let primary = layer.windows.first,
           let appEl = axAppsByPID[primary.ownerPID],
           let axWin = matchAXWindow(for: primary, in: axWindowsByPID[primary.ownerPID] ?? []) {
            raiseWindow(axWin, inApp: appEl, descriptor: primary)
        }
    }

    private static func raiseWindow(_ axWin: AXUIElement, inApp appEl: AXUIElement, descriptor: WindowDescriptor) {
        let mainErr = AXUIElementSetAttributeValue(axWin, kAXMainAttribute as CFString, kCFBooleanTrue)
        let raiseErr = AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
        if mainErr != .success && raiseErr != .success {
            logger.warning("AX raise failed for \(descriptor.ownerName, privacy: .public) (main=\(mainErr.rawValue), raise=\(raiseErr.rawValue))")
        }
        bringAppFrontmost(appEl, pid: descriptor.ownerPID)
    }

    private static func bringAppFrontmost(_ appEl: AXUIElement, pid: pid_t) {
        let frontErr = AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        if frontErr != .success {
            // Fallback for apps that reject kAXFrontmostAttribute directly.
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
        return list
    }

    private static func matchAXWindow(
        for target: WindowDescriptor,
        in candidates: [AXUIElement]
    ) -> AXUIElement? {
        // 1. Exact match via _AXUIElementGetWindow.
        if let getWindow = axGetWindow {
            for axWin in candidates {
                var winID: CGWindowID = 0
                if getWindow(axWin, &winID) == .success && winID == target.windowID {
                    return axWin
                }
            }
        }

        // 2. Fallback: match by closest frame proximity (sum of origin/size deltas < 32pt).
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
