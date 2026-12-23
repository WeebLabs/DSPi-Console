import Foundation

/// The response the tone filters give an output, from the design in the
/// firmware's `tone_control_spec.md` 3.1 and 3.2 rather than standard shelves.
struct ToneResponse {
    /// One first-order step: corner in Hz, and its share of the filter's dB.
    private struct Step { let hz, weight: Double }

    private static let bassSteps = [Step(hz: 36.5, weight: 0.594), Step(hz: 246.5, weight: 0.544)]
    /// The treble corners sit close enough to the Nyquist limit to need their own fit per rate.
    private static func trebleSteps(_ fs: Double) -> [Step] {
        if fs < 46000 { return [Step(hz: 1654, weight: 0.560), Step(hz: 8969, weight: 0.434)] }
        if fs < 72000 { return [Step(hz: 1627, weight: 0.549), Step(hz: 8913, weight: 0.456)] }
        return [Step(hz: 1611, weight: 0.540), Step(hz: 10038, weight: 0.549)]
    }
    /// The device limits each filter to this when Tilt adds to Bass or Treble.
    static let filterMaxDB = 14.0

    let bassGainDB, trebleGainDB: Double
    let sampleRate: Double

    init(bassDB: Float, trebleDB: Float, tiltDB: Float, sampleRate: Double) {
        bassGainDB = min(Double(bassDB - tiltDB), Self.filterMaxDB)
        trebleGainDB = min(Double(trebleDB + tiltDB), Self.filterMaxDB)
        self.sampleRate = sampleRate > 0 ? sampleRate : 48000
    }

    /// The level the device takes off so that the loudest frequency sits at 0 dB.
    var levelDB: Double { min(0, -max(bassGainDB, trebleGainDB)) }

    func db(at hz: Double) -> Double {
        let w = pow(tan(.pi * hz / sampleRate), 2)
        var power = 1.0
        for step in Self.bassSteps {
            let (t, r) = squares(step, bassGainDB)
            power *= (w + t * r) / (w + t / r)
        }
        for step in Self.trebleSteps(sampleRate) {
            let (t, r) = squares(step, trebleGainDB)
            power *= (1 + w * r / t) / (1 + w / (r * t))
        }
        return 10 * log10(power) + levelDB
    }

    /// The squares of t and r in the spec's step formula.
    private func squares(_ step: Step, _ gainDB: Double) -> (t: Double, r: Double) {
        (pow(tan(.pi * step.hz / sampleRate), 2), pow(10, gainDB * step.weight / 20))
    }
}
