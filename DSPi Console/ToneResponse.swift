import Foundation

/// Whose curves the tone knobs follow (firmware `TONE_MODE_*`). Each mode ignores the knob it
/// lacks and treats a value past its range as the end of it; see `tone_quad_modes_spec.md` there.
enum ToneMode: Int, CaseIterable {
    case standard, quad33, quad34

    /// As the device's own displays name them.
    var name: String { ["Standard", "Quad 33", "Quad 34"][rawValue] }

    var bassRange: ClosedRange<Float> { self == .quad34 ? -9...9 : -12...12 }
    var tiltRange: ClosedRange<Float> { self == .quad34 ? -3...3 : -12...12 }

    /// The original Quad 34's Bass switch. The value is the switch position, not a level.
    static let bassPositions: [(value: Float, short: String, name: String)] = [
        (-9, "300", "Step 300 Hz"), (-6, "170", "Step 170 Hz"), (-3, "100", "Step 100 Hz"), (0, "Off", "Off"),
        (3, "+3", "Lift +3 dB"), (6, "+6", "Lift +6 dB"), (9, "+9", "Lift +9 dB"),
    ]

    /// The index of the position a Bass value plays, or nil between two of them, where a knob on
    /// the device or another mode can leave it.
    static func bassPosition(_ value: Float) -> Int? {
        let v = value.clamped(to: ToneMode.quad34.bassRange)
        return bassPositions.firstIndex { abs($0.value - v) < 0.05 }
    }

    static func bassName(_ value: Float) -> String {
        if let at = bassPosition(value) { return bassPositions[at].name }
        let above = bassPositions.firstIndex { $0.value > value }!
        return "\(bassPositions[above - 1].name) to \(bassPositions[above].name)"
    }
}

/// The response the tone filters give an output.  This follows `tone_curves()` and `tone_cut_db()`
/// in the firmware's `tone.c`, so the graph includes the filters' own error; see
/// `tone_control_spec.md` 3.2 there.
struct ToneResponse {
    /// One end of the range: its knob's steep shelf and Tilt's gentle one, in a single filter.
    private struct End {
        let shelfHz: Double
        /// Tilt's two steps: corners in Hz, and their shares of the dB.
        let hz, weight: (Double, Double)
        /// The firmware's `tone_blend`: corrections for the roots' product and sum.
        let product, sum: [Double]
    }

    private static let bass = End(
        shelfHz: 105, hz: (36.5, 246.5), weight: (0.594, 0.544),
        product: [-1.1513, 0.2680, 2.2405, -0.5671, 0.1362, 0.4654, 0.0235],
        sum: [-1.0895, 0.9324, 0.9394, -0.0288, 0.1905, 0.2337, -0.5033])

    /// Tilt's treble corners sit close enough to the Nyquist limit to need their own fit per rate.
    private static func treble(_ fs: Double) -> End {
        let (hz, weight) = fs < 46000 ? ((1654.0, 8969.0), (0.560, 0.434))
            : fs < 72000 ? ((1627, 8913), (0.549, 0.456)) : ((1611, 10038), (0.540, 0.549))
        return End(shelfHz: 3500, hz: hz, weight: weight,
                   product: [-0.8826, 0.1623, 2.4518, -0.3320, 0.0548, 0.2788, 0.1214],
                   sum: [-1.0095, 0.9913, 1.0921, -0.1449, 0.1809, 0.2788, -0.5647])
    }

    /// (S² + n1 S + n0) / (S² + d1 S + d0), with S = s / w0 for bass and w0 / s for treble.
    private struct Section {
        let n0, n1, d0, d1, w0: Double
        let isTreble: Bool

        init(_ end: End, knob b: Double, tilt t: Double, isTreble: Bool, fs: Double) {
            func warp(_ hz: Double) -> Double { tan(.pi * hz / fs) }
            func gain(_ db: Double) -> Double { pow(10, db / 40) }
            let w0 = warp(end.shelfHz)
            func corner(_ hz: Double) -> Double { isTreble ? w0 / warp(hz) : warp(hz) / w0 }
            let c = (corner(end.hz.0), corner(end.hz.1)), r = (gain(t * end.weight.0), gain(t * end.weight.1))
            let square = b * b + t * t
            let u = square > 0 ? b * b / square : 0, w = square > 0 ? b * t / square : 0
            func blend(_ m: [Double], _ sign: Double) -> Double {
                let odd = (m[3] + u * m[5]) * b + (m[4] + u * m[6]) * t
                return exp(w * (m[0] + u * m[1] + w * m[2] + sign * odd / 12))
            }
            let product = pow(c.0 * c.1, 1 - u), sum = pow(2.0.squareRoot() / (c.0 + c.1), u)
            n0 = product * gain(b) * r.0 * r.1 * blend(end.product, 1)
            d0 = product / (gain(b) * r.0 * r.1) * blend(end.product, -1)
            n1 = sum * gain(b / 2) * (c.0 * r.0 + c.1 * r.1) * blend(end.sum, 1)
            d1 = sum / gain(b / 2) * (c.0 / r.0 + c.1 / r.1) * blend(end.sum, -1)
            self.w0 = w0
            self.isTreble = isTreble
        }

        /// From the logs of n0, n1, d0 and d1.
        init(logs v: ArraySlice<Double>, end: End, isTreble: Bool, fs: Double) {
            let e = v.map { exp($0) }
            (n0, n1, d0, d1) = (e[0], e[1], e[2], e[3])
            w0 = tan(.pi * end.shelfHz / fs)
            self.isTreble = isTreble
        }

        /// The squared gain at the warped frequency `w`.
        func power(_ w: Double) -> Double {
            let x = pow(isTreble ? w0 / w : w / w0, 2)
            return (pow(n0 - x, 2) + n1 * n1 * x) / (pow(d0 - x, 2) + d1 * d1 * x)
        }
    }

    /// The firmware's `tone_quad_curves()`: `a` and `b` are places in the table, 0 to 6.
    private static func quad(_ table: [Int16], _ a: Double, _ b: Double, _ fs: Double) -> [Section] {
        let i = min(5, Int(a)), j = min(5, Int(b)), u = a - Double(i), v = b - Double(j)
        let logs = (0..<8).map { q -> Double in
            func at(_ i: Int, _ j: Int) -> Double { Double(table[(i * 7 + j) * 8 + q]) }
            let lo = at(i, j) + (at(i, j + 1) - at(i, j)) * v
            let hi = at(i + 1, j) + (at(i + 1, j + 1) - at(i + 1, j)) * v
            return (lo + (hi - lo) * u) / 2048
        }
        return [Section(logs: logs[0..<4], end: bass, isTreble: false, fs: fs),
                Section(logs: logs[4..<8], end: treble(fs), isTreble: true, fs: fs)]
    }

    private let sections: [Section]
    private let sampleRate: Double
    /// The level the device takes off so that the loudest frequency sits at 0 dB.
    let levelDB: Double

    init(mode: ToneMode = .standard, bassDB: Float, trebleDB: Float, tiltDB: Float, sampleRate: Double) {
        let fs = sampleRate > 0 ? sampleRate : 48000
        let bass = Double(bassDB.clamped(to: mode.bassRange)), treble = Double(trebleDB)
        let tilt = Double(tiltDB.clamped(to: mode.tiltRange))
        let sections: [Section]
        switch mode {
        case .standard:
            sections = [Section(Self.bass, knob: bass, tilt: -tilt, isTreble: false, fs: fs),
                        Section(Self.treble(fs), knob: treble, tilt: tilt, isTreble: true, fs: fs)]
        case .quad33: sections = Self.quad(ToneTables.quad33, 3 + bass / 4, 3 + treble / 4, fs)
        case .quad34: sections = Self.quad(ToneTables.quad34, 3 + bass / 3, 3 + tilt, fs)
        }
        self.sections = sections
        self.sampleRate = fs
        // The device's own search: 20 points up from 20 Hz, and two below for the Quad modes. Then it looks
        // halfway to each neighbour of the highest and fits a parabola over the best three.
        let x = ((mode == .standard ? 0 : -2)..<20).map { i -> Double in
            pow(tan(.pi * 20 * pow(1000, Double(i) / 19) / fs), 2)
        }
        func power(_ x: Double) -> Double { sections.reduce(1) { $0 * $1.power(x.squareRoot()) } }
        let y = x.map(power)
        let top = y.indices.max { y[$0] < y[$1] }!
        var peak = y[top]
        if top > 0, top < y.count - 1 {
            let z = [y[top - 1], power((x[top - 1] * x[top]).squareRoot()), peak,
                     power((x[top] * x[top + 1]).squareRoot()), y[top + 1]]
            let m = (1...3).max { z[$0] < z[$1] }!
            let slope = z[m - 1] - z[m + 1], bend = 2 * z[m] - z[m - 1] - z[m + 1]
            peak = z[m] + (bend > 0 ? slope * slope / (8 * bend) : 0)
        }
        levelDB = peak > 1 ? -10 * log10(peak) : 0
    }

    func db(at hz: Double) -> Double {
        let w = tan(.pi * hz / sampleRate)
        return 10 * log10(sections.reduce(1) { $0 * $1.power(w) }) + levelDB
    }
}
