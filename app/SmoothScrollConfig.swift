import CoreGraphics
import Foundation

/// User-configurable parameters for mouse wheel smooth scrolling.
struct SmoothScrollSettings: Equatable, Codable, Sendable {
    /// Multiplier on scroll distance per wheel notch (`0.4...2.5`, default `1.0`).
    var speed: Double
    /// Controls glide duration and ease-in softness (`0.3...2.0`, default `1.0`).
    var smoothness: Double
    /// Reverses mouse wheel scroll direction independently of macOS trackpad settings.
    var reverseDirection: Bool
    /// Converts Shift + vertical wheel into smooth horizontal scrolling.
    var horizontalWithShift: Bool

    static let speedRange: ClosedRange<Double> = 0.4...2.5
    static let smoothnessRange: ClosedRange<Double> = 0.3...2.0

    static let `default` = SmoothScrollSettings(
        speed: 1.0,
        smoothness: 1.0,
        reverseDirection: false,
        horizontalWithShift: true
    )

    func clamped() -> SmoothScrollSettings {
        SmoothScrollSettings(
            speed: min(max(speed, Self.speedRange.lowerBound), Self.speedRange.upperBound),
            smoothness: min(max(smoothness, Self.smoothnessRange.lowerBound), Self.smoothnessRange.upperBound),
            reverseDirection: reverseDirection,
            horizontalWithShift: horizontalWithShift
        )
    }
}

/// Raw mouse scroll event fields extracted from a `CGEvent` for pure interception and physics processing.
struct SmoothScrollInput: Equatable, Sendable {
    var deltaY: Double
    var deltaX: Double
    var isContinuous: Bool
    var scrollPhase: Int64
    var momentumPhase: Int64
    var isZoomModifierPressed: Bool
    var isShiftPressed: Bool
}

/// A single continuous pixel scroll event emitted by `SmoothScrollEngine` on a display frame.
struct SmoothScrollFrameEvent: Equatable, Sendable {
    var deltaY: Double
    var deltaX: Double
    var scrollPhase: UInt32
    var momentumPhase: UInt32
    /// True when Shift was consumed to map vertical wheel ticks to horizontal scroll.
    var consumedShift: Bool
}

/// Pure, deterministic smooth-scrolling physics and trackpad phase state machine.
///
/// Converts discrete mouse wheel ticks into continuous 120Hz pixel deltas with:
/// - Velocity-smoothed attack (~16ms) and exponential trackpad-like inertia coast
/// - Gentle frequency-based flick acceleration so slow notches stay precise and fast spins glide
/// - Immediate opposite-direction cancellation so reversals feel crisp
/// - Native `CGScrollPhase` and `CGMomentumScrollPhase` transitions for macOS rubber-banding
struct SmoothScrollEngine: Sendable {
    enum PhaseState: Equatable, Sendable {
        case idle
        case active(lastInputTime: Double)
        case momentum
    }

    static let scrollPhaseNone: UInt32 = 0
    static let scrollPhaseBegan: UInt32 = 1
    static let scrollPhaseChanged: UInt32 = 2
    static let scrollPhaseEnded: UInt32 = 4
    static let scrollPhaseCancelled: UInt32 = 8

    static let momentumPhaseNone: UInt32 = 0
    static let momentumPhaseBegin: UInt32 = 1
    static let momentumPhaseContinue: UInt32 = 2
    static let momentumPhaseEnd: UInt32 = 3

    /// Base points scrolled for a single slow mouse wheel notch at `speed == 1.0`.
    static let basePixelsPerNotch: Double = 52.0
    /// Time without physical wheel ticks before transitioning from active scroll to momentum coast.
    /// Long enough (280ms) that slow notched wheel turning stays one continuous trackpad gesture.
    static let activeToMomentumDelay: Double = 0.28
    /// Below these thresholds on both axes, the scroll settles cleanly to rest.
    static let settleRemainingThreshold: Double = 0.15
    static let settleVelocityThreshold: Double = 4.0

    private(set) var phaseState: PhaseState = .idle
    private(set) var remainingY: Double = 0
    private(set) var remainingX: Double = 0
    private(set) var velocityY: Double = 0
    private(set) var velocityX: Double = 0

    private var needsBegan: Bool = false
    private var needsMomentumEndBeforeBegan: Bool = false
    private var lastTickTime: Double?
    private var hasSecondTickInBurst: Bool = false
    private var smoothedTickInterval: Double = 0.25
    private var activeConsumedShift: Bool = false

    var isIdle: Bool {
        phaseState == .idle
    }

    /// Only intercept discrete notched mouse wheel events. Native trackpads, Magic Mouse,
    /// synthetic continuous events, and Command/Control zoom scrolls pass straight through.
    static func shouldIntercept(_ input: SmoothScrollInput) -> Bool {
        guard !input.isContinuous else { return false }
        guard input.scrollPhase == 0 && input.momentumPhase == 0 else { return false }
        guard !input.isZoomModifierPressed else { return false }
        return input.deltaY != 0 || input.deltaX != 0
    }

    /// Feeds a discrete mouse wheel tick into the physics integrator.
    mutating func enqueue(
        _ input: SmoothScrollInput,
        settings: SmoothScrollSettings,
        now: Double
    ) {
        let clamped = settings.clamped()
        var rawY = input.deltaY
        var rawX = input.deltaX
        var consumedShift = false

        if clamped.horizontalWithShift && input.isShiftPressed && rawX == 0 && rawY != 0 {
            rawX = rawY
            rawY = 0
            consumedShift = true
        }

        if clamped.reverseDirection {
            rawY = -rawY
            rawX = -rawX
        }

        guard rawY != 0 || rawX != 0 else { return }

        // Smooth inter-tick interval for responsive flick acceleration.
        if let prev = lastTickTime {
            let dt = max(0.004, now - prev)
            if dt > 0.30 {
                smoothedTickInterval = 0.25
                hasSecondTickInBurst = false
            } else if !hasSecondTickInBurst {
                smoothedTickInterval = dt
                hasSecondTickInBurst = true
            } else {
                smoothedTickInterval = smoothedTickInterval * 0.55 + dt * 0.45
            }
        } else {
            smoothedTickInterval = 0.25
            hasSecondTickInBurst = false
        }
        lastTickTime = now

        let accel = accelerationMultiplier(forTickInterval: smoothedTickInterval)
        let impulseY = normalizedNotches(rawY) * Self.basePixelsPerNotch * clamped.speed * accel
        let impulseX = normalizedNotches(rawX) * Self.basePixelsPerNotch * clamped.speed * accel

        // Cancel opposing inertia immediately when the user reverses scroll direction.
        if impulseY != 0 {
            if (remainingY != 0 && remainingY.sign != impulseY.sign)
                || (velocityY != 0 && velocityY.sign != impulseY.sign) {
                remainingY = 0
                velocityY = 0
            }
            remainingY += impulseY
        }

        if impulseX != 0 {
            if (remainingX != 0 && remainingX.sign != impulseX.sign)
                || (velocityX != 0 && velocityX.sign != impulseX.sign) {
                remainingX = 0
                velocityX = 0
            }
            remainingX += impulseX
        }

        activeConsumedShift = consumedShift

        switch phaseState {
        case .idle:
            phaseState = .active(lastInputTime: now)
            needsBegan = true
            needsMomentumEndBeforeBegan = false

        case .active:
            phaseState = .active(lastInputTime: now)

        case .momentum:
            phaseState = .active(lastInputTime: now)
            needsMomentumEndBeforeBegan = true
            needsBegan = true
        }
    }

    /// Advances the physics simulation by `dt` seconds and returns the continuous scroll event(s) to post.
    mutating func step(
        dt rawDT: Double,
        settings: SmoothScrollSettings,
        now: Double
    ) -> [SmoothScrollFrameEvent] {
        guard phaseState != .idle else { return [] }

        let clamped = settings.clamped()
        let dt = min(max(rawDT, 0.001), 0.05)

        // Critically-damped 2nd-order spring (exact analytical step):
        // Smooth C1 ease-in from v=0 (no sharp notch spike), zero overshoot, and continuous
        // blending across slow tactile wheel notches.
        let tau = 0.115 * clamped.smoothness
        let omega = 1.0 / tau
        let decay = exp(-omega * dt)

        let stepY = advanceAxis(
            remaining: &remainingY,
            velocity: &velocityY,
            dt: dt,
            omega: omega,
            decay: decay
        )
        let stepX = advanceAxis(
            remaining: &remainingX,
            velocity: &velocityX,
            dt: dt,
            omega: omega,
            decay: decay
        )

        let settled =
            abs(remainingY) < Self.settleRemainingThreshold
            && abs(remainingX) < Self.settleRemainingThreshold
            && abs(velocityY) < Self.settleVelocityThreshold
            && abs(velocityX) < Self.settleVelocityThreshold

        var events: [SmoothScrollFrameEvent] = []

        if needsMomentumEndBeforeBegan {
            events.append(SmoothScrollFrameEvent(
                deltaY: 0,
                deltaX: 0,
                scrollPhase: Self.scrollPhaseNone,
                momentumPhase: Self.momentumPhaseEnd,
                consumedShift: activeConsumedShift
            ))
            needsMomentumEndBeforeBegan = false
        }

        if settled {
            // Flush any tiny remaining sub-pixel delta on the final motion frame before ending the phase.
            let finalY = stepY + remainingY
            let finalX = stepX + remainingX
            remainingY = 0
            remainingX = 0
            velocityY = 0
            velocityX = 0

            switch phaseState {
            case .idle:
                break
            case .active:
                if abs(finalY) > 0.01 || abs(finalX) > 0.01 {
                    let phase = needsBegan ? Self.scrollPhaseBegan : Self.scrollPhaseChanged
                    needsBegan = false
                    events.append(SmoothScrollFrameEvent(
                        deltaY: finalY,
                        deltaX: finalX,
                        scrollPhase: phase,
                        momentumPhase: Self.momentumPhaseNone,
                        consumedShift: activeConsumedShift
                    ))
                }
                if !needsBegan {
                    events.append(SmoothScrollFrameEvent(
                        deltaY: 0,
                        deltaX: 0,
                        scrollPhase: Self.scrollPhaseEnded,
                        momentumPhase: Self.momentumPhaseNone,
                        consumedShift: activeConsumedShift
                    ))
                }
            case .momentum:
                if abs(finalY) > 0.01 || abs(finalX) > 0.01 {
                    events.append(SmoothScrollFrameEvent(
                        deltaY: finalY,
                        deltaX: finalX,
                        scrollPhase: Self.scrollPhaseNone,
                        momentumPhase: Self.momentumPhaseContinue,
                        consumedShift: activeConsumedShift
                    ))
                }
                events.append(SmoothScrollFrameEvent(
                    deltaY: 0,
                    deltaX: 0,
                    scrollPhase: Self.scrollPhaseNone,
                    momentumPhase: Self.momentumPhaseEnd,
                    consumedShift: activeConsumedShift
                ))
            }

            phaseState = .idle
            needsBegan = false
            activeConsumedShift = false
            return events
        }

        switch phaseState {
        case .idle:
            break

        case .active(let lastInputTime):
            let momentumDelay = max(Self.activeToMomentumDelay, 2.2 * tau)
            if needsBegan {
                needsBegan = false
                events.append(SmoothScrollFrameEvent(
                    deltaY: stepY,
                    deltaX: stepX,
                    scrollPhase: Self.scrollPhaseBegan,
                    momentumPhase: Self.momentumPhaseNone,
                    consumedShift: activeConsumedShift
                ))
            } else if now - lastInputTime >= momentumDelay {
                phaseState = .momentum
                events.append(SmoothScrollFrameEvent(
                    deltaY: 0,
                    deltaX: 0,
                    scrollPhase: Self.scrollPhaseEnded,
                    momentumPhase: Self.momentumPhaseNone,
                    consumedShift: activeConsumedShift
                ))
                events.append(SmoothScrollFrameEvent(
                    deltaY: stepY,
                    deltaX: stepX,
                    scrollPhase: Self.scrollPhaseNone,
                    momentumPhase: Self.momentumPhaseBegin,
                    consumedShift: activeConsumedShift
                ))
            } else {
                events.append(SmoothScrollFrameEvent(
                    deltaY: stepY,
                    deltaX: stepX,
                    scrollPhase: Self.scrollPhaseChanged,
                    momentumPhase: Self.momentumPhaseNone,
                    consumedShift: activeConsumedShift
                ))
            }

        case .momentum:
            events.append(SmoothScrollFrameEvent(
                deltaY: stepY,
                deltaX: stepX,
                scrollPhase: Self.scrollPhaseNone,
                momentumPhase: Self.momentumPhaseContinue,
                consumedShift: activeConsumedShift
            ))
        }

        return events
    }

    /// Cancels any active scroll or momentum coast cleanly, emitting the proper phase terminator.
    mutating func cancel() -> [SmoothScrollFrameEvent] {
        var events: [SmoothScrollFrameEvent] = []
        switch phaseState {
        case .idle:
            break
        case .active:
            if !needsBegan {
                events.append(SmoothScrollFrameEvent(
                    deltaY: 0,
                    deltaX: 0,
                    scrollPhase: Self.scrollPhaseCancelled,
                    momentumPhase: Self.momentumPhaseNone,
                    consumedShift: activeConsumedShift
                ))
            }
        case .momentum:
            events.append(SmoothScrollFrameEvent(
                deltaY: 0,
                deltaX: 0,
                scrollPhase: Self.scrollPhaseNone,
                momentumPhase: Self.momentumPhaseEnd,
                consumedShift: activeConsumedShift
            ))
        }

        phaseState = .idle
        remainingY = 0
        remainingX = 0
        velocityY = 0
        velocityX = 0
        needsBegan = false
        needsMomentumEndBeforeBegan = false
        lastTickTime = nil
        hasSecondTickInBurst = false
        smoothedTickInterval = 0.25
        activeConsumedShift = false
        return events
    }

    private func normalizedNotches(_ rawDelta: Double) -> Double {
        let magnitude = abs(rawDelta)
        // macOS HID already scales deltaAxis above 1 on fast spins; compress extra notches
        // so our own smooth acceleration curve stays predictable across different mice.
        let normalized = magnitude <= 1.0 ? magnitude : (1.0 + min(magnitude - 1.0, 8.0) * 0.45)
        return rawDelta < 0 ? -normalized : normalized
    }

    private func accelerationMultiplier(forTickInterval interval: Double) -> Double {
        // Slow ticks (>= 160ms apart): 1.0x precision. Fast spins (~20ms apart): up to 2.6x glide.
        let slowInterval = 0.16
        let fastInterval = 0.02
        guard interval < slowInterval else { return 1.0 }
        let t = min(max((slowInterval - interval) / (slowInterval - fastInterval), 0.0), 1.0)
        return 1.0 + (t * t) * 1.6
    }

    private func advanceAxis(
        remaining: inout Double,
        velocity: inout Double,
        dt: Double,
        omega: Double,
        decay: Double
    ) -> Double {
        if remaining == 0 && velocity == 0 {
            return 0
        }
        let r0 = remaining
        let v0 = velocity
        let b = r0 * omega - v0
        let rNext = (r0 + b * dt) * decay
        let vNext = (v0 + omega * b * dt) * decay

        // Guard against any sign flip from numerical rounding.
        if r0 != 0 && rNext != 0 && rNext.sign != r0.sign {
            remaining = 0
            velocity = 0
            return r0
        }

        remaining = rNext
        velocity = vNext
        return r0 - rNext
    }
}
