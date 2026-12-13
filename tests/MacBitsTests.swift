import CoreGraphics
import Foundation

private var failures = 0
private var passed = 0

private func check(_ condition: @autoclosure () -> Bool, _ message: String, file: String = #file, line: Int = #line) {
    if condition() {
        passed += 1
    } else {
        failures += 1
        fputs("FAIL [\(file):\(line)] \(message)\n", stderr)
    }
}

private func win(_ id: UInt32, _ owner: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> WindowDescriptor {
    WindowDescriptor(
        windowID: CGWindowID(id),
        ownerPID: pid_t(100 + id),
        ownerName: owner,
        frame: CGRect(x: x, y: y, width: w, height: h)
    )
}

private func testLayerPartitioning() {
    // Side-by-side windows with slight ~11% overlap stay grouped on Layer 0.
    let left = win(1, "Terminal", 0, 25, 760, 875)
    let right = win(2, "Notes", 680, 25, 760, 875)
    let fullBehind = win(3, "Chrome", 0, 25, 1440, 875)
    let deepLeft = win(4, "Slack", 0, 25, 700, 875)
    let deepRight = win(5, "Spotify", 740, 25, 700, 875)

    let layers = WindowLayerEngine.partitionIntoLayers([left, right, fullBehind, deepLeft, deepRight])
    check(layers.count == 3, "Expected 3 layers, got \(layers.count)")
    check(layers[0].windowIDs == [1, 2], "Layer 0 should group side-by-side windows, got \(layers[0].windowIDs)")
    check(layers[1].windowIDs == [3], "Layer 1 should hold full browser behind Layer 0, got \(layers[1].windowIDs)")
    check(layers[2].windowIDs == [4, 5], "Layer 2 should group non-overlapping windows behind Layer 1, got \(layers[2].windowIDs)")

    // Longest-path DAG invariant: C overlaps B, B overlaps A, C does not overlap A -> C must still be Layer 2.
    let a = win(10, "A", 0, 0, 500, 500)
    let b = win(11, "B", 300, 0, 500, 500)
    let c = win(12, "C", 600, 0, 500, 500)
    let chainLayers = WindowLayerEngine.partitionIntoLayers([a, b, c])
    check(chainLayers.map(\.windowIDs) == [[10], [11], [12]], "DAG chain should produce 3 sequential layers")

    // Empty and single-window edge cases.
    check(WindowLayerEngine.partitionIntoLayers([]).isEmpty, "Empty input should produce no layers")
    check(WindowLayerEngine.partitionIntoLayers([a]).count == 1, "Single window should produce 1 layer")

    // Quartz top-left -> local AppKit bottom-left coordinate conversion (primary and secondary display).
    let primaryDisplay = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    let winOnPrimary = CGRect(x: 484, y: 169, width: 760, height: 540)
    let localPrimary = WindowLayerEngine.quartzToLocalAppKitFrame(winOnPrimary, inDisplayQuartzBounds: primaryDisplay)
    check(localPrimary == CGRect(x: 484, y: 408, width: 760, height: 540), "Primary display Y-flip mismatch: \(localPrimary)")

    let secondaryDisplay = CGRect(x: 1728, y: 0, width: 2560, height: 1440)
    let winOnSecondary = CGRect(x: 1800, y: 50, width: 800, height: 600)
    let localSecondary = WindowLayerEngine.quartzToLocalAppKitFrame(winOnSecondary, inDisplayQuartzBounds: secondaryDisplay)
    check(localSecondary == CGRect(x: 72, y: 790, width: 800, height: 600), "Secondary display offset/Y-flip mismatch: \(localSecondary)")

    // Stack rotation: sending front to back cycles through all layers without bouncing or running out.
    let rot1 = WindowLayerEngine.rotatedFrontToBack(chainLayers)
    let rot2 = WindowLayerEngine.rotatedFrontToBack(rot1)
    let rot3 = WindowLayerEngine.rotatedFrontToBack(rot2)
    check(rot1.map(\.windowIDs) == [[11], [12], [10]], "Rotate front-to-back once should put L0 at the back")
    check(rot2.map(\.windowIDs) == [[12], [10], [11]], "Rotate front-to-back twice should put L1 at the back")
    check(rot3.map(\.windowIDs) == [[10], [11], [12]], "Rotating N times should return cleanly to original order")
    check(WindowLayerEngine.rotatedBackToFront(rot1).map(\.windowIDs) == [[10], [11], [12]], "Rotate back-to-front should invert front-to-back")
    check(WindowLayerEngine.rotated(chainLayers, by: 2).map(\.windowIDs) == [[12], [10], [11]], "Multi-step rotation by 2 should move L0 and L1 behind L2")
    check(WindowLayerEngine.rotated(chainLayers, by: 0).map(\.windowIDs) == [[10], [11], [12]], "Zero-step rotation should keep stack unchanged")
}

private func testLayerScrubMath() {
    // 1. Signed progress scales linearly in both directions and loops without clamping at layerCount - 1.
    let p0 = LayerScrubMath.signedProgress(translationPoints: 0, layerCount: 4, stepPoints: 140)
    let p1 = LayerScrubMath.signedProgress(translationPoints: 140, layerCount: 4, stepPoints: 140)
    let p25 = LayerScrubMath.signedProgress(translationPoints: 350, layerCount: 4, stepPoints: 140)
    let pWrapRight = LayerScrubMath.signedProgress(translationPoints: 700, layerCount: 4, stepPoints: 140)
    let pLeft1 = LayerScrubMath.signedProgress(translationPoints: -140, layerCount: 4, stepPoints: 140)
    let pWrapLeft = LayerScrubMath.signedProgress(translationPoints: -700, layerCount: 4, stepPoints: 140)
    let pSingle = LayerScrubMath.signedProgress(translationPoints: 280, layerCount: 1, stepPoints: 140)

    check(abs(p0 - 0.0) < 0.001, "Zero drag should be progress 0")
    check(abs(p1 - 1.0) < 0.001, "One step right should be progress +1.0")
    check(abs(p25 - 2.5) < 0.001, "2.5 steps right should be progress +2.5")
    check(abs(pWrapRight - 5.0) < 0.001, "Right drag past layerCount should keep advancing for carousel wrap")
    check(abs(pLeft1 - (-1.0)) < 0.001, "One step left should be progress -1.0")
    check(abs(pWrapLeft - (-5.0)) < 0.001, "Left drag past -layerCount should keep advancing for carousel wrap")
    check(abs(pSingle - 0.0) < 0.001, "Single layer must always report progress 0")

    // 1b. Modulo wrapping helper handles positive, negative, and full-cycle steps.
    check(LayerScrubMath.wrappedIndex(0, layerCount: 4) == 0, "Wrap 0 mod 4 == 0")
    check(LayerScrubMath.wrappedIndex(-1, layerCount: 4) == 3, "Wrap -1 mod 4 == 3 (pulls back layer to front)")
    check(LayerScrubMath.wrappedIndex(5, layerCount: 4) == 1, "Wrap 5 mod 4 == 1")
    check(LayerScrubMath.wrappedIndex(-5, layerCount: 4) == 3, "Wrap -5 mod 4 == 3")
    check(LayerScrubMath.wrappedIndex(4, layerCount: 4) == 0, "Full forward loop wraps back to 0")
    check(LayerScrubMath.wrappedIndex(-4, layerCount: 4) == 0, "Full backward loop wraps back to 0")

    // 2. Detent index rounds cleanly across positive, negative, and wrapped boundaries.
    check(LayerScrubMath.detentIndex(for: 0.4, layerCount: 4) == 0, "0.4 should stay at detent 0")
    check(LayerScrubMath.detentIndex(for: 0.6, layerCount: 4) == 1, "0.6 should snap to detent +1")
    check(LayerScrubMath.detentIndex(for: -0.6, layerCount: 4) == -1, "-0.6 should snap to detent -1")
    check(LayerScrubMath.detentIndex(for: 4.6, layerCount: 4) == 5, "4.6 should snap to wrapped detent +5")
    check(LayerScrubMath.detentIndex(for: -4.6, layerCount: 4) == -5, "-4.6 should snap to wrapped detent -5")

    // 3. Release target: symmetric forward/backward flicks, deep looping scrub, safe reversal snap-back, Stage 1 clamp.
    check(
        LayerScrubMath.targetStepsOnRelease(progress: 0.35, velocityPointsPerSec: 450, layerCount: 4) == 1,
        "Quick short flick right should advance +1"
    )
    check(
        LayerScrubMath.targetStepsOnRelease(progress: 0.0, velocityPointsPerSec: 420, layerCount: 4) == 1,
        "Immediate release right after lock with high flick velocity should commit +1"
    )
    check(
        LayerScrubMath.targetStepsOnRelease(progress: 0.0, velocityPointsPerSec: -420, layerCount: 4) == -1,
        "Immediate release left after lock with high flick velocity should commit -1"
    )
    check(
        LayerScrubMath.targetStepsOnRelease(progress: 0.09, velocityPointsPerSec: 320, layerCount: 4) == 1,
        "Very short crisp flick right should still complete +1"
    )
    check(
        LayerScrubMath.targetStepsOnRelease(progress: -0.35, velocityPointsPerSec: -450, layerCount: 4) == -1,
        "Quick short flick left should pull back -1"
    )
    check(
        LayerScrubMath.targetStepsOnRelease(progress: -0.09, velocityPointsPerSec: -320, layerCount: 4) == -1,
        "Very short crisp flick left should still complete -1"
    )
    check(
        LayerScrubMath.targetStepsOnRelease(progress: 2.1, velocityPointsPerSec: 20, layerCount: 4) == 2,
        "Stopping at progress +2.1 should land on +2"
    )
    check(
        LayerScrubMath.targetStepsOnRelease(progress: -2.1, velocityPointsPerSec: -20, layerCount: 4) == -2,
        "Stopping at progress -2.1 should land on -2"
    )
    check(
        LayerScrubMath.targetStepsOnRelease(progress: 4.1, velocityPointsPerSec: 0, layerCount: 4) == 4,
        "Looping right past layerCount should land on +4"
    )
    check(
        LayerScrubMath.targetStepsOnRelease(progress: -4.1, velocityPointsPerSec: 0, layerCount: 4) == -4,
        "Looping left past -layerCount should land on -4"
    )
    check(
        LayerScrubMath.targetStepsOnRelease(progress: 1.7, velocityPointsPerSec: -400, layerCount: 4) == 1,
        "Strong left reversal flick at +1.7 should snap back to +1"
    )
    check(
        LayerScrubMath.targetStepsOnRelease(progress: 0.3, velocityPointsPerSec: -400, layerCount: 4) == 0,
        "Strong left reversal flick at +0.3 should cancel cleanly to 0 without overshooting to -1"
    )
    check(
        LayerScrubMath.targetStepsOnRelease(progress: -1.7, velocityPointsPerSec: 400, layerCount: 4) == -1,
        "Strong right reversal flick at -1.7 should snap back to -1"
    )
    check(
        LayerScrubMath.targetStepsOnRelease(progress: -0.3, velocityPointsPerSec: 400, layerCount: 4) == 0,
        "Strong right reversal flick at -0.3 should cancel cleanly to 0 without overshooting to +1"
    )
    check(
        LayerScrubMath.targetStepsOnRelease(progress: 0.25, velocityPointsPerSec: 30, layerCount: 4) == 0,
        "Tiny slow drag right should return to 0"
    )
    check(
        LayerScrubMath.targetStepsOnRelease(progress: -0.25, velocityPointsPerSec: -30, layerCount: 4) == 0,
        "Tiny slow drag left should return to 0"
    )
    check(
        LayerScrubMath.targetStepsOnRelease(progress: 0.9, velocityPointsPerSec: 900, layerCount: 4, maxStepMagnitude: 1) == 1,
        "Stage 1 clamp should cap forward flick at +1"
    )
    check(
        LayerScrubMath.targetStepsOnRelease(progress: -0.9, velocityPointsPerSec: -900, layerCount: 4, maxStepMagnitude: 1) == -1,
        "Stage 1 clamp should cap backward flick at -1"
    )

    // 3b. Carousel toggle round-trip: right (+1) then left (-1) restores the exact original top layer.
    let stack = WindowLayerEngine.partitionIntoLayers([
        win(1, "A", 0, 0, 500, 500),
        win(2, "B", 100, 0, 500, 500),
        win(3, "C", 200, 0, 500, 500),
        win(4, "D", 300, 0, 500, 500),
    ])
    let afterRight = WindowLayerEngine.rotated(stack, by: 1)
    let afterLeftBack = WindowLayerEngine.rotated(afterRight, by: -1)
    check(afterRight.map(\.windowIDs) == [[2], [3], [4], [1]], "Swiping right 1 should put A at the back and reveal B")
    check(afterLeftBack.map(\.windowIDs) == [[1], [2], [3], [4]], "Swiping left 1 should immediately pull A back to the front")

    // 4. Magnetic detent curve endpoints & midpoint.
    check(abs(LayerScrubMath.detentEasedFraction(0.0) - 0.0) < 0.001, "Detent curve at 0 must be 0")
    check(abs(LayerScrubMath.detentEasedFraction(0.5) - 0.5) < 0.001, "Detent curve at 0.5 must be 0.5")
    check(abs(LayerScrubMath.detentEasedFraction(1.0) - 1.0) < 0.001, "Detent curve at 1 must be 1")
    check(LayerScrubMath.detentEasedFraction(0.15) < 0.15, "Detent curve should gently hold near 0")

    // 5. Live card-deck tuck pose: continuous across Z-swap boundary, rests at 0/1, symmetric for left/right.
    let cardStart = LayerScrubMath.cardDeckPose(eased: 0.0, direction: .right)
    let cardBeforeSwap = LayerScrubMath.cardDeckPose(eased: LayerScrubMath.cardDeckSwapPoint - 0.0001, direction: .right)
    let cardAtSwap = LayerScrubMath.cardDeckPose(eased: LayerScrubMath.cardDeckSwapPoint, direction: .right)
    let cardEnd = LayerScrubMath.cardDeckPose(eased: 1.0, direction: .right)
    let cardLeftPeak = LayerScrubMath.cardDeckPose(eased: LayerScrubMath.cardDeckSwapPoint, direction: .left)

    check(abs(cardStart.translationX) < 0.001 && !cardStart.isBehindStack && abs(cardStart.opacity - 1.0) < 0.001, "Card starts in front at x=0 and full opacity")
    check(!cardBeforeSwap.isBehindStack && cardAtSwap.isBehindStack, "Card must drop behind stack at swap point")
    check(abs(cardBeforeSwap.translationX - cardAtSwap.translationX) < 0.5, "Card X must be continuous across Z-swap")
    check(abs(cardBeforeSwap.scale - cardAtSwap.scale) < 0.001, "Card scale must be continuous across Z-swap")
    check(abs(cardBeforeSwap.opacity - cardAtSwap.opacity) < 0.01 && cardAtSwap.opacity < 0.5, "Card opacity must dip continuously across Z-swap")
    check(abs(cardEnd.translationX) < 0.001 && abs(cardEnd.scale - 1.0) < 0.001 && abs(cardEnd.opacity - 1.0) < 0.001 && cardEnd.isBehindStack, "Card must finish neatly at rest behind stack with full opacity")
    check(abs(cardLeftPeak.translationX + cardAtSwap.translationX) < 0.001, "Card deck peak must be symmetric for left vs right")

    // 6. Pull-in pose (left swipe): enters from right in front, solid by midpoint, lands cleanly at origin.
    let pullStart = LayerScrubMath.pullInPose(eased: 0.0)
    let pullMid = LayerScrubMath.pullInPose(eased: 0.5)
    let pullEnd = LayerScrubMath.pullInPose(eased: 1.0)
    check(pullStart.translationX > 0 && abs(pullStart.opacity) < 0.001 && !pullStart.isBehindStack, "Pull-in starts off to the right at 0 opacity in front")
    check(pullMid.translationX > 0 && pullMid.translationX < pullStart.translationX && abs(pullMid.opacity - 1.0) < 0.001, "Pull-in reaches full opacity by midpoint while gliding left")
    check(abs(pullEnd.translationX) < 0.001 && abs(pullEnd.scale - 1.0) < 0.001 && abs(pullEnd.opacity - 1.0) < 0.001 && !pullEnd.isBehindStack, "Pull-in finishes at x=0, scale=1, opacity=1 in front")
}

private func threeFingers(_ x: Double, _ y: Double) -> [TouchSample] {
    [
        TouchSample(x: x - 0.05, y: y, isTouching: true),
        TouchSample(x: x, y: y + 0.01, isTouching: true),
        TouchSample(x: x + 0.05, y: y, isTouching: true),
    ]
}

private func testThreeFingerRecognizer() {
    // 1. Horizontal right swipe emits began -> changed -> ended.
    var rec = HorizontalThreeFingerRecognizer()
    var events: [ThreeFingerSwipeEvent] = []
    let rightSteps: [(Double, Double, Double)] = [
        (0.40, 0.50, 0.000),
        (0.41, 0.50, 0.010),
        (0.44, 0.50, 0.025),
        (0.52, 0.50, 0.050),
        (0.62, 0.50, 0.080),
    ]
    for (x, y, t) in rightSteps {
        if let e = rec.process(touches: threeFingers(x, y), timestamp: t) {
            events.append(e)
        }
    }
    if let e = rec.process(touches: [], timestamp: 0.095) {
        events.append(e)
    }

    check(events.count >= 4, "Expected touchedDown, began, changed, and ended events; got \(events.count)")
    check(events.first == .touchedDown, "First event on 3-finger touch must be .touchedDown for pre-capture")
    if events.count > 1, case .began(let dir, let initialDelta) = events[1] {
        check(dir == .right, "Expected initial direction .right")
        check(abs(initialDelta) < 0.0001, "began must anchor delta at 0 to avoid frame-1 jump; got \(initialDelta)")
    } else {
        check(false, "Second event must be .began")
    }
    if case .ended(let dx, let vx) = events.last {
        check(dx > 0.16 && vx > 0.5, "Expected positive anchored delta and velocity on release; got dx=\(dx), vx=\(vx)")
    } else {
        check(false, "Last event must be .ended")
    }

    // 2. Vertical 3-finger Mission Control swipe must never emit began (cancels prewarm cleanly).
    var vertRec = HorizontalThreeFingerRecognizer()
    var vertEvents: [ThreeFingerSwipeEvent] = []
    for i in 0...6 {
        let y = 0.30 + Double(i) * 0.05
        if let e = vertRec.process(touches: threeFingers(0.50, y), timestamp: Double(i) * 0.015) {
            vertEvents.append(e)
        }
    }
    if let e = vertRec.process(touches: [], timestamp: 0.12) { vertEvents.append(e) }
    check(vertEvents == [.touchedDown, .cancelled], "Vertical 3-finger swipe must only touch down then cancel; got \(vertEvents)")

    // 3. Adding a 4th finger mid-swipe cancels immediately.
    var fourRec = HorizontalThreeFingerRecognizer()
    _ = fourRec.process(touches: threeFingers(0.40, 0.50), timestamp: 0.0)
    let began = fourRec.process(touches: threeFingers(0.46, 0.50), timestamp: 0.02)
    check(began != nil, "Expected horizontal swipe to begin before 4th finger")
    var fourTouches = threeFingers(0.48, 0.50)
    fourTouches.append(TouchSample(x: 0.60, y: 0.50, isTouching: true))
    let cancelled = fourRec.process(touches: fourTouches, timestamp: 0.03)
    check(cancelled == .cancelled, "Adding a 4th finger must cancel tracking")

    // 3b. Dropping from 3 fingers down to 2 mid-swipe (typical lift) emits .ended cleanly.
    var liftRec = HorizontalThreeFingerRecognizer()
    _ = liftRec.process(touches: threeFingers(0.40, 0.50), timestamp: 0.0)
    _ = liftRec.process(touches: threeFingers(0.46, 0.50), timestamp: 0.02)
    _ = liftRec.process(touches: threeFingers(0.55, 0.50), timestamp: 0.04)
    let twoFingers = Array(threeFingers(0.56, 0.50).prefix(2))
    let lifted = liftRec.process(touches: twoFingers, timestamp: 0.05)
    if case .ended(let dx, _) = lifted {
        check(dx > 0.08, "Dropping from 3 fingers to 2 mid-swipe should emit .ended; got dx=\(dx)")
    } else {
        check(false, "Expected .ended when lifting one finger mid-swipe, got \(String(describing: lifted))")
    }

    // 3c. Rapid consecutive 3-finger swipes (3 -> 2 -> 3 without lifting all fingers to 0) must recognize the second swipe.
    let rapidTouchDown = liftRec.process(touches: threeFingers(0.55, 0.50), timestamp: 0.06)
    check(rapidTouchDown == .touchedDown, "Re-landing 3rd finger right after lift must arm next swipe; got \(String(describing: rapidTouchDown))")
    let rapidSecondBegan = liftRec.process(touches: threeFingers(0.48, 0.50), timestamp: 0.085)
    check(rapidSecondBegan == .began(direction: .left, normalizedDeltaX: 0), "Second rapid swipe after 3->2->3 transition must begin cleanly; got \(String(describing: rapidSecondBegan))")

    // 4. Commit and rubber-band math.
    check(
        HorizontalThreeFingerRecognizer.shouldCommit(translationPoints: 140, velocityPointsPerSec: 100, initialDirection: .right),
        "Drag past distance threshold should commit"
    )
    check(
        HorizontalThreeFingerRecognizer.shouldCommit(translationPoints: 70, velocityPointsPerSec: 700, initialDirection: .right),
        "Fast flick in swipe direction should commit"
    )
    check(
        !HorizontalThreeFingerRecognizer.shouldCommit(translationPoints: 60, velocityPointsPerSec: 80, initialDirection: .right),
        "Short slow drag should cancel"
    )
    check(
        !HorizontalThreeFingerRecognizer.shouldCommit(translationPoints: 150, velocityPointsPerSec: -400, initialDirection: .right),
        "Strong backward reversal flick should cancel"
    )

    let rbSmall = HorizontalThreeFingerRecognizer.rubberBand(40, dimension: 200)
    let rbHuge = HorizontalThreeFingerRecognizer.rubberBand(2000, dimension: 200)
    check(rbSmall > 0 && rbSmall < 40, "Rubber-band should damp motion")
    check(rbHuge < 200 && rbHuge > rbSmall, "Rubber-band should be monotonic and bounded below dimension")
    check(abs(HorizontalThreeFingerRecognizer.rubberBand(-60) + HorizontalThreeFingerRecognizer.rubberBand(60)) < 0.0001, "Rubber-band must be symmetric")

    // 5. 4-finger Space swipe landing (3 fingers briefly before 4th lands) must NOT lock into .began.
    var spaceLandingRec = HorizontalThreeFingerRecognizer()
    var spaceEvents: [ThreeFingerSwipeEvent] = []
    if let e = spaceLandingRec.process(touches: threeFingers(0.40, 0.50), timestamp: 0.000) { spaceEvents.append(e) }
    if let e = spaceLandingRec.process(touches: threeFingers(0.45, 0.50), timestamp: 0.010) { spaceEvents.append(e) }
    var fourLanding = threeFingers(0.47, 0.50)
    fourLanding.append(TouchSample(x: 0.55, y: 0.50, isTouching: true))
    if let e = spaceLandingRec.process(touches: fourLanding, timestamp: 0.016) { spaceEvents.append(e) }
    check(spaceEvents == [.touchedDown, .cancelled], "Rapid 3->4 finger landing must cancel without locking .began; got \(spaceEvents)")

    // 6. isTracking gate: true ONLY during locked horizontal tracking.
    var gateRec = HorizontalThreeFingerRecognizer()
    check(!gateRec.isTracking, "Idle recognizer must not swallow gestures")
    _ = gateRec.process(touches: threeFingers(0.40, 0.50), timestamp: 0.0)
    check(!gateRec.isTracking, "Armed touch-down must not swallow before horizontal lock")
    _ = gateRec.process(touches: threeFingers(0.45, 0.50), timestamp: 0.02)
    check(gateRec.isTracking, "Horizontally locked swipe must activate gesture gate")
    _ = gateRec.process(touches: [], timestamp: 0.04)
    check(!gateRec.isTracking, "Releasing fingers must release gesture gate immediately")

    // 6b. Very fast horizontal flick lifting before minHoldDuration emits .quickFlick instead of .cancelled.
    var quickRightRec = HorizontalThreeFingerRecognizer()
    _ = quickRightRec.process(touches: threeFingers(0.40, 0.50), timestamp: 0.000)
    _ = quickRightRec.process(touches: threeFingers(0.46, 0.50), timestamp: 0.010)
    let quickRightEnd = quickRightRec.process(touches: [], timestamp: 0.014)
    check(quickRightEnd == .quickFlick(direction: .right), "Fast right flick lifting before minHoldDuration should emit .quickFlick(.right); got \(String(describing: quickRightEnd))")

    var quickLeftRec = HorizontalThreeFingerRecognizer()
    _ = quickLeftRec.process(touches: threeFingers(0.55, 0.50), timestamp: 0.000)
    _ = quickLeftRec.process(touches: threeFingers(0.49, 0.50), timestamp: 0.010)
    let quickLeftEnd = quickLeftRec.process(touches: Array(threeFingers(0.49, 0.50).prefix(2)), timestamp: 0.014)
    check(quickLeftEnd == .quickFlick(direction: .left), "Fast left flick dropping to 2 fingers before minHoldDuration should emit .quickFlick(.left); got \(String(describing: quickLeftEnd))")

    // 6c. Quick flick lifting right after .began preserves non-zero velocity in .ended.
    var postLockRec = HorizontalThreeFingerRecognizer()
    _ = postLockRec.process(touches: threeFingers(0.40, 0.50), timestamp: 0.000)
    let postLockBegan = postLockRec.process(touches: threeFingers(0.46, 0.50), timestamp: 0.020)
    check(postLockBegan == .began(direction: .right, normalizedDeltaX: 0), "Expected .began on lock")
    let postLockEnd = postLockRec.process(touches: [], timestamp: 0.024)
    if case .ended(let dx, let vx) = postLockEnd {
        check(abs(dx) < 0.001 && vx > 1.0, "Lift right after lock must preserve pre-lock flick velocity; got dx=\(dx), vx=\(vx)")
    } else {
        check(false, "Expected .ended on lift right after lock; got \(String(describing: postLockEnd))")
    }

    // 7. MultitouchSupport ABI stride check.
    check(MemoryLayout<MTTouch>.stride == 96, "MTTouch stride must match macOS MultitouchSupport ABI (96 bytes)")
}

private func testWindowRaiserZOrderCheck() {
    let order: [CGWindowID] = [20, 30, 40, 10]
    check(
        WindowRaiser.isWindow(20, aboveAllOf: [10], inOrder: order),
        "Front window 20 should be confirmed above back window 10"
    )
    check(
        WindowRaiser.isWindow(30, aboveAllOf: [40, 10], inOrder: order),
        "Middle window 30 should be confirmed above 40 and 10"
    )
    check(
        !WindowRaiser.isWindow(40, aboveAllOf: [30, 10], inOrder: order),
        "Window 40 below 30 must not pass above-all check"
    )
    check(
        !WindowRaiser.isWindow(99, aboveAllOf: [10], inOrder: order),
        "Missing window ID must not pass above-all check"
    )
}

private func testQuitAndDeleteParsing() {
    check(
        QuitAndDeleteTweak.extractOpenAppName(from: "The item “Spotify” can’t be moved to the Trash because it’s open.") == "Spotify",
        "Should parse Finder curly-quote open-app alert"
    )
    check(
        QuitAndDeleteTweak.extractOpenAppName(from: "\"Slack.app\" can't be moved to the Trash because it's open.") == "Slack.app",
        "Should parse straight-quote open-app alert"
    )
    check(
        QuitAndDeleteTweak.extractOpenAppName(from: "The operation can't be completed because the item “Discord” is in use.") == "Discord",
        "Should parse in-use Finder alert"
    )
    check(
        QuitAndDeleteTweak.extractOpenAppName(from: "Are you sure you want to empty the Trash?") == nil,
        "Should ignore unrelated Finder alerts"
    )
}

@main
struct MacBitsTestRunner {
    static func main() {
        testLayerPartitioning()
        testLayerScrubMath()
        testThreeFingerRecognizer()
        testWindowRaiserZOrderCheck()
        testQuitAndDeleteParsing()
        print("MacBits tests: \(passed) passed, \(failures) failed")
        if failures > 0 {
            exit(1)
        }
    }
}
