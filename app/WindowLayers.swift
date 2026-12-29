import AppKit
import CoreGraphics
import Darwin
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
}

/// Pure, deterministic window-layer partitioning and swipe-session stack logic.
enum WindowLayerEngine {
    static let ignoredOwnerNames: Set<String> = [
        "Window Server",
        "WindowManager",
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

    /// Returns true if two window rects meaningfully overlap (ignoring slight overlaps between side-by-side windows).
    static func windowsOverlap(
        _ a: CGRect,
        _ b: CGRect,
        minOverlapFraction: CGFloat = 0.15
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
        minOverlapFraction: CGFloat = 0.15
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

    /// Converts a window frame in Quartz global coordinates (top-left origin) into local AppKit
    /// coordinates (bottom-left origin) relative to `displayQuartzBounds`.
    static func quartzToLocalAppKitFrame(_ quartzRect: CGRect, inDisplayQuartzBounds displayBounds: CGRect) -> CGRect {
        let localX = quartzRect.origin.x - displayBounds.origin.x
        let localY = displayBounds.height - ((quartzRect.origin.y - displayBounds.origin.y) + quartzRect.height)
        return CGRect(x: localX, y: localY, width: quartzRect.width, height: quartzRect.height)
    }
    /// Rotates `steps` front layers to the back of the stack (`steps = 2`: `[L0, L1, L2, L3] -> [L2, L3, L0, L1]`).
    static func rotated(_ layers: [WindowLayer], by steps: Int) -> [WindowLayer] {
        guard layers.count >= 2 else { return layers }
        let normalized = ((steps % layers.count) + layers.count) % layers.count
        guard normalized > 0 else { return layers }
        return Array(layers[normalized...]) + Array(layers[..<normalized])
    }

    /// Rotates the front layer to the back of the stack (`[L0, L1, L2] -> [L1, L2, L0]`).
    static func rotatedFrontToBack(_ layers: [WindowLayer]) -> [WindowLayer] {
        rotated(layers, by: 1)
    }

    /// Rotates the back layer to the front of the stack (`[L1, L2, L0] -> [L0, L1, L2]`).
    static func rotatedBackToFront(_ layers: [WindowLayer]) -> [WindowLayer] {
        rotated(layers, by: -1)
    }

    /// Moves a single element from `sourceIndex` to `destinationIndex` while preserving all other elements' order.
    static func moved<T>(_ items: [T], from sourceIndex: Int, to destinationIndex: Int) -> [T] {
        guard items.count >= 2,
              items.indices.contains(sourceIndex),
              items.indices.contains(destinationIndex),
              sourceIndex != destinationIndex else {
            return items
        }
        var updated = items
        let item = updated.remove(at: sourceIndex)
        updated.insert(item, at: destinationIndex)
        return updated
    }

    /// Rotates `layers` by `steps` (positive = right swipe, negative = left swipe).
    /// When jumping across 2+ layers in one continuous swipe or continuing a rapid swipe burst
    /// (`originWindowIDs != layers[0].windowIDs`), places the origin layer directly underneath the
    /// landed front layer at slot `1` so the two layers sit right next to each other.
    static func rotatedWithOriginAdjacent(
        _ layers: [WindowLayer],
        by steps: Int,
        originWindowIDs: [CGWindowID]?
    ) -> [WindowLayer] {
        guard layers.count >= 2, steps != 0 else { return layers }
        let rotatedLayers = rotated(layers, by: steps)
        guard layers.count >= 3, let originIDs = originWindowIDs else {
            return rotatedLayers
        }
        let isSingleNormalSwipe = (abs(steps) == 1 && layers[0].windowIDs == originIDs)
        guard !isSingleNormalSwipe else {
            return rotatedLayers
        }
        guard rotatedLayers[0].windowIDs != originIDs,
              let originIdx = rotatedLayers.firstIndex(where: { $0.windowIDs == originIDs }) else {
            return rotatedLayers
        }
        guard originIdx != 1 else {
            return rotatedLayers
        }
        return moved(rotatedLayers, from: originIdx, to: 1)
    }

    /// Returns true only when `spaceType` represents a regular desktop Space (`kCGSSpaceUser == 0`)
    /// or when the Space type could not be queried (`nil`). Native macOS Full Screen / Split View
    /// Spaces (`4`) and system Spaces (`2`) return false so layer-swiping never fights WindowServer.
    static func allowsLayerSwipe(spaceType: Int32?) -> Bool {
        guard let spaceType else { return true }
        return spaceType == 0
    }
}

/// Tracks the starting layer across rapid consecutive swipes so jumping across 2+ layers
/// (in one continuous scrub or in quick succession) places the starting layer directly behind
/// the destination at slot 1 without bouncing back during multi-flick bursts.
struct SwipeBurstTracker: Equatable, Sendable {
    private(set) var originWindowIDs: [CGWindowID]?
    private(set) var lastInteractionTime: CFTimeInterval?
    let burstWindow: CFTimeInterval

    init(burstWindow: CFTimeInterval = 0.9) {
        self.burstWindow = burstWindow
    }

    mutating func reset() {
        originWindowIDs = nil
        lastInteractionTime = nil
    }

    /// Resolves the burst origin and prepares the swipe's working layer order.
    /// If continuing a rapid right-swipe burst after the origin was already tucked at slot 1,
    /// moves the origin to the back of the working stack so the next right flick advances to the
    /// next unseen layer instead of bouncing back to origin.
    mutating func prepareSwipe(
        for currentLayers: [WindowLayer],
        direction: SwipeDirection,
        now: CFTimeInterval
    ) -> (layers: [WindowLayer], originWindowIDs: [CGWindowID]?) {
        guard let currentFront = currentLayers.first?.windowIDs else {
            reset()
            return (currentLayers, nil)
        }
        if let existing = originWindowIDs,
           let lastTime = lastInteractionTime,
           now >= lastTime,
           (now - lastTime) <= burstWindow,
           currentLayers.contains(where: { $0.windowIDs == existing }) {
            if direction == .right,
               currentLayers.count >= 4,
               currentLayers[1].windowIDs == existing {
                let skippingOrigin = WindowLayerEngine.moved(currentLayers, from: 1, to: currentLayers.count - 1)
                return (skippingOrigin, existing)
            }
            return (currentLayers, existing)
        }
        originWindowIDs = currentFront
        lastInteractionTime = now
        return (currentLayers, currentFront)
    }

    /// Updates burst timing after landing on `landedFrontWindowIDs`, resetting if we returned to origin.
    mutating func recordCommit(landedFrontWindowIDs: [CGWindowID], now: CFTimeInterval) {
        if originWindowIDs == landedFrontWindowIDs {
            reset()
        } else if originWindowIDs != nil {
            lastInteractionTime = now
        }
    }
}

/// Pure math for continuous bidirectional looping 3-finger scrubbing and magnetic detent snapping.
enum LayerScrubMath {
    static let defaultStepPoints: CGFloat = 220

    /// Wraps any signed layer step into `0..<(layerCount)`.
    static func wrappedIndex(_ index: Int, layerCount: Int) -> Int {
        guard layerCount > 0 else { return 0 }
        return ((index % layerCount) + layerCount) % layerCount
    }

    /// Maps signed horizontal drag points into continuous looping carousel progress.
    /// Positive progress (right swipe) sends front layers to the back; negative progress
    /// (left swipe) pulls back layers forward onto the top of the stack.
    static func signedProgress(
        translationPoints: CGFloat,
        layerCount: Int,
        stepPoints: CGFloat = defaultStepPoints
    ) -> CGFloat {
        guard layerCount >= 2, stepPoints > 0 else { return 0 }
        return translationPoints / stepPoints
    }

    /// Nearest signed integer layer step for haptic detent ticks while scrubbing.
    static func detentIndex(for progress: CGFloat, layerCount: Int) -> Int {
        guard layerCount >= 2 else { return 0 }
        return Int(progress.rounded())
    }

    /// Subtle magnetic detent curve: gently holds near 0 and 1, snaps briskly through the midpoint.
    static func detentEasedFraction(_ t: CGFloat) -> CGFloat {
        let x = min(1.0, max(0.0, t))
        // Blend 45% linear + 55% smoothstep so finger tracking stays direct while detents feel snappy.
        let smooth = x * x * (3.0 - 2.0 * x)
        return 0.45 * x + 0.55 * smooth
    }

    /// Smoothstep helper for clean crossfade ramps.
    static func smoothstep(edge0: CGFloat, edge1: CGFloat, x: CGFloat) -> CGFloat {
        guard edge1 > edge0 else { return x >= edge1 ? 1 : 0 }
        let t = min(1.0, max(0.0, (x - edge0) / (edge1 - edge0)))
        return t * t * (3.0 - 2.0 * t)
    }

    /// Smooth dissolve opacity (`0...1`) for promoting the burst origin into slot 1 behind the
    /// landed front layer during settle. On right settles (or left settles already past the
    /// pull-in swap point) it eases across `rawT`; on left settles starting before the swap point
    /// it waits until the incoming front layer crosses ahead of the stack (`pullInSwapPoint`) so
    /// the promoted layer never pops in front mid-settle.
    static func originPromoteOpacity(
        progress: CGFloat,
        startProgress: CGFloat,
        targetProgress: CGFloat,
        rawT: CGFloat,
        startOpacity: CGFloat = 0.0
    ) -> Float {
        let clampedStart = min(1.0, max(0.0, startOpacity))
        if rawT >= 1.0 { return 1.0 }
        if targetProgress < 0 {
            let crossProgress = targetProgress + (1.0 - pullInSwapPoint)
            if startProgress > crossProgress {
                guard progress <= crossProgress else { return 0.0 }
                let span = crossProgress - targetProgress
                let linear = span > 0.0005 ? min(1.0, max(0.0, (crossProgress - progress) / span)) : 1.0
                return Float(smoothstep(edge0: 0.0, edge1: 1.0, x: linear))
            }
        }
        let u = smoothstep(edge0: 0.0, edge1: 1.0, x: rawT)
        return Float(clampedStart + (1.0 - clampedStart) * u)
    }

    /// Monotonic cubic Hermite curve from 0 to 1 with configurable launch slope (`0...2.4`) and cushioned 0-velocity landing.
    /// Used by the VSync display-link settle driver so quick flicks follow the exact same smooth path as manual dragging.
    static func settleCurve(_ t: CGFloat, initialSlope: CGFloat = 1.25) -> CGFloat {
        let x = min(1.0, max(0.0, t))
        let m0 = min(2.4, max(0.0, initialSlope))
        let oneMinusX = 1.0 - x
        return x * x * (3.0 - 2.0 * x) + m0 * x * oneMinusX * oneMinusX
    }

    /// Pure pose for the live card-deck tuck curve as a single layer advances across `eased` in `0...1`.
    /// Phase A (`0..<swapPoint`): glides out in front of the stack while softly fading toward `minOpacity`.
    /// Phase B (`swapPoint...1`): drops behind the remaining stack and glides home back to full opacity.
    struct CardDeckPose: Equatable, Sendable {
        let translationX: CGFloat
        let scale: CGFloat
        let opacity: Float
        let isBehindStack: Bool
    }

    static let cardDeckSwapPoint: CGFloat = 0.55

    static func cardDeckPose(
        eased: CGFloat,
        direction: SwipeDirection,
        peakOffset: CGFloat = 260,
        minScale: CGFloat = 0.96,
        minOpacity: CGFloat = 0.35
    ) -> CardDeckPose {
        let x = min(1.0, max(0.0, eased))
        let sign = CGFloat(direction.rawValue)
        let swap = cardDeckSwapPoint
        let maxShrink = 1.0 - minScale
        let maxFade = 1.0 - minOpacity

        if x < swap {
            let u = x / swap
            let outFrac = sin(u * (.pi * 0.5))
            let fadeRamp = smoothstep(edge0: 0.20, edge1: swap, x: x)
            return CardDeckPose(
                translationX: sign * outFrac * peakOffset,
                scale: 1.0 - maxShrink * outFrac,
                opacity: Float(1.0 - maxFade * fadeRamp),
                isBehindStack: false
            )
        } else {
            let v = (x - swap) / (1.0 - swap)
            let backFrac = cos(v * (.pi * 0.5))
            let recoverRamp = smoothstep(edge0: swap, edge1: 1.0, x: x)
            return CardDeckPose(
                translationX: sign * backFrac * peakOffset,
                scale: 1.0 - maxShrink * backFrac,
                opacity: Float(minOpacity + maxFade * recoverRamp),
                isBehindStack: true
            )
        }
    }

    static let pullInSwapPoint: CGFloat = 0.45

    /// Continuous card-deck reverse pose for pulling a back layer onto the front during a left swipe.
    /// Phase A (`0..<pullInSwapPoint`): glides out to the left from behind the stack starting at
    /// `x = 0, opacity = 1` (zero frame-1 teleport) and reaches `minOpacity` at the swap boundary.
    /// Phase B (`pullInSwapPoint...1`): crosses in front at the peak and glides home to `x = 0`.
    static func pullInPose(
        eased: CGFloat,
        peakOffset: CGFloat = 260,
        minScale: CGFloat = 0.96,
        minOpacity: CGFloat = 0.35
    ) -> CardDeckPose {
        let x = min(1.0, max(0.0, eased))
        let swap = pullInSwapPoint
        let maxShrink = 1.0 - minScale
        let maxFade = 1.0 - minOpacity

        if x < swap {
            let u = x / swap
            let outFrac = sin(u * (.pi * 0.5))
            let fadeRamp = smoothstep(edge0: 0.0, edge1: swap, x: x)
            return CardDeckPose(
                translationX: -outFrac * peakOffset,
                scale: 1.0 - maxShrink * outFrac,
                opacity: Float(1.0 - maxFade * fadeRamp),
                isBehindStack: true
            )
        } else {
            let v = (x - swap) / (1.0 - swap)
            let backFrac = cos(v * (.pi * 0.5))
            let recoverRamp = smoothstep(edge0: swap, edge1: 0.85, x: x)
            return CardDeckPose(
                translationX: -backFrac * peakOffset,
                scale: 1.0 - maxShrink * backFrac,
                opacity: Float(minOpacity + maxFade * recoverRamp),
                isBehindStack: false
            )
        }
    }

    /// Chooses the signed target rotation step on finger release using position + flick momentum.
    /// Positive steps rotate front layers to the back; negative steps pull back layers to the front.
    static func targetStepsOnRelease(
        progress: CGFloat,
        velocityPointsPerSec: CGFloat,
        layerCount: Int,
        stepPoints: CGFloat = defaultStepPoints,
        maxStepMagnitude: Int? = nil
    ) -> Int {
        guard layerCount >= 2, stepPoints > 0 else { return 0 }

        func clampStep(_ step: Int) -> Int {
            guard let limit = maxStepMagnitude else { return step }
            return max(-limit, min(limit, step))
        }

        // Strong reversal flick against the active side snaps back cleanly without overshooting zero.
        if progress > 0 && velocityPointsPerSec < -260 {
            return clampStep(Int(floor(progress)))
        }
        if progress < 0 && velocityPointsPerSec > 260 {
            return clampStep(Int(ceil(progress)))
        }

        // Quick flick advances at least 1 layer in the flick direction even on a short swipe
        // or when fingers lift immediately after horizontal lock (progress == 0 with high flick velocity).
        if (velocityPointsPerSec >= 180 && progress >= 0.05) || (velocityPointsPerSec >= 280 && progress >= 0) {
            let projected = progress + (velocityPointsPerSec * 0.14) / stepPoints
            let snapped = Int(projected.rounded())
            return clampStep(max(Int(floor(progress)) + 1, snapped))
        }
        if (velocityPointsPerSec <= -180 && progress <= -0.05) || (velocityPointsPerSec <= -280 && progress <= 0) {
            let projected = progress + (velocityPointsPerSec * 0.14) / stepPoints
            let snapped = Int(projected.rounded())
            return clampStep(min(Int(ceil(progress)) - 1, snapped))
        }

        let projected = progress + (velocityPointsPerSec * 0.10) / stepPoints
        return clampStep(Int(projected.rounded()))
    }
}

/// Live macOS window & display discovery using CoreGraphics and SkyLight Space queries.
enum LiveWindowInspector {
    private enum SkyLightSpaces {
        private static let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
        private static func symbol<T>(_ name: String, as type: T.Type) -> T? {
            handle.flatMap { dlsym($0, name) }.map { unsafeBitCast($0, to: type) }
        }
        static let mainConnectionID = symbol("SLSMainConnectionID", as: (@convention(c) () -> Int32).self)
        static let managedDisplayGetCurrentSpace = symbol("SLSManagedDisplayGetCurrentSpace", as: (@convention(c) (Int32, CFString) -> UInt64).self)
        static let spaceGetType = symbol("SLSSpaceGetType", as: (@convention(c) (Int32, UInt64) -> Int32).self)
        static let getActiveSpace = symbol("CGSGetActiveSpace", as: (@convention(c) (Int32) -> UInt64).self)
    }

    /// Returns the SkyLight `CGSSpaceType` for the active Space on `displayID` (`0` = desktop,
    /// `4` = native Full Screen / Split View, `2` = system), or `nil` if unavailable.
    static func currentSpaceType(on displayID: CGDirectDisplayID) -> Int32? {
        guard let mainConn = SkyLightSpaces.mainConnectionID,
              let getType = SkyLightSpaces.spaceGetType else {
            return nil
        }
        let conn = mainConn()
        var spaceID: UInt64 = 0
        if let getCurSpace = SkyLightSpaces.managedDisplayGetCurrentSpace {
            if let uuidRef = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue(),
               let uuidStr = CFUUIDCreateString(nil, uuidRef) {
                spaceID = getCurSpace(conn, uuidStr)
            }
            if spaceID == 0 {
                spaceID = getCurSpace(conn, "Main" as CFString)
            }
        }
        if spaceID == 0, let getActive = SkyLightSpaces.getActiveSpace {
            spaceID = getActive(conn)
        }
        guard spaceID != 0 else { return nil }
        return getType(conn, spaceID)
    }

    static func isFullScreenOrSystemSpace(on displayID: CGDirectDisplayID) -> Bool {
        !WindowLayerEngine.allowsLayerSwipe(spaceType: currentSpaceType(on: displayID))
    }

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
    /// Returns an empty list on native macOS Full Screen or system Spaces.
    static func visibleWindows(on displayID: CGDirectDisplayID) -> [WindowDescriptor] {
        guard !isFullScreenOrSystemSpace(on: displayID) else {
            return []
        }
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
