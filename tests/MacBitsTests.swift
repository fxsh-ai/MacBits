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
    // Side-by-side windows with slight 6px tiled border overlap stay on Layer 0.
    let left = win(1, "Terminal", 0, 25, 720, 875)
    let right = win(2, "Notes", 714, 25, 726, 875)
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
}

private func testLayerSwipeSession() {
    let l0 = WindowLayer(depth: 0, windows: [win(1, "Chrome", 0, 0, 1200, 800)])
    let l1 = WindowLayer(depth: 1, windows: [win(2, "Terminal", 0, 0, 1200, 800)])
    let l2 = WindowLayer(depth: 2, windows: [win(3, "Finder", 0, 0, 1200, 800)])
    let lNew = WindowLayer(depth: 0, windows: [win(99, "Preview", 0, 0, 1200, 800)])
    let display: CGDirectDisplayID = 1

    let session = LayerSwipeSession(sessionTimeout: 4.5)

    // Cancelled swipe must not lock forwardDirection or advance index.
    let cancelPlan = session.planSwipe(direction: .right, liveLayers: [l0, l1, l2], displayID: display, now: 10.0)
    if case .transition(let out, let inc, let idx, _, let returning) = cancelPlan {
        check(out == l0 && inc == l1 && idx == 1 && !returning, "Initial plan should transition L0 -> L1")
    } else {
        check(false, "Expected transition for initial plan")
    }
    check(session.currentIndex == 0 && session.forwardDirection == nil, "Uncommitted plan must not mutate session")

    // Now swipe LEFT first and commit -> locks forwardDirection = .left.
    let leftPlan = session.planSwipe(direction: .left, liveLayers: [l0, l1, l2], displayID: display, now: 10.5)
    if case .transition(let out, let inc, let idx, _, let returning) = leftPlan {
        check(out == l0 && inc == l1 && idx == 1 && !returning, "First committed swipe left should advance L0 -> L1")
        session.commitTransition(toIndex: idx, direction: .left, now: 10.6)
    } else {
        check(false, "Expected transition on first left swipe")
    }

    // Swiping LEFT again advances L1 -> L2.
    let deeperPlan = session.planSwipe(direction: .left, liveLayers: [l1, l0, l2], displayID: display, now: 11.2)
    if case .transition(let out, let inc, let idx, _, let returning) = deeperPlan {
        check(out == l1 && inc == l2 && idx == 2 && !returning, "Second left swipe should advance L1 -> L2")
        session.commitTransition(toIndex: idx, direction: .left, now: 11.3)
    } else {
        check(false, "Expected transition L1 -> L2")
    }

    // Swiping LEFT at bottom hits boundary.
    let boundaryPlan = session.planSwipe(direction: .left, liveLayers: [l2, l1, l0], displayID: display, now: 12.0)
    if case .boundary(let cur, let total) = boundaryPlan {
        check(cur == l2 && total == 3, "Bottom swipe should hit boundary at L2")
    } else {
        check(false, "Expected boundary at bottom of stack")
    }

    // Reversing direction (RIGHT) pulls L1 back to front.
    let backPlan1 = session.planSwipe(direction: .right, liveLayers: [l2, l1, l0], displayID: display, now: 12.5)
    if case .transition(let out, let inc, let idx, _, let returning) = backPlan1 {
        check(out == l2 && inc == l1 && idx == 1 && returning, "Reversing should return L2 -> L1")
        session.commitTransition(toIndex: idx, direction: .right, now: 12.6)
    } else {
        check(false, "Expected returning transition L2 -> L1")
    }

    // Reversing again pulls L0 back and unlocks forwardDirection.
    let backPlan2 = session.planSwipe(direction: .right, liveLayers: [l1, l2, l0], displayID: display, now: 13.0)
    if case .transition(_, let inc, let idx, _, let returning) = backPlan2 {
        check(inc == l0 && idx == 0 && returning, "Second reverse should return to L0")
        session.commitTransition(toIndex: idx, direction: .right, now: 13.1)
    } else {
        check(false, "Expected returning transition to L0")
    }
    check(session.forwardDirection == nil, "Returning to layer 0 should unlock forwardDirection")

    // After timeout expires, session re-anchors on live order so swiping the same direction flips the new front window behind.
    let twoLayersAfterFlip = [l1, l0]
    let freshPlan = session.planSwipe(direction: .left, liveLayers: twoLayersAfterFlip, displayID: display, now: 20.0)
    if case .transition(let out, let inc, let idx, _, _) = freshPlan {
        check(out == l1 && inc == l0 && idx == 1, "Expired session should re-anchor on live front layer")
    } else {
        check(false, "Expected fresh transition after session timeout")
    }

    // Window set changing mid-session resets the session cleanly.
    session.commitTransition(toIndex: 1, direction: .left, now: 20.1)
    let newSetPlan = session.planSwipe(direction: .right, liveLayers: [lNew, l1], displayID: display, now: 20.5)
    if case .transition(let out, let inc, let idx, _, let returning) = newSetPlan {
        check(out == lNew && inc == l1 && idx == 1 && !returning, "Changed window set must reset session to live front")
    } else {
        check(false, "Expected reset transition when window set changes")
    }

    // Committing a flushed fast flick before planning the second swipe must advance L1 -> L2, not re-plan L0 -> L1.
    let rapidSession = LayerSwipeSession(sessionTimeout: 4.5)
    let firstRapid = rapidSession.planSwipe(direction: .left, liveLayers: [l0, l1, l2], displayID: display, now: 30.0)
    if case .transition(_, let inc1, let idx1, _, _) = firstRapid {
        check(inc1 == l1 && idx1 == 1, "First rapid flick should target L1")
        // Simulate flushPendingCommit() running at start of next .began before planSwipe:
        rapidSession.commitTransition(toIndex: idx1, direction: .left, now: 30.05)
    } else {
        check(false, "Expected first rapid transition")
    }
    let secondRapid = rapidSession.planSwipe(direction: .left, liveLayers: [l1, l0, l2], displayID: display, now: 30.06)
    if case .transition(let out2, let inc2, let idx2, _, let returning2) = secondRapid {
        check(out2 == l1 && inc2 == l2 && idx2 == 2 && !returning2, "Second rapid flick after flush should advance L1 -> L2")
    } else {
        check(false, "Expected second rapid transition L1 -> L2")
    }

    // Single layer is unavailable.
    check(
        session.planSwipe(direction: .right, liveLayers: [l0], displayID: display, now: 21.0) == .unavailable,
        "Single layer must return unavailable"
    )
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

    check(events.count >= 3, "Expected began, changed, and ended events; got \(events.count)")
    if case .began(let dir, _) = events.first {
        check(dir == .right, "Expected initial direction .right")
    } else {
        check(false, "First event must be .began")
    }
    if case .ended(let dx, let vx) = events.last {
        check(dx > 0.20 && vx > 0.5, "Expected positive delta and velocity on release; got dx=\(dx), vx=\(vx)")
    } else {
        check(false, "Last event must be .ended")
    }

    // 2. Vertical 3-finger Mission Control swipe must never emit began.
    var vertRec = HorizontalThreeFingerRecognizer()
    var vertEvents: [ThreeFingerSwipeEvent] = []
    for i in 0...6 {
        let y = 0.30 + Double(i) * 0.05
        if let e = vertRec.process(touches: threeFingers(0.50, y), timestamp: Double(i) * 0.015) {
            vertEvents.append(e)
        }
    }
    if let e = vertRec.process(touches: [], timestamp: 0.12) { vertEvents.append(e) }
    check(vertEvents.isEmpty, "Vertical 3-finger swipe must be ignored; got \(vertEvents)")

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
        check(dx > 0.10, "Dropping from 3 fingers to 2 mid-swipe should emit .ended")
    } else {
        check(false, "Expected .ended when lifting one finger mid-swipe, got \(String(describing: lifted))")
    }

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

    // 5. MultitouchSupport ABI stride check.
    check(MemoryLayout<MTTouch>.stride == 96, "MTTouch stride must match macOS MultitouchSupport ABI (96 bytes)")
}

@main
struct MacBitsTestRunner {
    static func main() {
        testLayerPartitioning()
        testLayerSwipeSession()
        testThreeFingerRecognizer()
        print("MacBits tests: \(passed) passed, \(failures) failed")
        if failures > 0 {
            exit(1)
        }
    }
}
