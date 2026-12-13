import CoreGraphics
import Foundation

/// Display helper for arbitrary CoreGraphics extra mouse button numbers (`kCGMouseEventButtonNumber >= 2`).
enum MouseButtonFormatter {
    static let minimumExtraButton: Int64 = 2
    static let maximumExtraButton: Int64 = 31

    static func isSupportedExtraButton(_ buttonNumber: Int64) -> Bool {
        buttonNumber >= minimumExtraButton && buttonNumber <= maximumExtraButton
    }

    static func title(for buttonNumber: Int64) -> String {
        "Button \(buttonNumber + 1)"
    }

    static func subtitle(for buttonNumber: Int64) -> String {
        switch buttonNumber {
        case 2: return "Middle click"
        case 3: return "Side back"
        case 4: return "Side forward"
        default: return "Extra button"
        }
    }
}

/// Action triggered on a quick click (press and release without crossing the drag threshold).
enum MouseClickAction: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case passThrough
    case layerSwipeNext
    case layerSwipePrevious
    case missionControl
    case appExpose
    case showDesktop
    case switchSpaceLeft
    case switchSpaceRight
    case browserBack
    case browserForward
    case disabled

    var id: String { rawValue }

    var title: String {
        switch self {
        case .passThrough: return "Default Click"
        case .layerSwipeNext: return "Layer Swipe (Next)"
        case .layerSwipePrevious: return "Layer Swipe (Previous)"
        case .missionControl: return "Mission Control"
        case .appExpose: return "App Exposé"
        case .showDesktop: return "Show Desktop"
        case .switchSpaceLeft: return "Switch Space Left"
        case .switchSpaceRight: return "Switch Space Right"
        case .browserBack: return "Navigate Back"
        case .browserForward: return "Navigate Forward"
        case .disabled: return "Disabled"
        }
    }

    var usesLayerSwipe: Bool {
        self == .layerSwipeNext || self == .layerSwipePrevious
    }
}

/// Action triggered when holding a mouse button and dragging past the threshold.
enum MouseDragAction: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case trackpadFourFinger
    case layerScrub
    case spacesHorizontal
    case missionControlExpose
    case none

    var id: String { rawValue }

    var title: String {
        switch self {
        case .trackpadFourFinger: return "4-Finger Gestures (Spaces, Mission Control, Exposé)"
        case .layerScrub: return "Layer Scrub (Live 3-Finger Swipe)"
        case .spacesHorizontal: return "Switch Spaces (Left / Right)"
        case .missionControlExpose: return "Mission Control & App Exposé (Up / Down)"
        case .none: return "None (Click Only)"
        }
    }

    var usesLayerSwipe: Bool {
        self == .layerScrub
    }
}

struct MouseButtonBinding: Identifiable, Equatable, Codable, Sendable {
    var id: UUID
    var buttonNumber: Int64
    var click: MouseClickAction
    var drag: MouseDragAction

    init(
        id: UUID = UUID(),
        buttonNumber: Int64,
        click: MouseClickAction,
        drag: MouseDragAction
    ) {
        self.id = id
        self.buttonNumber = buttonNumber
        self.click = click
        self.drag = drag
    }

    /// Buttons set to Default Click + None pass directly through the event tap untouched.
    var needsInterception: Bool {
        click != .passThrough || drag != .none
    }

    var shouldPrewarmLayerSwipe: Bool {
        click.usesLayerSwipe || drag.usesLayerSwipe
    }
}

struct MouseGestureProfile: Equatable, Codable, Sendable {
    var bindings: [MouseButtonBinding]
    var naturalHorizontalSwipe: Bool

    static let defaultMiddleID = UUID(uuidString: "00000000-0000-4000-8000-000000000002")!
    static let defaultBackID = UUID(uuidString: "00000000-0000-4000-8000-000000000003")!
    static let defaultForwardID = UUID(uuidString: "00000000-0000-4000-8000-000000000004")!

    static let defaultProfile = MouseGestureProfile(
        bindings: [
            MouseButtonBinding(
                id: defaultMiddleID,
                buttonNumber: 2,
                click: .passThrough,
                drag: .trackpadFourFinger
            ),
            MouseButtonBinding(
                id: defaultBackID,
                buttonNumber: 3,
                click: .layerSwipeNext,
                drag: .layerScrub
            ),
            MouseButtonBinding(
                id: defaultForwardID,
                buttonNumber: 4,
                click: .passThrough,
                drag: .none
            ),
        ],
        naturalHorizontalSwipe: true
    )

    func binding(for buttonNumber: Int64) -> MouseButtonBinding? {
        bindings.first { $0.buttonNumber == buttonNumber }
    }

    func isEquivalentToDefault() -> Bool {
        guard naturalHorizontalSwipe == Self.defaultProfile.naturalHorizontalSwipe,
              bindings.count == Self.defaultProfile.bindings.count
        else {
            return false
        }
        return zip(bindings, Self.defaultProfile.bindings).allSatisfy { lhs, rhs in
            lhs.buttonNumber == rhs.buttonNumber
                && lhs.click == rhs.click
                && lhs.drag == rhs.drag
        }
    }

    /// Reassigns `bindingID` to `newButtonNumber`. If another row already owns `newButtonNumber`,
    /// their button numbers swap so no rules are lost and each hardware button stays unique.
    mutating func rebind(id bindingID: UUID, to buttonNumber: Int64) {
        guard MouseButtonFormatter.isSupportedExtraButton(buttonNumber),
              let targetIndex = bindings.firstIndex(where: { $0.id == bindingID })
        else {
            return
        }
        let previousButton = bindings[targetIndex].buttonNumber
        if previousButton == buttonNumber { return }

        if let conflictIndex = bindings.firstIndex(where: { $0.buttonNumber == buttonNumber }) {
            bindings[conflictIndex].buttonNumber = previousButton
        }
        bindings[targetIndex].buttonNumber = buttonNumber
    }

    /// Returns the existing binding ID for `buttonNumber`, or appends a new binding and returns its ID.
    @discardableResult
    mutating func addOrFindBinding(for buttonNumber: Int64) -> UUID? {
        guard MouseButtonFormatter.isSupportedExtraButton(buttonNumber) else { return nil }
        if let existing = bindings.first(where: { $0.buttonNumber == buttonNumber }) {
            return existing.id
        }
        let added = MouseButtonBinding(
            buttonNumber: buttonNumber,
            click: .passThrough,
            drag: .none
        )
        bindings.append(added)
        return added.id
    }

    mutating func removeBinding(id bindingID: UUID) {
        guard bindings.count > 1 else { return }
        bindings.removeAll { $0.id == bindingID }
    }
}

enum DockSwipeAxis: Int64, Equatable, Sendable {
    case horizontal = 1
    case vertical = 2
}

/// Pure math for converting raw mouse deltas into native macOS DockSwipe deltas.
enum DockSwipeMath {
    /// Computes the horizontal progress scale so mouse dragging matches 1:1 trackpad Space pace.
    static func horizontalScale(screenWidth: CGFloat, spaceCount: Int) -> Double {
        let width = max(320.0, Double(screenWidth))
        let spaces = max(1, spaceCount)
        let originOffsetForOneSpace = spaces <= 1 ? 2.0 : 1.0 + (1.0 / Double(spaces - 1))
        let spaceSeparatorWidth = 63.0
        return originOffsetForOneSpace / (width + spaceSeparatorWidth)
    }

    /// Computes vertical progress scale for smooth, trackpad-paced Mission Control / App Exposé scrubbing.
    static func verticalScale(screenHeight: CGFloat) -> Double {
        let height = max(320.0, Double(screenHeight))
        return 1.15 / height
    }

    /// Converts raw Quartz mouse delta (`+X` right, `+Y` down) into DockSwipe delta in macOS's
    /// natural (`invertedFromDevice == true`) convention:
    /// - Horizontal natural: drag left (`deltaX < 0`) -> positive delta (shifts right space in).
    /// - Horizontal non-natural: drag right (`deltaX > 0`) -> positive delta.
    /// - Vertical (always natural): drag up (`deltaY < 0`) -> negative pre-flip delta -> Mission Control;
    ///   drag down (`deltaY > 0`) -> positive pre-flip delta -> App Exposé.
    static func dockSwipeDelta(
        axis: DockSwipeAxis,
        deltaX: CGFloat,
        deltaY: CGFloat,
        screenSize: CGSize,
        spaceCount: Int,
        naturalHorizontal: Bool
    ) -> Double {
        switch axis {
        case .horizontal:
            let scale = horizontalScale(screenWidth: screenSize.width, spaceCount: spaceCount)
            let signedX = naturalHorizontal ? -Double(deltaX) : Double(deltaX)
            return signedX * scale
        case .vertical:
            let scale = verticalScale(screenHeight: screenSize.height)
            return Double(deltaY) * scale
        }
    }

    /// Determines whether a finished DockSwipe should cancel (snap back) because the user
    /// intentionally pulled back meaningfully from their furthest drag point before releasing.
    /// Small physical mouse-button release recoil (< `minPullbackToCancel`) does not cancel.
    static func shouldCancelOnRelease(
        accumPrimary: CGFloat,
        peakPrimary: CGFloat,
        minCommitDistance: CGFloat = 12.0,
        minPullbackToCancel: CGFloat = 24.0
    ) -> Bool {
        guard abs(accumPrimary) >= minCommitDistance else { return true }
        guard (accumPrimary > 0) == (peakPrimary > 0) else { return true }
        let pullback = abs(peakPrimary) - abs(accumPrimary)
        return pullback >= minPullbackToCancel
    }
}

enum MouseGestureOutput: Equatable, Sendable {
    case prewarmLayerSwipe
    case cancelLayerPrewarm
    case performClick(buttonNumber: Int64, action: MouseClickAction)
    case dockSwipeBegan(axis: DockSwipeAxis, deltaX: CGFloat, deltaY: CGFloat)
    case dockSwipeChanged(axis: DockSwipeAxis, deltaX: CGFloat, deltaY: CGFloat)
    case dockSwipeEnded(axis: DockSwipeAxis, cancelled: Bool)
    case layerScrubBegan(direction: SwipeDirection)
    case layerScrubChanged(translationX: CGFloat, velocityX: CGFloat)
    case layerScrubEnded(translationX: CGFloat, velocityX: CGFloat)
    case layerScrubCancelled
}

struct MouseEventDecision: Equatable, Sendable {
    let consumeEvent: Bool
    let outputs: [MouseGestureOutput]
}

/// Pure, deterministic state machine mapping extra mouse button down/move/up events to click actions,
/// continuous 4-finger DockSwipe gestures, and live MacBits layer scrubbing.
struct MouseGestureStateMachine {
    private enum Phase {
        case idle
        case pending(
            buttonNumber: Int64,
            binding: MouseButtonBinding,
            accumX: CGFloat,
            accumY: CGFloat,
            downTimestamp: Double
        )
        case dockSwiping(
            buttonNumber: Int64,
            axis: DockSwipeAxis,
            accumPrimary: CGFloat,
            peakPrimary: CGFloat
        )
        case layerScrubbing(
            buttonNumber: Int64,
            direction: SwipeDirection,
            translationX: CGFloat,
            lastTimestamp: Double,
            smoothedVelocityX: CGFloat,
            reversalAccumX: CGFloat
        )
    }

    private var phase: Phase = .idle

    let dragThresholdPoints: CGFloat
    let clickDisabledDragThresholdPoints: CGFloat
    let layerScrubGain: CGFloat

    init(
        dragThresholdPoints: CGFloat = 8.0,
        clickDisabledDragThresholdPoints: CGFloat = 3.0,
        layerScrubGain: CGFloat = 0.72
    ) {
        self.dragThresholdPoints = dragThresholdPoints
        self.clickDisabledDragThresholdPoints = clickDisabledDragThresholdPoints
        self.layerScrubGain = layerScrubGain
    }

    var isActive: Bool {
        if case .idle = phase { return false }
        return true
    }

    mutating func handleMouseDown(
        buttonNumber: Int64,
        profile: MouseGestureProfile,
        timestamp: Double
    ) -> MouseEventDecision {
        guard MouseButtonFormatter.isSupportedExtraButton(buttonNumber),
              let binding = profile.binding(for: buttonNumber),
              binding.needsInterception
        else {
            return MouseEventDecision(consumeEvent: false, outputs: [])
        }

        // Ignore secondary extra-button presses while another gesture button is already held.
        guard case .idle = phase else {
            return MouseEventDecision(consumeEvent: true, outputs: [])
        }

        phase = .pending(
            buttonNumber: buttonNumber,
            binding: binding,
            accumX: 0,
            accumY: 0,
            downTimestamp: timestamp
        )

        var outputs: [MouseGestureOutput] = []
        if binding.shouldPrewarmLayerSwipe {
            outputs.append(.prewarmLayerSwipe)
        }
        return MouseEventDecision(consumeEvent: true, outputs: outputs)
    }

    mutating func handleMouseMoved(
        deltaX: CGFloat,
        deltaY: CGFloat,
        timestamp: Double
    ) -> MouseEventDecision {
        switch phase {
        case .idle:
            return MouseEventDecision(consumeEvent: false, outputs: [])

        case .pending(let buttonNumber, let binding, let accumX, let accumY, let downTimestamp):
            let nextX = accumX + deltaX
            let nextY = accumY + deltaY
            let absX = abs(nextX)
            let absY = abs(nextY)
            let dist = hypot(absX, absY)
            let effectiveThreshold = (binding.click == .disabled)
                ? clickDisabledDragThresholdPoints
                : dragThresholdPoints

            switch binding.drag {
            case .none:
                phase = .pending(
                    buttonNumber: buttonNumber,
                    binding: binding,
                    accumX: nextX,
                    accumY: nextY,
                    downTimestamp: downTimestamp
                )
                return MouseEventDecision(consumeEvent: false, outputs: [])

            case .trackpadFourFinger:
                guard dist >= effectiveThreshold else {
                    phase = .pending(
                        buttonNumber: buttonNumber,
                        binding: binding,
                        accumX: nextX,
                        accumY: nextY,
                        downTimestamp: downTimestamp
                    )
                    return MouseEventDecision(consumeEvent: true, outputs: [])
                }
                let axis: DockSwipeAxis = absX >= absY ? .horizontal : .vertical
                let primary = axis == .horizontal ? nextX : nextY
                phase = .dockSwiping(
                    buttonNumber: buttonNumber,
                    axis: axis,
                    accumPrimary: primary,
                    peakPrimary: primary
                )
                var outputs: [MouseGestureOutput] = []
                if binding.shouldPrewarmLayerSwipe {
                    outputs.append(.cancelLayerPrewarm)
                }
                outputs.append(.dockSwipeBegan(axis: axis, deltaX: nextX, deltaY: nextY))
                return MouseEventDecision(consumeEvent: true, outputs: outputs)

            case .spacesHorizontal:
                guard absX >= effectiveThreshold else {
                    phase = .pending(
                        buttonNumber: buttonNumber,
                        binding: binding,
                        accumX: nextX,
                        accumY: nextY,
                        downTimestamp: downTimestamp
                    )
                    return MouseEventDecision(consumeEvent: true, outputs: [])
                }
                phase = .dockSwiping(
                    buttonNumber: buttonNumber,
                    axis: .horizontal,
                    accumPrimary: nextX,
                    peakPrimary: nextX
                )
                var outputs: [MouseGestureOutput] = []
                if binding.shouldPrewarmLayerSwipe {
                    outputs.append(.cancelLayerPrewarm)
                }
                outputs.append(.dockSwipeBegan(axis: .horizontal, deltaX: nextX, deltaY: 0))
                return MouseEventDecision(consumeEvent: true, outputs: outputs)

            case .missionControlExpose:
                guard absY >= effectiveThreshold else {
                    phase = .pending(
                        buttonNumber: buttonNumber,
                        binding: binding,
                        accumX: nextX,
                        accumY: nextY,
                        downTimestamp: downTimestamp
                    )
                    return MouseEventDecision(consumeEvent: true, outputs: [])
                }
                phase = .dockSwiping(
                    buttonNumber: buttonNumber,
                    axis: .vertical,
                    accumPrimary: nextY,
                    peakPrimary: nextY
                )
                var outputs: [MouseGestureOutput] = []
                if binding.shouldPrewarmLayerSwipe {
                    outputs.append(.cancelLayerPrewarm)
                }
                outputs.append(.dockSwipeBegan(axis: .vertical, deltaX: 0, deltaY: nextY))
                return MouseEventDecision(consumeEvent: true, outputs: outputs)

            case .layerScrub:
                guard absX >= effectiveThreshold else {
                    phase = .pending(
                        buttonNumber: buttonNumber,
                        binding: binding,
                        accumX: nextX,
                        accumY: nextY,
                        downTimestamp: downTimestamp
                    )
                    return MouseEventDecision(consumeEvent: true, outputs: [])
                }
                let direction: SwipeDirection = nextX >= 0 ? .right : .left
                // Seed initial velocity from the opening movement so short flicks keep natural momentum.
                let openDt = max(0.016, timestamp - downTimestamp)
                let seedVel = max(-900, min(900, (nextX * layerScrubGain) / CGFloat(openDt)))
                phase = .layerScrubbing(
                    buttonNumber: buttonNumber,
                    direction: direction,
                    translationX: 0,
                    lastTimestamp: timestamp,
                    smoothedVelocityX: seedVel,
                    reversalAccumX: 0
                )
                return MouseEventDecision(
                    consumeEvent: true,
                    outputs: [.layerScrubBegan(direction: direction)]
                )
            }

        case .dockSwiping(let buttonNumber, let axis, let accumPrimary, let peakPrimary):
            let primaryDelta = axis == .horizontal ? deltaX : deltaY
            let nextAccum = accumPrimary + primaryDelta
            let nextPeak: CGFloat
            if (nextAccum >= 0 && peakPrimary >= 0) {
                nextPeak = max(peakPrimary, nextAccum)
            } else if (nextAccum <= 0 && peakPrimary <= 0) {
                nextPeak = min(peakPrimary, nextAccum)
            } else {
                // Crossed back over origin to the opposite side: reset peak to new side.
                nextPeak = nextAccum
            }
            phase = .dockSwiping(
                buttonNumber: buttonNumber,
                axis: axis,
                accumPrimary: nextAccum,
                peakPrimary: nextPeak
            )
            if abs(primaryDelta) <= 0.001 {
                return MouseEventDecision(consumeEvent: true, outputs: [])
            }
            return MouseEventDecision(
                consumeEvent: true,
                outputs: [.dockSwipeChanged(axis: axis, deltaX: deltaX, deltaY: deltaY)]
            )

        case .layerScrubbing(let buttonNumber, let direction, let translationX, let lastTimestamp, let prevVel, let prevReversal):
            let scaledDX = deltaX * layerScrubGain
            let nextTranslation = translationX + scaledDX
            let dt = max(0.004, timestamp - lastTimestamp)
            let instVel = max(-1400, min(1400, scaledDX / CGFloat(dt)))

            // Ignore tiny (< 8pt) opposite-direction recoil when releasing a mouse button so short flicks
            // don't lose momentum or snap back unexpectedly; genuine reversals (>= 8pt) update normally.
            let isOpposingMotion = (prevVel > 40 && scaledDX < 0) || (prevVel < -40 && scaledDX > 0)
            let nextReversal: CGFloat
            let smoothedVel: CGFloat
            if isOpposingMotion {
                nextReversal = prevReversal + abs(scaledDX)
                if nextReversal < 8.0 {
                    smoothedVel = prevVel
                } else {
                    smoothedVel = prevVel * 0.55 + instVel * 0.45
                }
            } else {
                nextReversal = 0
                smoothedVel = prevVel * 0.60 + instVel * 0.40
            }

            phase = .layerScrubbing(
                buttonNumber: buttonNumber,
                direction: direction,
                translationX: nextTranslation,
                lastTimestamp: timestamp,
                smoothedVelocityX: smoothedVel,
                reversalAccumX: nextReversal
            )
            return MouseEventDecision(
                consumeEvent: true,
                outputs: [.layerScrubChanged(translationX: nextTranslation, velocityX: smoothedVel)]
            )
        }
    }

    mutating func handleMouseUp(
        buttonNumber: Int64,
        timestamp: Double
    ) -> MouseEventDecision {
        switch phase {
        case .idle:
            return MouseEventDecision(consumeEvent: false, outputs: [])

        case .pending(let activeButton, let binding, _, _, _):
            guard activeButton == buttonNumber else {
                return MouseEventDecision(consumeEvent: false, outputs: [])
            }
            phase = .idle
            var outputs: [MouseGestureOutput] = []
            if binding.shouldPrewarmLayerSwipe && !binding.click.usesLayerSwipe {
                outputs.append(.cancelLayerPrewarm)
            }
            if binding.click != .disabled {
                outputs.append(.performClick(buttonNumber: buttonNumber, action: binding.click))
            }
            return MouseEventDecision(consumeEvent: true, outputs: outputs)

        case .dockSwiping(let activeButton, let axis, let accumPrimary, let peakPrimary):
            guard activeButton == buttonNumber else {
                return MouseEventDecision(consumeEvent: false, outputs: [])
            }
            phase = .idle
            let cancelled = DockSwipeMath.shouldCancelOnRelease(
                accumPrimary: accumPrimary,
                peakPrimary: peakPrimary
            )
            return MouseEventDecision(
                consumeEvent: true,
                outputs: [.dockSwipeEnded(axis: axis, cancelled: cancelled)]
            )

        case .layerScrubbing(let activeButton, _, let translationX, _, let smoothedVel, _):
            guard activeButton == buttonNumber else {
                return MouseEventDecision(consumeEvent: false, outputs: [])
            }
            phase = .idle
            return MouseEventDecision(
                consumeEvent: true,
                outputs: [.layerScrubEnded(translationX: translationX, velocityX: smoothedVel)]
            )
        }
    }

    mutating func cancel() -> [MouseGestureOutput] {
        switch phase {
        case .idle:
            return []
        case .pending(_, let binding, _, _, _):
            phase = .idle
            return binding.shouldPrewarmLayerSwipe ? [.cancelLayerPrewarm] : []
        case .dockSwiping(_, let axis, _, _):
            phase = .idle
            return [.dockSwipeEnded(axis: axis, cancelled: true)]
        case .layerScrubbing:
            phase = .idle
            return [.layerScrubCancelled]
        }
    }
}
