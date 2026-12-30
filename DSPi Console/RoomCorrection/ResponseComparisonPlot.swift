import SwiftUI

/// Measured, target, and what the filters turn the measurement into, with the
/// gap between the two shaded.
///
/// The corrected trace is measured plus correction rather than a separate
/// prediction, so what is drawn is exactly what the filters do to what was
/// measured - no second model that could disagree with the first.
struct ResponseComparisonPlot: View {
    let measured: [Double]
    let target: [Double]
    let correction: [Double]
    /// The fixed-pole bank's correction, or empty. Drawn on the same terms as
    /// the real one, so the two traces are comparable.
    var comparison: [Double] = []
    let frequencies: [Double]
    let zeroDb: Double
    let colour: Color
    /// Starts from the measured curve and settles into the corrected one.
    var animates = false

    /// How much of the correction is drawn in, 0 to 1. Starts at 1 unless a new
    /// result is arriving, so nothing depends on the animation running.
    @State private var amount: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(measured: [Double], target: [Double], correction: [Double],
         comparison: [Double] = [], frequencies: [Double], zeroDb: Double, colour: Color,
         animates: Bool = false) {
        self.measured = measured
        self.target = target
        self.correction = correction
        self.comparison = comparison
        self.frequencies = frequencies
        self.zeroDb = zeroDb
        self.colour = colour
        self.animates = animates
        _amount = State(initialValue: animates ? 0 : 1)
    }

    private func sum(_ other: [Double]) -> [Double] {
        guard !other.isEmpty, measured.count == other.count else { return [] }
        return zip(measured, other).map(+)
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let axis = FrequencyAxis(frequencies: frequencies)
            let compared = sum(comparison)
            let scale = FrequencyPlotScale(zero: zeroDb)
            ZStack {
                FrequencyPlotBackground(axis: axis, scale: scale)
                Group {
                    CorrectionGap(axis: axis, scale: scale, measured: measured,
                                  correction: correction, amount: amount, part: .gap)
                        .fill(colour.opacity(0.16))
                    axis.path(measured, scale: scale, in: size)
                        .stroke(Color.primary.opacity(0.42), lineWidth: 1.25)
                    axis.path(target, scale: scale, in: size)
                        .stroke(Color.primary.opacity(0.80),
                                style: StrokeStyle(lineWidth: 1.25, dash: [5, 4]))
                    if !compared.isEmpty {
                        axis.path(compared, scale: scale, in: size)
                            .stroke(Color.primary.opacity(0.70),
                                    style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [0.5, 3.5]))
                    }
                    CorrectionGap(axis: axis, scale: scale, measured: measured,
                                  correction: correction, amount: amount, part: .curve)
                        .stroke(colour, style: StrokeStyle(lineWidth: 2.25, lineJoin: .round))
                }
                .clipped()
            }
        }
        .onAppear {
            guard amount < 1 else { return }
            if reduceMotion { amount = 1; return }
            withAnimation(.timingCurve(0.16, 1, 0.3, 1, duration: 0.9).delay(0.15)) { amount = 1 }
        }
    }

    static func legend(colour: Color, hasComparison: Bool = false) -> [RCLegend.Entry] {
        [.init(label: "Measured", colour: .primary.opacity(0.42)),
         .init(label: "Target", colour: .primary.opacity(0.80), dash: [5, 3]),
         .init(label: "Corrected", colour: colour)]
            + (hasComparison ? [.init(label: "Fixed-pole", colour: .primary.opacity(0.70),
                                      dash: [1.5, 2.5])] : [])
    }
}

/// The measured curve with part of the correction applied, or the area between.
private struct CorrectionGap: Shape {
    enum Part { case gap, curve }

    let axis: FrequencyAxis
    let scale: FrequencyPlotScale
    let measured: [Double]
    let correction: [Double]
    var amount: Double
    let part: Part

    var animatableData: Double {
        get { amount }
        set { amount = newValue }
    }

    func path(in rect: CGRect) -> Path {
        guard measured.count == correction.count else { return Path() }
        let current = zip(measured, correction).map { $0 + $1 * amount }
        switch part {
        case .curve: return axis.path(current, scale: scale, in: rect.size)
        case .gap: return axis.band(lower: measured, upper: current, scale: scale, in: rect.size)
        }
    }
}

/// What was measured after applying, over what was predicted, over the target.
///
/// Measured and predicted are already referenced to a common mean by
/// `CorrectionVerifier`, since the comparison is about whether the shape came
/// out as modelled rather than about absolute level.
struct VerificationPlot: View {
    let measured: [Double]
    let predicted: [Double]
    let target: [Double]
    let frequencies: [Double]
    let zeroDb: Double
    let colour: Color

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let axis = FrequencyAxis(frequencies: frequencies)
            let scale = FrequencyPlotScale(zero: zeroDb)
            ZStack {
                FrequencyPlotBackground(axis: axis, scale: scale)
                Group {
                    axis.path(target, scale: scale, in: size)
                        .stroke(Color.primary.opacity(0.80),
                                style: StrokeStyle(lineWidth: 1.25, dash: [5, 4]))
                    axis.path(predicted, scale: scale, in: size)
                        .stroke(Color.primary.opacity(0.42), lineWidth: 1.5)
                    axis.path(measured, scale: scale, in: size)
                        .stroke(colour, style: StrokeStyle(lineWidth: 2.25, lineJoin: .round))
                }
                .clipped()
            }
        }
    }

    static func legend(colour: Color) -> [RCLegend.Entry] {
        [.init(label: "Predicted", colour: .primary.opacity(0.42)),
         .init(label: "Target", colour: .primary.opacity(0.80), dash: [5, 3]),
         .init(label: "Measured after", colour: colour)]
    }
}
