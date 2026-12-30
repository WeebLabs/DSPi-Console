import AppKit
import SwiftUI

/// The steps, how far each one has got, and what it produced.
///
/// Persistent rather than a hidden breadcrumb, so the user can always see where
/// they are and go back without losing work. A stack over sidebar material, not
/// a `List`: a handful of steps gains nothing from one, and a `List` draws
/// nothing in the offscreen views the render tests use.
struct RoomCorrectionStepRail: View {
    @ObservedObject var model: RoomCorrectionModel
    @ObservedObject private var run: MeasurementRun
    @ObservedObject private var check: LevelCheckController
    @ObservedObject private var design: CorrectionDesign
    @ObservedObject private var applyRun: RoomCorrectionApplyRun

    init(model: RoomCorrectionModel) {
        self.model = model
        self.run = model.run
        self.check = model.levelCheck
        self.design = model.design
        self.applyRun = model.applyRun
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Room Correction")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.rcPrimary)
                .padding(.horizontal, 17)
                .padding(.top, 14)
                .padding(.bottom, 12)

            let steps = model.steps
            ForEach(steps) { step in
                StepRow(step: step,
                        status: status(step),
                        isCurrent: step == model.step,
                        isFirst: step == steps.first,
                        isLast: step == steps.last) { model.step = step }
                    // Leaving part-way through a write would hide its outcome.
                    .disabled(applyRun.isBusy)
            }

            Spacer(minLength: 12)
            if model.estimatedMinutes > 0 { estimate }
        }
        .frame(width: RCMetrics.railWidth, alignment: .leading)
        // The material runs under the title bar while the steps stay clear of
        // the traffic lights.
        .background(SidebarMaterial().ignoresSafeArea())
    }

    private var estimate: some View {
        HStack(spacing: 11) {
            Image(systemName: "clock")
                .font(.system(size: 12))
                .foregroundStyle(Color.rcTertiary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(durationText).font(.rcBody).foregroundStyle(Color.rcPrimary)
                Text("for \(model.plannedPositions) positions")
                    .font(.rcCaption)
                    .foregroundStyle(Color.rcSecondary)
            }
        }
        .padding(.horizontal, 17)
        .padding(.bottom, 16)
        .accessibilityElement(children: .combine)
    }

    private var durationText: String {
        let minutes = model.estimatedMinutes
        if minutes < 1 { return "Under a minute" }
        if minutes < 90 { return "About \(Int(minutes.rounded())) min" }
        return String(format: "About %.1f hours", minutes / 60)
    }

    // MARK: - Status

    struct Status {
        enum Progress { case waiting, done, attention }
        var progress: Progress
        var text: String
    }

    /// What a step has to show for itself, read from the session rather than
    /// from which steps have been visited.
    private func status(_ step: RoomCorrectionStep) -> Status {
        let hasFits = !design.fittedChannels.isEmpty
        switch step {
        case .setup:
            let count = model.blockers.count
            if count > 0 {
                return Status(progress: .attention,
                              text: count == 1 ? "1 thing to fix" : "\(count) things to fix")
            }
            let channels = model.selectedTargets.count
            return Status(progress: .done,
                          text: channels == 1 ? "1 channel" : "\(channels) channels")

        case .levelCheck:
            if check.checking != nil { return Status(progress: .waiting, text: "Listening") }
            let speakers = model.selectedTargets
            let problems = speakers.filter { check.findings[$0]?.problem?.blocksMeasuring == true }
            if !problems.isEmpty {
                return Status(progress: .attention, text: "\(problems.count) not usable")
            }
            let isDone = !speakers.isEmpty && speakers.allSatisfy { check.findings[$0] != nil }
            return isDone ? Status(progress: .done, text: "Levels set")
                          : Status(progress: .waiting, text: "Not checked")

        case .measurements:
            let taken = run.usablePositionCount
            return Status(progress: run.readiness.isEnough ? .done : .waiting,
                          text: taken > model.plannedPositions
                              ? "\(taken) positions"
                              : "\(taken) of \(model.plannedPositions) positions")

        case .crossover:
            let progress: Status.Progress = hasFits && !design.isStale ? .done : .waiting
            if case .set(let hz) = model.plannedCrossover {
                return Status(progress: progress, text: String(format: "%.0f Hz", hz))
            }
            return Status(progress: progress, text: "Unchanged")

        case .target:
            return Status(progress: hasFits && !design.isStale ? .done : .waiting,
                          text: design.preset.displayName
                              + (design.isEdited ? ", edited" : ""))

        case .results:
            guard hasFits else { return Status(progress: .waiting, text: "Not calculated") }
            if design.isStale { return Status(progress: .attention, text: "Out of date") }
            let count = design.fittedChannels.count
            return Status(progress: .done,
                          text: count == 1 ? "1 channel corrected"
                                           : "\(count) channels corrected")

        case .apply:
            if applyRun.state.isBusy { return Status(progress: .waiting, text: "Writing") }
            if applyRun.verifyState.isBusy {
                return Status(progress: .waiting, text: "Verifying")
            }
            switch applyRun.standing(model) {
            case .notApplied: return Status(progress: .waiting, text: "Not applied")
            case .disconnected: return Status(progress: .waiting, text: "DSPi not connected")
            case .replaced: return Status(progress: .attention, text: "Changed on the DSPi")
            case .bypassed: return Status(progress: .attention, text: "Bypassed")
            case .outOfDate: return Status(progress: .attention, text: "Changed since applied")
            case .current: return Status(progress: .done, text: "On the DSPi")
            }
        }
    }
}

private struct StepRow: View {
    let step: RoomCorrectionStep
    let status: RoomCorrectionStepRail.Status
    let isCurrent: Bool
    let isFirst: Bool
    let isLast: Bool
    let select: () -> Void

    @State private var isHovering = false

    private static let height: CGFloat = 50

    var body: some View {
        Button(action: select) {
            HStack(spacing: 11) {
                node
                VStack(alignment: .leading, spacing: 1) {
                    Text(step.title)
                        .font(.system(size: 13, weight: isCurrent ? .semibold : .regular))
                        .foregroundStyle(isCurrent ? Color.primary : Color.rcPrimary)
                    Text(status.text)
                        .font(.rcCaption.monospacedDigit())
                        .foregroundStyle(Color.rcSecondary)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .frame(height: Self.height)
            .background(RoundedRectangle(cornerRadius: 8)
                .fill(isCurrent ? Color.accentColor.opacity(0.18)
                                : Color.primary.opacity(isHovering ? 0.05 : 0))
                .padding(.vertical, 2))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovering)
        .accessibilityLabel("\(step.title), \(status.text)")
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    /// The state mark, on the line that joins the steps.
    private var node: some View {
        ZStack {
            VStack(spacing: 22) {
                Rectangle().fill(Color.primary.opacity(isFirst ? 0 : 0.16))
                Rectangle().fill(Color.primary.opacity(isLast ? 0 : 0.16))
            }
            .frame(width: 1)
            mark
        }
        .frame(width: 20, height: Self.height)
    }

    @ViewBuilder
    private var mark: some View {
        switch status.progress {
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 17))
                .symbolRenderingMode(.palette)
                .foregroundStyle(Color.white, Color.accentColor)
        case .attention:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 17))
                .symbolRenderingMode(.palette)
                .foregroundStyle(Color.black.opacity(0.8), Color.orange)
        case .waiting:
            Circle()
                .strokeBorder(isCurrent ? Color.accentColor : Color.primary.opacity(0.30),
                              lineWidth: 1.5)
                .frame(width: 15, height: 15)
        }
    }
}

/// The system sidebar material, blended with what is behind the window.
///
/// SwiftUI's `.regularMaterial` blends with the window's own content, so it
/// reads as a flat grey panel. Real sidebar translucency needs
/// `NSVisualEffectView` with behind-window blending.
private struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}
