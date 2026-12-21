import Foundation

// Research/predictor_sim.py mirrors the filter in this file. Change both together.

/// One head-position measurement from the camera.
///
/// Coordinates are in metres, in the plane of the screen, from the user's point of view:
/// `x` is positive toward the user's right, `y` is positive up. `time` is the capture time on
/// the host clock (the same clock as `CACurrentMediaTime()` and `CADisplayLink`).
struct HeadSample: Sendable, Equatable {
    var time: TimeInterval
    var x: Double
    var y: Double
}

/// Filters one axis of head motion.
///
/// 1. A slow baseline (time constant `baselineTau`) is subtracted, so leaning, drifting forward on
///    the belt or standing a little off-centre is ignored and only the step-by-step bounce remains.
/// 2. An alpha-beta filter smooths the result and estimates velocity. Once the step rhythm is
///    known, its prediction step uses a harmonic-oscillator model instead of constant velocity.
///    That matters a lot: in simulation at 168 steps/min with a 20 fps camera, the
///    constant-velocity filter lags so badly that it is worse than no compensation at all,
///    while the oscillator version cancels about 90% of the bounce.
struct AxisFilter: Sendable {
    private(set) var baseline: Double?
    private(set) var position: Double = 0   // metres, bounce only
    private(set) var velocity: Double = 0   // metres per second

    /// - Parameter omega: angular frequency of this axis's oscillation, if known.
    mutating func update(_ measurement: Double, dt: Double, alpha: Double, baselineTau: Double, omega: Double?) {
        let previousBase = baseline ?? measurement
        let base = previousBase + (measurement - previousBase) * (1 - exp(-dt / baselineTau))
        baseline = base

        let bounce = measurement - base
        // Critically damped alpha-beta gain relation.
        let beta = alpha * alpha / (2 - alpha)

        let predictedPosition: Double
        let predictedVelocity: Double
        if let w = omega {
            let c = cos(w * dt), s = sin(w * dt)
            predictedPosition = position * c + velocity / w * s
            predictedVelocity = -position * w * s + velocity * c
        } else {
            predictedPosition = position + velocity * dt
            predictedVelocity = velocity
        }

        let residual = bounce - predictedPosition
        position = predictedPosition + alpha * residual
        velocity = predictedVelocity + beta * residual / dt
    }
}

/// Estimates step rhythm from upward zero-crossings of the vertical bounce.
///
/// Running and walking make the head bounce once per step, so the time between upward crossings
/// is the step period. Crossings are interpolated between camera frames, which matters at
/// 15–30 fps where a frame is a large fraction of a step.
///
/// Camera noise also crosses zero, at random intervals. A rhythm only counts as locked after
/// several crossings in a row agree on the period, so noise while standing still doesn't lock.
struct RhythmEstimator: Sendable {
    /// Seconds per step (one vertical bounce).
    private(set) var period: Double?
    private(set) var lastCrossing: TimeInterval?
    /// Smoothed peak-to-peak vertical bounce, metres.
    private(set) var peakToPeak: Double = 0

    private var previousTime: TimeInterval?
    private var previousValue: Double = 0
    private var armed = false
    private var high = 0.0
    private var low = 0.0
    /// Crossings in a row whose period agreed with the estimate (with some forgiveness).
    private(set) var consistentSteps = 0

    /// The signal must dip this far below zero before an upward crossing counts (hysteresis
    /// against camera noise while standing still).
    static let armThreshold = 0.004
    /// 67–240 steps per minute.
    static let validPeriods: ClosedRange<Double> = 0.25...0.9
    /// Rhythm is considered lost this long after the last crossing.
    static let staleAfter: TimeInterval = 2
    /// A new period agrees with the estimate if within this fraction of it.
    static let periodTolerance = 0.2
    /// Agreeing periods needed before the rhythm counts as locked.
    static let stepsToLock = 2
    /// Cap on the agreement count, so one odd step during a long walk doesn't drop the lock
    /// but a few in a row do.
    static let maxConsistentSteps = 6
    /// Compensation fades in as the measured peak-to-peak bounce grows from `gateStart` to
    /// `gateFull` (metres). Standing-still jitter is a few millimetres; walking is 2–6 cm.
    static let gateStart = 0.008
    static let gateFull = 0.015

    mutating func update(value: Double, time: TimeInterval) {
        high = max(high, value)
        low = min(low, value)
        if value < -Self.armThreshold { armed = true }

        if let prevTime = previousTime, armed, previousValue < 0, value >= 0 {
            let fraction = -previousValue / (value - previousValue)
            let crossing = prevTime + (time - prevTime) * fraction

            if let last = lastCrossing {
                let p = crossing - last
                if Self.validPeriods.contains(p) {
                    if let current = period, abs(p - current) <= Self.periodTolerance * current {
                        period = 0.7 * current + 0.3 * p
                        consistentSteps = min(consistentSteps + 1, Self.maxConsistentSteps)
                    } else {
                        consistentSteps = max(consistentSteps - 1, 0)
                        // Start over from this period once the old one has lost all support.
                        if consistentSteps == 0 { period = p }
                    }
                } else {
                    consistentSteps = max(consistentSteps - 1, 0)
                }
            }
            lastCrossing = crossing
            armed = false

            let swing = high - low
            peakToPeak = peakToPeak == 0 ? swing : 0.7 * peakToPeak + 0.3 * swing
            high = 0
            low = 0
        }
        previousTime = time
        previousValue = value
    }

    /// Radians per second of the vertical bounce, or nil if there is no current rhythm.
    func angularFrequency(at time: TimeInterval) -> Double? {
        guard let period, consistentSteps >= Self.stepsToLock,
              let lastCrossing, time - lastCrossing < Self.staleAfter else { return nil }
        return 2 * .pi / period
    }

    /// 0...1: how much of the predicted bounce to apply, from the size of the measured bounce.
    var compensationGate: Double {
        min(max((peakToPeak - Self.gateStart) / (Self.gateFull - Self.gateStart), 0), 1)
    }

    func stepsPerMinute(at time: TimeInterval) -> Double? {
        guard let w = angularFrequency(at: time) else { return nil }
        return 60 * w / (2 * .pi)
    }
}

/// Turns noisy, delayed camera samples into a prediction of where the head is *right now*
/// (or at any moment slightly in the future, such as when the next frame hits the screen).
struct HeadMotionModel: Sendable {
    /// Average adult distance between eye centres, used to convert camera pixels to metres.
    static let interpupillaryDistance = 0.063
    static let baselineTau = 1.5
    /// A gap longer than this (face lost) restarts the filters.
    static let maxGap: TimeInterval = 0.5
    /// Don't extrapolate further than this past the last sample.
    static let maxPredictionAge: TimeInterval = 0.4
    /// Without a rhythm lock, linear extrapolation is capped at this horizon.
    static let maxLinearHorizon: TimeInterval = 0.12

    private(set) var x = AxisFilter()
    private(set) var y = AxisFilter()
    private(set) var rhythm = RhythmEstimator()
    private(set) var lastSampleTime: TimeInterval?

    mutating func reset() { self = HeadMotionModel() }

    /// - Parameter smoothing: 0 (raw, most responsive) to 0.95 (heavily smoothed).
    mutating func ingest(_ sample: HeadSample, smoothing: Double) {
        if let last = lastSampleTime {
            if sample.time <= last { return }
            if sample.time - last > Self.maxGap { reset() }
        }
        let dt = lastSampleTime.map { sample.time - $0 } ?? (1.0 / 30)
        let alpha = 1 - 0.8 * min(max(smoothing, 0), 0.95)

        // Vertical bounce repeats every step; side-to-side sway every stride (two steps).
        let w = rhythm.angularFrequency(at: sample.time)
        x.update(sample.x, dt: dt, alpha: alpha, baselineTau: Self.baselineTau, omega: w.map { $0 / 2 })
        y.update(sample.y, dt: dt, alpha: alpha, baselineTau: Self.baselineTau, omega: w)
        rhythm.update(value: y.position, time: sample.time)
        lastSampleTime = sample.time
    }

    /// Predicted head bounce (metres) at `time`, or nil when compensation should be off.
    ///
    /// With a rhythm lock the motion is modelled as a sine at the step frequency, so the state
    /// can be rolled forward exactly: x(t+h) = x·cos(ωh) + (v/ω)·sin(ωh). Side-to-side sway
    /// repeats once per stride (two steps), so the horizontal axis uses ω/2.
    func predictedDisplacement(at time: TimeInterval, useRhythm: Bool) -> SIMD2<Double>? {
        guard let last = lastSampleTime else { return nil }
        let h = time - last
        guard h > -0.05, h < Self.maxPredictionAge else { return nil }

        if useRhythm {
            // Until the rhythm locks (about two steps), don't compensate: following delayed
            // samples without a motion model moves the page out of phase with the head,
            // which is worse than leaving it still.
            guard let w = rhythm.angularFrequency(at: last) else { return nil }
            let gate = rhythm.compensationGate
            return SIMD2(Self.roll(x, by: h, omega: w / 2), Self.roll(y, by: h, omega: w)) * gate
        }
        // Rhythm prediction off: simple extrapolation, for comparison while tuning.
        let hh = min(h, Self.maxLinearHorizon)
        return SIMD2(x.position + x.velocity * hh, y.position + y.velocity * hh)
    }

    private static func roll(_ axis: AxisFilter, by h: Double, omega w: Double) -> Double {
        axis.position * cos(w * h) + axis.velocity / w * sin(w * h)
    }
}
