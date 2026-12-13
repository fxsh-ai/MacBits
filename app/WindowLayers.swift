import AppKit
import CoreGraphics
import Foundation

/// Represents a visible, normal-layer macOS window in global Quartz coordinates (origin top-left of primary screen).
struct WindowDescriptor: Equatable, Hashable, Sendable {
    let windowID: CGWindowID
    let ownerPID: pid_t
    let ownerName: String
    let frame: CGRect
}

/// A set of mutually non-overlapping windows sitting at the same visual depth on one display.
struct WindowLayer: Equatable, Sendable {
    let depth: Int
    let windows: [WindowDescriptor]

    var windowIDs: [CGWindowID] { windows.map(\.windowID) }

    var summary: String {
        let names = windows.map(\.ownerName)
        let unique = Array(NSOrderedSet(array: names).compactMap { $0 as? String })
        return unique.joined(separator: " + ")
    }
}

enum SwipeDirection: Int, Equatable, Sendable {
    case left = -1
    case right = 1

    var opposite: SwipeDirection {
        self == .left ? .right : .left
    }
}

enum LayerPlanOutcome: Equatable, Sendable {
    case transition(
        outgoing: WindowLayer,
        incoming: WindowLayer,
        targetIndex: Int,
        totalLayers: Int,
        isReturning: Bool
    )
    case boundary(current: WindowLayer, totalLayers: Int)
    case unavailable
}

/// Pure, deterministic window-layer partitioning and swipe-session stack logic.
enum WindowLayerEngine {
    static let ignoredOwnerNames: Set<String> = [
        "Window Server",
        "Dock",
        "Control Center",
        "SystemUIServer",
        "Notification Center",
        "Spotlight",
        "Wallpaper",
        "loginwindow",
        "CursorUIViewService",
        "TextInputMenuAgent",
        "Universal Control",
        "MacBits",
    ]

    /// Returns true if two window rects meaningfully overlap (ignoring small border overlaps from tiled side-by-side windows).
    static func windowsOverlap(
        _ a: CGRect,
        _ b: CGRect,
        minOverlapFraction: CGFloat = 0.08
    ) -> Bool {
        let inter = a.intersection(b)
        if inter.isNull || inter.isEmpty { return false }
        let interArea = inter.width * inter.height
        let minWinArea = min(a.width * a.height, b.width * b.height)
        guard minWinArea > 0 else { return false }
        return (interArea / minWinArea) >= minOverlapFraction
    }

    /// Partitions front-to-back windows into visual depth layers using longest-path DAG depth.
    /// Side-by-side non-overlapping windows share a layer; any window behind one or more overlapping
    /// windows is placed in `1 + max(depth of overlapping earlier windows)`.
    static func partitionIntoLayers(
        _ windows: [WindowDescriptor],
        minOverlapFraction: CGFloat = 0.08
    ) -> [WindowLayer] {
        guard !windows.isEmpty else { return [] }

        var depths = Array(repeating: 0, count: windows.count)
        for i in 0..<windows.count {
            var maxParentDepth = -1
            for j in 0..<i {
                if windowsOverlap(windows[i].frame, windows[j].frame, minOverlapFraction: minOverlapFraction) {
                    if depths[j] > maxParentDepth {
                        maxParentDepth = depths[j]
                    }
                }
            }
            depths[i] = maxParentDepth + 1
        }

        var grouped: [Int: [WindowDescriptor]] = [:]
        for (idx, win) in windows.enumerated() {
            grouped[depths[idx], default: []].append(win)
        }

        return grouped.keys.sorted().compactMap { depth in
            guard let group = grouped[depth], !group.isEmpty else { return nil }
            return WindowLayer(depth: depth, windows: group)
        }
    }

    /// Computes intersection fraction of a window with a display rect (both in Quartz top-left coordinates).
    static func displayCoverage(_ windowFrame: CGRect, in displayRect: CGRect) -> CGFloat {
        let winArea = windowFrame.width * windowFrame.height
        guard winArea > 0 else { return 0 }
        let inter = windowFrame.intersection(displayRect)
        if inter.isNull || inter.isEmpty { return 0 }
        return (inter.width * inter.height) / winArea
    }
}

/// Maintains short-lived directional swipe history so rapid swipes can step cleanly through
/// multiple layers and reverse direction to pull a pushed layer right back.
final class LayerSwipeSession {
    private(set) var layers: [WindowLayer] = []
    private(set) var currentIndex: Int = 0
    private(set) var forwardDirection: SwipeDirection?
    private var lastActivityTime: TimeInterval = 0
    private var displayID: CGDirectDisplayID = 0

    let sessionTimeout: TimeInterval

    init(sessionTimeout: TimeInterval = 4.5) {
        self.sessionTimeout = sessionTimeout
    }

    func reset() {
        layers = []
        currentIndex = 0
        forwardDirection = nil
        lastActivityTime = 0
        displayID = 0
    }

    /// Plans a swipe in `direction` against the current live layers on `displayID`.
    /// Does not mutate `currentIndex` until `commitTransition` is called.
    func planSwipe(
        direction: SwipeDirection,
        liveLayers: [WindowLayer],
        displayID: CGDirectDisplayID,
        now: TimeInterval
    ) -> LayerPlanOutcome {
        guard liveLayers.count >= 2 else {
            reset()
            return .unavailable
        }

        let isExpired = (now - lastActivityTime) > sessionTimeout
        let differentDisplay = self.displayID != displayID
        let liveSet = Set(liveLayers.flatMap(\.windowIDs))
        let storedSet = Set(layers.flatMap(\.windowIDs))
        let windowsChanged = storedSet != liveSet

        if layers.isEmpty || isExpired || differentDisplay || windowsChanged {
            // Start a fresh session anchored at the live front-to-back layers.
            layers = liveLayers
            currentIndex = 0
            forwardDirection = nil
            self.displayID = displayID
        }

        let fwd = forwardDirection ?? direction
        let delta = (direction == fwd) ? 1 : -1
        let targetIndex = currentIndex + delta

        guard targetIndex >= 0 && targetIndex < layers.count else {
            return .boundary(current: layers[currentIndex], totalLayers: layers.count)
        }

        return .transition(
            outgoing: layers[currentIndex],
            incoming: layers[targetIndex],
            targetIndex: targetIndex,
            totalLayers: layers.count,
            isReturning: delta < 0
        )
    }

    func commitTransition(toIndex targetIndex: Int, direction: SwipeDirection, now: TimeInterval) {
        guard targetIndex >= 0 && targetIndex < layers.count else { return }
        if currentIndex == 0 && targetIndex > 0 {
            forwardDirection = direction
        }
        currentIndex = targetIndex
        lastActivityTime = now
        // If user returned all the way to layer 0, clear forwardDirection so next swipe can go either way.
        if currentIndex == 0 {
            forwardDirection = nil
        }
    }
}

/// Live macOS window & display discovery using CoreGraphics.
enum LiveWindowInspector {
    /// Returns the NSScreen currently containing the mouse pointer (or main screen fallback).
    @MainActor
    static func activeScreen() -> NSScreen? {
        let mouseLoc = NSEvent.mouseLocation
        if let underMouse = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) }) {
            return underMouse
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    /// Returns the CGDirectDisplayID for an NSScreen.
    @MainActor
    static func displayID(for screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) } ?? CGMainDisplayID()
    }

    /// Lists visible normal windows on `displayID` in exact front-to-back Z-order.
    static func visibleWindows(on displayID: CGDirectDisplayID) -> [WindowDescriptor] {
        let displayBounds = CGDisplayBounds(displayID)
        let ownPID = ProcessInfo.processInfo.processIdentifier

        guard let rawList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }

        var result: [WindowDescriptor] = []
        result.reserveCapacity(rawList.count)

        for info in rawList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let alpha = info[kCGWindowAlpha as String] as? Double, alpha > 0.05 else { continue }
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID else { continue }
            guard let windowNumber = info[kCGWindowNumber as String] as? UInt32 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict) else { continue }

            // Skip tiny utility/helper windows (toolbars, invisible Electron helpers, etc.).
            guard bounds.width >= 90 && bounds.height >= 90 else { continue }

            let ownerName = (info[kCGWindowOwnerName as String] as? String) ?? ""
            if WindowLayerEngine.ignoredOwnerNames.contains(ownerName) { continue }

            // Keep windows primarily belonging to this display.
            guard WindowLayerEngine.displayCoverage(bounds, in: displayBounds) >= 0.35 else { continue }

            result.append(WindowDescriptor(
                windowID: CGWindowID(windowNumber),
                ownerPID: pid,
                ownerName: ownerName,
                frame: bounds
            ))
        }

        return result
    }

    static func currentLayers(on displayID: CGDirectDisplayID) -> [WindowLayer] {
        let windows = visibleWindows(on: displayID)
        return WindowLayerEngine.partitionIntoLayers(windows)
    }
}
