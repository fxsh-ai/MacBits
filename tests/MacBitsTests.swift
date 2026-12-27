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

    // 4b. Display-link settle curve: exact endpoints, strictly monotonic, zero overshoot.
    check(abs(LayerScrubMath.settleCurve(0.0) - 0.0) < 0.001, "Settle curve at 0 must be 0")
    check(abs(LayerScrubMath.settleCurve(1.0) - 1.0) < 0.001, "Settle curve at 1 must be 1")
    var prevSettle: CGFloat = -0.001
    var settleMonotonic = true
    for i in 0...20 {
        let v = LayerScrubMath.settleCurve(CGFloat(i) / 20.0, initialSlope: 2.0)
        if v < prevSettle || v > 1.0001 { settleMonotonic = false }
        prevSettle = v
    }
    check(settleMonotonic, "Settle curve must be strictly monotonic with zero overshoot")

    // 4c. Live rapid-swipe retargeting: advances same-direction steps, unwinds to 0, rejects crossing 0 or spam overflow.
    check(LayerSwipeAnimator.retargetedStepTarget(currentTarget: 1, deltaSteps: 1, layerCount: 3) == 2, "Right flick during right settle should advance target to 2")
    check(LayerSwipeAnimator.retargetedStepTarget(currentTarget: 1, deltaSteps: -1, layerCount: 3) == 0, "Left flick during right settle should cleanly unwind target back to 0")
    check(LayerSwipeAnimator.retargetedStepTarget(currentTarget: -1, deltaSteps: -1, layerCount: 3) == -2, "Left flick during left settle should advance target to -2")
    check(LayerSwipeAnimator.retargetedStepTarget(currentTarget: 1, deltaSteps: -2, layerCount: 3) == nil, "Retargeting must not cross zero mid-overlay")
    check(LayerSwipeAnimator.retargetedStepTarget(currentTarget: 6, deltaSteps: 1, layerCount: 3) == nil, "Retargeting must cap queued step magnitude")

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

    // 6. Pull-in pose (left swipe): starts at rest behind stack (no frame-1 teleport), glides out left, pops in front continuously across Z-swap, lands at origin.
    let pullStart = LayerScrubMath.pullInPose(eased: 0.0)
    let pullBeforeSwap = LayerScrubMath.pullInPose(eased: LayerScrubMath.pullInSwapPoint - 0.0001)
    let pullAtSwap = LayerScrubMath.pullInPose(eased: LayerScrubMath.pullInSwapPoint)
    let pullEnd = LayerScrubMath.pullInPose(eased: 1.0)
    check(abs(pullStart.translationX) < 0.001 && abs(pullStart.scale - 1.0) < 0.001 && abs(pullStart.opacity - 1.0) < 0.001 && pullStart.isBehindStack, "Pull-in must start at rest behind stack with full opacity (no frame-1 teleport)")
    check(pullBeforeSwap.isBehindStack && !pullAtSwap.isBehindStack, "Pull-in must pop in front of stack at swap point")
    check(pullAtSwap.translationX < -200 && abs(pullBeforeSwap.translationX - pullAtSwap.translationX) < 0.5, "Pull-in X must glide left and be continuous across Z-swap")
    check(abs(pullBeforeSwap.scale - pullAtSwap.scale) < 0.001 && abs(pullBeforeSwap.opacity - pullAtSwap.opacity) < 0.01, "Pull-in scale and opacity must be continuous across Z-swap")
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

    // 6d. Natural ~36-degree wrist-arc horizontal swipe must lock and end cleanly (no dead zone).
    var arcRec = HorizontalThreeFingerRecognizer()
    var arcEvents: [ThreeFingerSwipeEvent] = []
    for i in 0...10 {
        let u = Double(i) / 10.0
        if let e = arcRec.process(touches: threeFingers(0.40 + 0.14 * u, 0.50 + 0.10 * u), timestamp: u * 0.080) {
            arcEvents.append(e)
        }
    }
    if let e = arcRec.process(touches: [], timestamp: 0.088) { arcEvents.append(e) }
    check(arcEvents.contains(where: { if case .began(.right, _) = $0 { return true }; return false }), "Natural 36-deg wrist-arc swipe must lock .began(.right); got \(arcEvents)")
    check(arcEvents.contains(where: { if case .ended = $0 { return true }; return false }), "Natural 36-deg wrist-arc swipe must emit .ended; got \(arcEvents)")

    // 6e. Slight vertical finger-landing roll (~1.6mm Y jitter) before moving horizontally must not permanently ignore the swipe.
    var rollRec = HorizontalThreeFingerRecognizer()
    var rollEvents: [ThreeFingerSwipeEvent] = []
    let rollFrames: [(Double, Double, Double)] = [
        (0.400, 0.500, 0.000),
        (0.405, 0.516, 0.008),
        (0.435, 0.520, 0.016),
        (0.480, 0.522, 0.024),
        (0.530, 0.522, 0.032),
    ]
    for (x, y, t) in rollFrames {
        if let e = rollRec.process(touches: threeFingers(x, y), timestamp: t) { rollEvents.append(e) }
    }
    if let e = rollRec.process(touches: [], timestamp: 0.040) { rollEvents.append(e) }
    check(rollEvents.contains(where: { if case .began(.right, _) = $0 { return true }; return false }), "Slight Y roll on touch-down followed by horizontal swipe must still trigger .began; got \(rollEvents)")

    // 6f. Brief 1-frame 3->2->3 contact dip while armed must preserve swipe progress instead of cancelling.
    var dipRec = HorizontalThreeFingerRecognizer()
    var dipEvents: [ThreeFingerSwipeEvent] = []
    if let e = dipRec.process(touches: threeFingers(0.400, 0.50), timestamp: 0.000) { dipEvents.append(e) }
    if let e = dipRec.process(touches: threeFingers(0.415, 0.50), timestamp: 0.010) { dipEvents.append(e) }
    if let e = dipRec.process(touches: Array(threeFingers(0.422, 0.50).prefix(2)), timestamp: 0.016) { dipEvents.append(e) }
    if let e = dipRec.process(touches: threeFingers(0.435, 0.50), timestamp: 0.024) { dipEvents.append(e) }
    if let e = dipRec.process(touches: threeFingers(0.460, 0.50), timestamp: 0.034) { dipEvents.append(e) }
    if let e = dipRec.process(touches: [], timestamp: 0.042) { dipEvents.append(e) }
    check(dipEvents.contains(where: { if case .began(.right, _) = $0 { return true }; return false }), "1-frame 3->2->3 dip while armed must still lock .began(.right); got \(dipEvents)")

    // 6g. Fast short flick (dx=0.025 in 14ms) lifting before minHoldDuration must emit .quickFlick.
    var shortFlickRec = HorizontalThreeFingerRecognizer()
    _ = shortFlickRec.process(touches: threeFingers(0.500, 0.50), timestamp: 0.000)
    _ = shortFlickRec.process(touches: threeFingers(0.513, 0.50), timestamp: 0.007)
    _ = shortFlickRec.process(touches: threeFingers(0.525, 0.50), timestamp: 0.014)
    let shortFlickEnd = shortFlickRec.process(touches: [], timestamp: 0.020)
    check(shortFlickEnd == .quickFlick(direction: .right), "Fast short flick (dx=0.025 in 14ms) must emit .quickFlick(.right); got \(String(describing: shortFlickEnd))")

    // 6h. Resting 3 fingers briefly then flicking must preserve true flick velocity (not diluted by rest time).
    var restFlickRec = HorizontalThreeFingerRecognizer()
    _ = restFlickRec.process(touches: threeFingers(0.500, 0.50), timestamp: 0.000)
    _ = restFlickRec.process(touches: threeFingers(0.500, 0.50), timestamp: 0.120)
    _ = restFlickRec.process(touches: threeFingers(0.515, 0.50), timestamp: 0.130)
    let restBegan = restFlickRec.process(touches: threeFingers(0.535, 0.50), timestamp: 0.140)
    check(restBegan == .began(direction: .right, normalizedDeltaX: 0), "Rest-then-flick should lock .began(.right); got \(String(describing: restBegan))")
    let restEnd = restFlickRec.process(touches: [], timestamp: 0.146)
    if case .ended(_, let vx) = restEnd {
        check(vx > 1.0, "Rest-then-flick must preserve recent flick velocity instead of dividing by rest duration; got vx=\(vx)")
    } else {
        check(false, "Rest-then-flick must emit .ended on lift; got \(String(describing: restEnd))")
    }

    // 6i. Multi-device isolation: idle/1-finger frames from a second device must not cancel an active 3-finger swipe.
    var multiRec = MultiDeviceThreeFingerRecognizer()
    let trackpadID: UInt = 1001
    let mouseID: UInt = 2002
    var multiEvents: [ThreeFingerSwipeEvent] = []
    if let e = multiRec.process(deviceID: trackpadID, touches: threeFingers(0.40, 0.50), timestamp: 0.000) { multiEvents.append(e) }
    if let e = multiRec.process(deviceID: mouseID, touches: [TouchSample(x: 0.5, y: 0.5, isTouching: true)], timestamp: 0.008) { multiEvents.append(e) }
    if let e = multiRec.process(deviceID: trackpadID, touches: threeFingers(0.45, 0.50), timestamp: 0.020) { multiEvents.append(e) }
    if let e = multiRec.process(deviceID: mouseID, touches: [], timestamp: 0.025) { multiEvents.append(e) }
    if let e = multiRec.process(deviceID: trackpadID, touches: threeFingers(0.55, 0.50), timestamp: 0.040) { multiEvents.append(e) }
    if let e = multiRec.process(deviceID: trackpadID, touches: [], timestamp: 0.050) { multiEvents.append(e) }
    check(multiEvents.contains(where: { if case .began(.right, _) = $0 { return true }; return false }), "Interleaved frames from another multitouch device must not cancel trackpad swipe; got \(multiEvents)")
    check(multiEvents.contains(where: { if case .ended = $0 { return true }; return false }), "Trackpad swipe must finish cleanly despite second device frames; got \(multiEvents)")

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
    check(
        !QuitAndDeleteTweak.shouldPollForAlerts(frontmostBundleID: "com.google.Chrome", hasVisiblePanel: false),
        "Should not poll Accessibility when a non-Finder app is frontmost and no panel is visible"
    )
    check(
        QuitAndDeleteTweak.shouldPollForAlerts(frontmostBundleID: "com.apple.finder", hasVisiblePanel: false),
        "Should poll when Finder is frontmost"
    )
    check(
        QuitAndDeleteTweak.shouldPollForAlerts(frontmostBundleID: "com.google.Chrome", hasVisiblePanel: true),
        "Should still poll while companion panel is visible so dismissal is tracked"
    )
    let candidates = QuitAndDeleteTweak.candidateAlertPIDs(
        runningApps: [
            (pid: 100, bundleID: "com.google.Chrome"),
            (pid: 101, bundleID: "com.apple.finder"),
            (pid: 102, bundleID: "com.spotify.client"),
            (pid: 103, bundleID: "com.apple.coreservices.uiagent"),
            (pid: 104, bundleID: "com.macbits.app"),
        ],
        ownPID: 104
    )
    check(
        candidates == [101, 103],
        "Should only scan Finder and system alert owner bundles, never third-party apps"
    )
}

private func testMouseGestureProfileAndMath() {
    let defaults = MouseGestureProfile.defaultProfile
    let middle = defaults.binding(for: 2)
    let back = defaults.binding(for: 3)
    let forward = defaults.binding(for: 4)
    check(middle?.click == .passThrough && middle?.drag == .trackpadFourFinger,
          "Button 3 (index 2) default should pass through click and run 4-finger trackpad gestures on drag")
    check(back?.click == .layerSwipeNext && back?.drag == .layerScrub,
          "Button 4 (index 3) default should click to swipe 1 layer and hold+drag to scrub live layers")
    check(forward?.needsInterception == false,
          "Button 5 (index 4) default (passThrough + none) must bypass event interception")
    check(middle?.needsInterception == true && back?.needsInterception == true,
          "Middle and back defaults must intercept events")

    // Button formatter and arbitrary extra button bounds (e.g. 6-button vertical mouse -> index 5).
    check(!MouseButtonFormatter.isSupportedExtraButton(0) && !MouseButtonFormatter.isSupportedExtraButton(1),
          "Left and right clicks must never be treated as extra buttons")
    check(MouseButtonFormatter.isSupportedExtraButton(5) && MouseButtonFormatter.title(for: 5) == "Button 6",
          "Button index 5 must be supported and labeled Button 6")

    // Rebinding to an unused extra button (Button 6 / index 5) and collision swap.
    var custom = defaults
    custom.rebind(id: MouseGestureProfile.defaultMiddleID, to: 5)
    check(custom.binding(for: 5)?.drag == .trackpadFourFinger && custom.binding(for: 2) == nil,
          "Rebinding row to Button 6 (index 5) must move the rule to index 5")

    custom.rebind(id: MouseGestureProfile.defaultMiddleID, to: 3)
    check(custom.binding(for: 3)?.drag == .trackpadFourFinger && custom.binding(for: 5)?.drag == .layerScrub,
          "Rebinding onto an already-used button must swap button numbers without losing either rule")

    // Add new button deduplicates existing buttons and appends unseen buttons.
    let existingID = custom.addOrFindBinding(for: 3)
    check(existingID == MouseGestureProfile.defaultMiddleID && custom.bindings.count == 3,
          "addOrFindBinding for an existing button must return existing row without duplicating")
    let addedID = custom.addOrFindBinding(for: 6)
    check(addedID != nil && custom.bindings.count == 4 && custom.binding(for: 6)?.click == .passThrough,
          "addOrFindBinding for unseen Button 7 (index 6) must append a new default row")
    if let addedID {
        custom.removeBinding(id: addedID)
    }
    check(custom.bindings.count == 3, "removeBinding should remove the extra row")

    custom.naturalHorizontalSwipe = false
    if let encoded = MouseGestureTweak.encodeProfile(custom),
       let decoded = MouseGestureTweak.decodeProfile(from: encoded) {
        check(decoded == custom, "MouseGestureProfile JSON round-trip must preserve all bindings and flags")
    } else {
        check(false, "Failed to encode/decode MouseGestureProfile")
    }

    // Horizontal DockSwipe sign and scale math.
    let screen = CGSize(width: 1440, height: 900)
    let naturalLeft = DockSwipeMath.dockSwipeDelta(
        axis: .horizontal, deltaX: -100, deltaY: 0, screenSize: screen, spaceCount: 3, naturalHorizontal: true
    )
    let reversedLeft = DockSwipeMath.dockSwipeDelta(
        axis: .horizontal, deltaX: -100, deltaY: 0, screenSize: screen, spaceCount: 3, naturalHorizontal: false
    )
    check(naturalLeft > 0, "Natural horizontal drag left must produce positive pre-flip DockSwipe delta")
    check(abs(naturalLeft + reversedLeft) < 0.0001, "Toggling naturalHorizontal must invert horizontal delta cleanly")

    // Vertical DockSwipe sign: Up (deltaY < 0) -> Mission Control (< 0 pre-flip), Down (deltaY > 0) -> App Expose (> 0 pre-flip).
    let upDelta = DockSwipeMath.dockSwipeDelta(
        axis: .vertical, deltaX: 0, deltaY: -80, screenSize: screen, spaceCount: 3, naturalHorizontal: true
    )
    let downDelta = DockSwipeMath.dockSwipeDelta(
        axis: .vertical, deltaX: 0, deltaY: 80, screenSize: screen, spaceCount: 3, naturalHorizontal: false
    )
    check(upDelta < 0 && downDelta > 0, "Vertical drag Up/Down signs must remain stable regardless of horizontal natural setting")

    // Release cancellation: intentional pullback cancels, tiny physical button-release recoil does not.
    check(!DockSwipeMath.shouldCancelOnRelease(accumPrimary: 80, peakPrimary: 80),
          "Releasing at peak displacement should commit DockSwipe")
    check(!DockSwipeMath.shouldCancelOnRelease(accumPrimary: 74, peakPrimary: 80),
          "Small 6px mouse-button release recoil must NOT cancel a short DockSwipe")
    check(DockSwipeMath.shouldCancelOnRelease(accumPrimary: 50, peakPrimary: 80),
          "Intentional 30px pullback from peak must cancel DockSwipe")
    check(DockSwipeMath.shouldCancelOnRelease(accumPrimary: 6, peakPrimary: 6),
          "Tiny sub-threshold displacement should cancel DockSwipe")
}

private func testMouseGestureStateMachine() {
    let profile = MouseGestureProfile.defaultProfile

    // 1. Unconfigured Forward button (index 4) passes through completely untouched.
    var sm = MouseGestureStateMachine()
    let fwdDown = sm.handleMouseDown(buttonNumber: 4, profile: profile, timestamp: 1.0)
    check(!fwdDown.consumeEvent && fwdDown.outputs.isEmpty && !sm.isActive,
          "Unconfigured button must pass through mouseDown without activating state machine")
    let fwdUp = sm.handleMouseUp(buttonNumber: 4, timestamp: 1.05)
    check(!fwdUp.consumeEvent && fwdUp.outputs.isEmpty,
          "Unconfigured button mouseUp must pass through")

    // 2. Middle button (index 2) quick click (with slight hand jitter below threshold) -> passThrough click.
    let midDown = sm.handleMouseDown(buttonNumber: 2, profile: profile, timestamp: 2.0)
    check(midDown.consumeEvent && midDown.outputs.isEmpty && sm.isActive,
          "Middle down must be consumed into pending state without prewarming layer swipe")
    let midJitter = sm.handleMouseMoved(deltaX: 4, deltaY: -3, timestamp: 2.01)
    check(midJitter.consumeEvent && midJitter.outputs.isEmpty,
          "Sub-threshold mouse jitter while pending must not start a drag")
    let midUp = sm.handleMouseUp(buttonNumber: 2, timestamp: 2.04)
    check(midUp.consumeEvent && midUp.outputs == [.performClick(buttonNumber: 2, action: .passThrough)],
          "Middle click release must emit passThrough click")
    check(!sm.isActive, "State machine must return to idle after click")

    // 3. Middle button hold + drag left -> horizontal DockSwipe began/changed/ended (commit).
    _ = sm.handleMouseDown(buttonNumber: 2, profile: profile, timestamp: 3.0)
    let hBegan = sm.handleMouseMoved(deltaX: -14, deltaY: 2, timestamp: 3.02)
    check(hBegan.outputs == [.dockSwipeBegan(axis: .horizontal, deltaX: -14, deltaY: 2)],
          "Middle drag left past threshold must lock horizontal DockSwipe; got \(hBegan.outputs)")
    let hChanged = sm.handleMouseMoved(deltaX: -30, deltaY: 5, timestamp: 3.04)
    check(hChanged.outputs == [.dockSwipeChanged(axis: .horizontal, deltaX: -30, deltaY: 5)],
          "Horizontal DockSwipe must stream subsequent deltas")
    let hEnded = sm.handleMouseUp(buttonNumber: 2, timestamp: 3.06)
    check(hEnded.outputs == [.dockSwipeEnded(axis: .horizontal, cancelled: false)],
          "Releasing after dragging left must commit horizontal DockSwipe")

    // 4. Middle button hold + drag up: tiny 4px button recoil commits; intentional 30px pullback cancels.
    _ = sm.handleMouseDown(buttonNumber: 2, profile: profile, timestamp: 4.0)
    let vBegan = sm.handleMouseMoved(deltaX: 2, deltaY: -45, timestamp: 4.02)
    check(vBegan.outputs == [.dockSwipeBegan(axis: .vertical, deltaX: 2, deltaY: -45)],
          "Middle drag up must lock vertical DockSwipe for Mission Control")
    _ = sm.handleMouseMoved(deltaX: 0, deltaY: 4, timestamp: 4.04)
    let vRecoilCommit = sm.handleMouseUp(buttonNumber: 2, timestamp: 4.06)
    check(vRecoilCommit.outputs == [.dockSwipeEnded(axis: .vertical, cancelled: false)],
          "Tiny 4px button-release recoil on short drag must still commit DockSwipe")

    _ = sm.handleMouseDown(buttonNumber: 2, profile: profile, timestamp: 4.2)
    _ = sm.handleMouseMoved(deltaX: 0, deltaY: -60, timestamp: 4.22)
    _ = sm.handleMouseMoved(deltaX: 0, deltaY: 32, timestamp: 4.24)
    let vCancelled = sm.handleMouseUp(buttonNumber: 2, timestamp: 4.26)
    check(vCancelled.outputs == [.dockSwipeEnded(axis: .vertical, cancelled: true)],
          "Intentional 32px vertical pullback before release must end with cancelled=true")

    // 5. Back button (index 3) click -> prewarms on down, triggers Layer Swipe (Next) on release without cancelling prewarm.
    let backDown = sm.handleMouseDown(buttonNumber: 3, profile: profile, timestamp: 5.0)
    check(backDown.consumeEvent && backDown.outputs == [.prewarmLayerSwipe],
          "Back down must prewarm LayerSwipe immediately")
    let backClickUp = sm.handleMouseUp(buttonNumber: 3, timestamp: 5.05)
    check(backClickUp.outputs == [.performClick(buttonNumber: 3, action: .layerSwipeNext)],
          "Back quick click must trigger Layer Swipe (Next) while keeping prewarm alive")

    // 6. Back button hold + drag right -> live Layer Scrub began/changed/ended with velocity.
    _ = sm.handleMouseDown(buttonNumber: 3, profile: profile, timestamp: 6.0)
    let scrubBegan = sm.handleMouseMoved(deltaX: 12, deltaY: 1, timestamp: 6.02)
    check(scrubBegan.outputs == [.layerScrubBegan(direction: .right)],
          "Back drag right must begin live layer scrub")
    let expectedScaled = 60 * sm.layerScrubGain
    let scrubMove = sm.handleMouseMoved(deltaX: 60, deltaY: 0, timestamp: 6.04)
    if case .layerScrubChanged(let tx, let vx) = scrubMove.outputs.first {
        check(abs(tx - expectedScaled) < 0.001 && vx > 100, "Layer scrub must report scaled translation and positive velocity; got tx=\(tx), vx=\(vx)")
    } else {
        check(false, "Expected layerScrubChanged, got \(scrubMove.outputs)")
    }
    let scrubEnd = sm.handleMouseUp(buttonNumber: 3, timestamp: 6.06)
    if case .layerScrubEnded(let tx, let vx) = scrubEnd.outputs.first {
        check(abs(tx - expectedScaled) < 0.001 && vx > 100, "Layer scrub end must carry final translation and velocity")
    } else {
        check(false, "Expected layerScrubEnded, got \(scrubEnd.outputs)")
    }

    // 6b. Short flick with tiny 2px thumb-release recoil preserves forward flick velocity.
    _ = sm.handleMouseDown(buttonNumber: 3, profile: profile, timestamp: 6.2)
    _ = sm.handleMouseMoved(deltaX: 14, deltaY: 0, timestamp: 6.215)
    _ = sm.handleMouseMoved(deltaX: 35, deltaY: 0, timestamp: 6.235)
    _ = sm.handleMouseMoved(deltaX: -2, deltaY: 0, timestamp: 6.245)
    let recoilEnd = sm.handleMouseUp(buttonNumber: 3, timestamp: 6.250)
    if case .layerScrubEnded(_, let vx) = recoilEnd.outputs.first {
        check(vx > 240, "Tiny 2px button-release recoil must not kill short flick velocity; got vx=\(vx)")
    } else {
        check(false, "Expected layerScrubEnded after short flick with recoil")
    }

    // 7. Arbitrary 6th button (index 5, e.g. vertical mouse scroll-wheel click) works identically once bound.
    var sixButtonProfile = profile
    sixButtonProfile.rebind(id: MouseGestureProfile.defaultMiddleID, to: 5)
    let b6Down = sm.handleMouseDown(buttonNumber: 5, profile: sixButtonProfile, timestamp: 6.5)
    check(b6Down.consumeEvent && sm.isActive, "Rebound Button 6 (index 5) must be intercepted")
    let b6Drag = sm.handleMouseMoved(deltaX: 0, deltaY: -18, timestamp: 6.52)
    check(b6Drag.outputs == [.dockSwipeBegan(axis: .vertical, deltaX: 0, deltaY: -18)],
          "Rebound Button 6 drag up must trigger vertical DockSwipe")
    let b6Up = sm.handleMouseUp(buttonNumber: 5, timestamp: 6.55)
    check(b6Up.outputs == [.dockSwipeEnded(axis: .vertical, cancelled: false)],
          "Releasing rebound Button 6 must commit vertical DockSwipe")

    // 8. Single-axis drag mode ignores orthogonal movement until primary axis crosses threshold.
    var singleAxisProfile = profile
    if let idx = singleAxisProfile.bindings.firstIndex(where: { $0.buttonNumber == 4 }) {
        singleAxisProfile.bindings[idx].click = .disabled
        singleAxisProfile.bindings[idx].drag = .spacesHorizontal
    }
    _ = sm.handleMouseDown(buttonNumber: 4, profile: singleAxisProfile, timestamp: 7.0)
    let vertOnly = sm.handleMouseMoved(deltaX: 2, deltaY: 40, timestamp: 7.02)
    check(vertOnly.outputs.isEmpty, "spacesHorizontal must ignore pure vertical drag")
    let disabledClick = sm.handleMouseUp(buttonNumber: 4, timestamp: 7.04)
    check(disabledClick.consumeEvent && disabledClick.outputs.isEmpty,
          "Disabled click action must consume release without emitting performClick")

    // 9. Mid-drag cancel() cleanly tears down active gesture.
    _ = sm.handleMouseDown(buttonNumber: 3, profile: profile, timestamp: 8.0)
    _ = sm.handleMouseMoved(deltaX: -14, deltaY: 0, timestamp: 8.02)
    let cancelledOutputs = sm.cancel()
    check(cancelledOutputs == [.layerScrubCancelled] && !sm.isActive,
          "cancel() during layer scrub must emit layerScrubCancelled and reset to idle")
}

private func testSmoothScrollEngine() {
    let defaults = SmoothScrollSettings.default

    // 1. Interception filter: only discrete mouse wheel without zoom modifiers is intercepted.
    let discreteTick = SmoothScrollInput(
        deltaY: -1, deltaX: 0, isContinuous: false,
        scrollPhase: 0, momentumPhase: 0,
        isZoomModifierPressed: false, isShiftPressed: false
    )
    let trackpadTick = SmoothScrollInput(
        deltaY: -10, deltaX: 0, isContinuous: true,
        scrollPhase: 2, momentumPhase: 0,
        isZoomModifierPressed: false, isShiftPressed: false
    )
    let momentumTrackpadTick = SmoothScrollInput(
        deltaY: -4, deltaX: 0, isContinuous: false,
        scrollPhase: 0, momentumPhase: 2,
        isZoomModifierPressed: false, isShiftPressed: false
    )
    let zoomTick = SmoothScrollInput(
        deltaY: 1, deltaX: 0, isContinuous: false,
        scrollPhase: 0, momentumPhase: 0,
        isZoomModifierPressed: true, isShiftPressed: false
    )
    let zeroTick = SmoothScrollInput(
        deltaY: 0, deltaX: 0, isContinuous: false,
        scrollPhase: 0, momentumPhase: 0,
        isZoomModifierPressed: false, isShiftPressed: false
    )

    check(SmoothScrollEngine.shouldIntercept(discreteTick), "Discrete mouse wheel tick must be intercepted")
    check(!SmoothScrollEngine.shouldIntercept(trackpadTick), "Continuous trackpad scroll must pass through")
    check(!SmoothScrollEngine.shouldIntercept(momentumTrackpadTick), "Native momentum scroll must pass through")
    check(!SmoothScrollEngine.shouldIntercept(zoomTick), "Command/Control zoom scroll must pass through")
    check(!SmoothScrollEngine.shouldIntercept(zeroTick), "Zero-delta scroll must not be intercepted")

    // 2. Single notch converges to basePixelsPerNotch without overshoot and emits trackpad phase lifecycle.
    var engine = SmoothScrollEngine()
    let dt = 1.0 / 120.0
    var now = 10.0
    engine.enqueue(discreteTick, settings: defaults, now: now)
    check(!engine.isIdle, "Engine must become active after enqueue")

    var emitted: [SmoothScrollFrameEvent] = []
    for _ in 0..<240 {
        now += dt
        let frameEvents = engine.step(dt: dt, settings: defaults, now: now)
        emitted.append(contentsOf: frameEvents)
        if engine.isIdle { break }
    }

    check(engine.isIdle, "Engine must settle back to idle within 2 seconds after a single notch")
    let totalY = emitted.reduce(0.0) { $0 + $1.deltaY }
    check(abs(totalY - (-SmoothScrollEngine.basePixelsPerNotch)) < 0.5,
          "Single notch total distance should match basePixelsPerNotch (-48), got \(totalY)")
    check(emitted.allSatisfy { $0.deltaY <= 0.0001 }, "Single downward notch must never overshoot upward")
    check(emitted.first?.scrollPhase == SmoothScrollEngine.scrollPhaseBegan,
          "First frame must emit scrollPhaseBegan")
    check(emitted.contains { $0.scrollPhase == SmoothScrollEngine.scrollPhaseEnded },
          "Active phase must transition via scrollPhaseEnded")
    check(emitted.contains { $0.momentumPhase == SmoothScrollEngine.momentumPhaseBegin },
          "Glide phase must emit momentumPhaseBegin")
    check(emitted.last?.momentumPhase == SmoothScrollEngine.momentumPhaseEnd,
          "Settling from momentum must emit momentumPhaseEnd")

    // 3. Rapid wheel spins accelerate smoothly and cover more distance per notch than slow ticks.
    var slowEngine = SmoothScrollEngine()
    var fastEngine = SmoothScrollEngine()
    slowEngine.enqueue(discreteTick, settings: defaults, now: 20.0)
    slowEngine.enqueue(discreteTick, settings: defaults, now: 20.25)
    let slowTarget = abs(slowEngine.remainingY)

    fastEngine.enqueue(discreteTick, settings: defaults, now: 20.0)
    fastEngine.enqueue(discreteTick, settings: defaults, now: 20.025)
    fastEngine.enqueue(discreteTick, settings: defaults, now: 20.050)
    let fastTargetPerNotch = abs(fastEngine.remainingY) / 3.0
    let slowTargetPerNotch = slowTarget / 2.0
    check(fastTargetPerNotch > slowTargetPerNotch * 1.2,
          "Rapid wheel spin should accelerate per-notch distance (fast=\(fastTargetPerNotch), slow=\(slowTargetPerNotch))")

    // 4. Opposite-direction wheel tick cancels opposing inertia immediately.
    var revEngine = SmoothScrollEngine()
    var revNow = 30.0
    revEngine.enqueue(discreteTick, settings: defaults, now: revNow)
    for _ in 0..<5 {
        revNow += dt
        _ = revEngine.step(dt: dt, settings: defaults, now: revNow)
    }
    check(revEngine.remainingY < 0 && revEngine.velocityY < 0, "Should be scrolling negatively before reversal")
    let upTick = SmoothScrollInput(
        deltaY: 1, deltaX: 0, isContinuous: false,
        scrollPhase: 0, momentumPhase: 0,
        isZoomModifierPressed: false, isShiftPressed: false
    )
    revEngine.enqueue(upTick, settings: defaults, now: revNow + 0.01)
    check(revEngine.remainingY > 0 && revEngine.velocityY >= 0,
          "Reversing wheel direction must immediately cancel opposing inertia")

    // 5. New wheel tick during momentum ends momentum cleanly before starting a fresh active gesture.
    var reengageEngine = SmoothScrollEngine()
    var t = 40.0
    reengageEngine.enqueue(discreteTick, settings: defaults, now: t)
    for _ in 0..<42 {
        t += dt
        _ = reengageEngine.step(dt: dt, settings: defaults, now: t)
    }
    check(reengageEngine.phaseState == .momentum, "Engine should be in momentum after >280ms without ticks")
    reengageEngine.enqueue(discreteTick, settings: defaults, now: t + dt)
    let handoff = reengageEngine.step(dt: dt, settings: defaults, now: t + 2 * dt)
    check(handoff.count == 2
          && handoff[0].momentumPhase == SmoothScrollEngine.momentumPhaseEnd
          && handoff[1].scrollPhase == SmoothScrollEngine.scrollPhaseBegan,
          "Re-engaging mid-momentum must emit momentumPhaseEnd followed by scrollPhaseBegan")

    // 5b. Slow tactile wheel scrolling (4 notches/sec, 250ms apart) stays one continuous gesture
    // without phase restarts and maintains smooth velocity without sawtooth lunging.
    var slowTactile = SmoothScrollEngine()
    var st = 45.0
    var slowEvents: [SmoothScrollFrameEvent] = []
    var steadyMinSpeed = Double.infinity
    var steadyMaxSpeed = 0.0
    for notch in 0..<6 {
        slowTactile.enqueue(discreteTick, settings: defaults, now: st)
        for _ in 0..<30 { // 30 frames @ 120Hz = 250ms between notches
            st += dt
            let evs = slowTactile.step(dt: dt, settings: defaults, now: st)
            slowEvents.append(contentsOf: evs)
            if notch >= 2 {
                let speed = abs(slowTactile.velocityY)
                steadyMinSpeed = min(steadyMinSpeed, speed)
                steadyMaxSpeed = max(steadyMaxSpeed, speed)
            }
        }
    }
    let beganCount = slowEvents.filter { $0.scrollPhase == SmoothScrollEngine.scrollPhaseBegan }.count
    let endedCount = slowEvents.filter { $0.scrollPhase == SmoothScrollEngine.scrollPhaseEnded }.count
    check(beganCount == 1 && endedCount == 0,
          "Slow 4-notch/sec scrolling must stay one continuous gesture (began=\(beganCount), ended=\(endedCount))")
    let rippleRatio = steadyMaxSpeed / max(steadyMinSpeed, 0.001)
    check(rippleRatio < 2.2,
          "Slow 4-notch/sec velocity must stay smooth without sawtooth jerks (max/min=\(rippleRatio))")

    // 6. Reverse wheel direction and Shift + vertical -> horizontal mapping.
    var customSettings = SmoothScrollSettings.default
    customSettings.reverseDirection = true
    customSettings.horizontalWithShift = true
    var shiftEngine = SmoothScrollEngine()
    let shiftTick = SmoothScrollInput(
        deltaY: -1, deltaX: 0, isContinuous: false,
        scrollPhase: 0, momentumPhase: 0,
        isZoomModifierPressed: false, isShiftPressed: true
    )
    shiftEngine.enqueue(shiftTick, settings: customSettings, now: 50.0)
    let shiftFrames = shiftEngine.step(dt: dt, settings: customSettings, now: 50.0 + dt)
    check(shiftFrames.count == 1
          && shiftFrames[0].deltaY == 0
          && shiftFrames[0].deltaX > 0
          && shiftFrames[0].consumedShift,
          "Shift + vertical wheel with reverseDirection must scroll positively on X and mark consumedShift")

    // 7. Cancel emits clean phase terminator from both active and momentum states.
    var cancelActive = SmoothScrollEngine()
    cancelActive.enqueue(discreteTick, settings: defaults, now: 60.0)
    _ = cancelActive.step(dt: dt, settings: defaults, now: 60.0 + dt)
    let cancelledActive = cancelActive.cancel()
    check(cancelledActive.count == 1
          && cancelledActive[0].scrollPhase == SmoothScrollEngine.scrollPhaseCancelled
          && cancelActive.isIdle,
          "cancel() from active scroll must emit scrollPhaseCancelled")

    var cancelMomentum = SmoothScrollEngine()
    var mt = 70.0
    cancelMomentum.enqueue(discreteTick, settings: defaults, now: mt)
    for _ in 0..<42 {
        mt += dt
        _ = cancelMomentum.step(dt: dt, settings: defaults, now: mt)
    }
    let cancelledMom = cancelMomentum.cancel()
    check(cancelledMom.count == 1
          && cancelledMom[0].momentumPhase == SmoothScrollEngine.momentumPhaseEnd
          && cancelMomentum.isIdle,
          "cancel() from momentum must emit momentumPhaseEnd")

    // 8. Settings clamping and JSON persistence round-trip.
    let outOfBounds = SmoothScrollSettings(
        speed: 9.0, smoothness: 0.01, reverseDirection: true, horizontalWithShift: false
    )
    if let encoded = SmoothScrollTweak.encodeSettings(outOfBounds),
       let decoded = SmoothScrollTweak.decodeSettings(from: encoded) {
        check(decoded.speed == SmoothScrollSettings.speedRange.upperBound, "Speed must clamp to upper bound")
        check(decoded.smoothness == SmoothScrollSettings.smoothnessRange.lowerBound, "Smoothness must clamp to lower bound")
        check(decoded.reverseDirection == true && decoded.horizontalWithShift == false, "Boolean settings must round-trip")
    } else {
        check(false, "SmoothScrollSettings JSON encode/decode must succeed")
    }
}

@main
struct MacBitsTestRunner {
    @MainActor
    static func main() {
        testLayerPartitioning()
        testLayerScrubMath()
        testThreeFingerRecognizer()
        testWindowRaiserZOrderCheck()
        testOriginAdjacentReordering()
        testQuitAndDeleteParsing()
        testMouseGestureProfileAndMath()
        testMouseGestureStateMachine()
        testSmoothScrollEngine()
        print("MacBits tests: \(passed) passed, \(failures) failed")
        if failures > 0 {
            exit(1)
        }
    }
}
