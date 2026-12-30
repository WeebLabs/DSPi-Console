import SwiftUI

// The parts every Room Correction step is built from. Spacing, type and colour
// are decided here once, so the steps only say what they contain.

// MARK: - Metrics

enum RCMetrics {
    static let railWidth: CGFloat = 220
    static let margin: CGFloat = 20
    static let gap: CGFloat = 12
    static let cardPadding: CGFloat = 14
    /// A row of a table.
    static let row: CGFloat = 30
    static let corner: CGFloat = 10
    /// Title column of every labelled row.
    static let label: CGFloat = 92
    /// Room beside a plot for its level labels, and under it for frequency.
    static let plotLeading: CGFloat = 26
    /// Half of the "20k" label, which is centred on the right edge.
    static let plotTrailing: CGFloat = 10
    static let plotBottom: CGFloat = 18
    /// Past this a wider graph only spreads the same curve out.
    static let maxContentWidth: CGFloat = 1240
    /// Two cards sit side by side from this content width up.
    static let twoColumnWidth: CGFloat = 600
}

extension Color {
    static let rcPrimary = Color.primary.opacity(0.88)
    static let rcSecondary = Color.primary.opacity(0.66)
    /// Symbols only. Too faint for words.
    static let rcTertiary = Color.primary.opacity(0.50)
    static let rcHairline = Color.primary.opacity(0.10)
    static let rcFill = Color.primary.opacity(0.05)
}

extension Font {
    static let rcTitle = Font.system(size: 13, weight: .semibold)
    static let rcBody = Font.system(size: 12)
    static let rcCaption = Font.system(size: 11)
    static let rcValue = Font.system(size: 12).monospacedDigit()
    static let rcColumn = Font.system(size: 11, weight: .medium)
}

private struct RCContentWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat = 900
}

extension EnvironmentValues {
    /// Width the step's cards have, which decides whether they pair up.
    var rcContentWidth: CGFloat {
        get { self[RCContentWidthKey.self] }
        set { self[RCContentWidthKey.self] = newValue }
    }

    /// Draws every closed section open, for the tests that look at them.
    var rcOpensSections: Bool {
        get { self[RCOpensSectionsKey.self] }
        set { self[RCOpensSectionsKey.self] = newValue }
    }
}

private struct RCOpensSectionsKey: EnvironmentKey {
    static let defaultValue = false
}

// MARK: - Page

/// One step: a heading, a graph that does not scroll away, the controls that
/// act on it, and the bar that moves between steps.
struct RCPage<Stage: View, Content: View, Bar: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let stage: () -> Stage
    @ViewBuilder let content: () -> Content
    @ViewBuilder let bar: () -> Bar

    var body: some View {
        GeometryReader { geometry in
            // A graph's height follows from its width, so a wide and short
            // window narrows the page rather than leave no room under it.
            let width = min(geometry.size.width - 2 * RCMetrics.margin, RCMetrics.maxContentWidth,
                            max(620, geometry.size.height * 1.35))
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 14) {
                    // Text only: this strip lies under the title bar, which
                    // has to stay free for dragging the window.
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(Color.rcPrimary)
                        Text(subtitle)
                            .font(.rcBody)
                            .foregroundStyle(Color.rcSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(subtitle)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isHeader)
                    stage().controlSize(.small)
                }
                .frame(width: width, alignment: .leading)
                .padding(.top, 14)
                .padding(.bottom, RCMetrics.gap)

                ScrollView {
                    VStack(alignment: .leading, spacing: RCMetrics.gap) { content() }
                        .frame(width: width, alignment: .leading)
                        .frame(maxWidth: .infinity)
                        .padding(.bottom, RCMetrics.margin)
                }
                // One size for every control on a page. What the step is
                // waiting for is set larger where it is written.
                .controlSize(.small)

                Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)
                HStack(spacing: 12) { bar() }
                    .controlSize(.large)
                    .padding(.horizontal, RCMetrics.margin)
                    .frame(height: 54)
            }
            .environment(\.rcContentWidth, width)
        }
    }
}

extension RCPage where Stage == EmptyView {
    init(title: String, subtitle: String,
         @ViewBuilder content: @escaping () -> Content,
         @ViewBuilder bar: @escaping () -> Bar) {
        self.init(title: title, subtitle: subtitle, stage: { EmptyView() },
                  content: content, bar: bar)
    }
}

/// Two cards of equal height side by side, or stacked where they would be cramped.
struct RCColumns<Leading: View, Trailing: View>: View {
    /// Fixed width of the first card, or nil to share the width equally.
    var leadingWidth: CGFloat? = nil
    /// Content width below which the cards stack.
    var pairsFrom: CGFloat = RCMetrics.twoColumnWidth
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing
    @Environment(\.rcContentWidth) private var width

    var body: some View {
        if width >= pairsFrom {
            let first = leadingWidth ?? (width - RCMetrics.gap) / 2
            HStack(alignment: .top, spacing: RCMetrics.gap) {
                leading().frame(width: first)
                trailing().frame(width: width - RCMetrics.gap - first)
            }
            .fixedSize(horizontal: false, vertical: true)
        } else {
            leading()
            trailing()
        }
    }
}

struct RCCard<Accessory: View, Content: View>: View {
    var title: String?
    /// The channel the card is about, in its graph colour.
    var dot: Color? = nil
    @ViewBuilder let accessory: () -> Accessory
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            if let title {
                HStack(spacing: 8) {
                    if let dot { Circle().fill(dot).frame(width: 7, height: 7) }
                    Text(title)
                        .font(.rcTitle)
                        .foregroundStyle(Color.rcPrimary)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 8)
                    accessory()
                }
                .frame(minHeight: 22)
            }
            content()
        }
        .padding(.horizontal, RCMetrics.cardPadding)
        // The heading's row is taller than its text, so this much puts the
        // words as far from the top edge as from the side.
        .padding(.top, 10)
        .padding(.bottom, title == nil ? 10 : RCMetrics.cardPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .rcSurface()
    }
}

extension RCCard where Accessory == EmptyView {
    init(_ title: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, accessory: { EmptyView() }, content: content)
    }
}

extension View {
    func rcSurface() -> some View {
        let shape = RoundedRectangle(cornerRadius: RCMetrics.corner)
        return background(shape.fill(Color(NSColor.controlBackgroundColor).opacity(0.6)))
            .overlay(shape.strokeBorder(Color.rcHairline, lineWidth: 1))
    }
}

// MARK: - Text

/// Secondary explanation under a control.
struct RCNote: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.rcCaption)
            .foregroundStyle(Color.rcSecondary)
            .lineSpacing(1.5)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 560, alignment: .leading)
    }
}

/// Something the user has to know about, in the place it is about.
struct RCNotice: View {
    enum Kind {
        case warning, error, success, info

        var colour: Color {
            switch self {
            case .warning: return .orange
            case .error: return .red
            case .success: return .green
            case .info: return .primary.opacity(0.6)
            }
        }

        var symbol: String {
            switch self {
            case .warning: return "exclamationmark.triangle.fill"
            case .error: return "xmark.octagon.fill"
            case .success: return "checkmark.circle.fill"
            case .info: return "info.circle.fill"
            }
        }
    }

    let kind: Kind
    let text: String

    /// What the user can press about it, at the end of the line.
    let action: String?
    let perform: () -> Void

    init(_ kind: Kind, _ text: String, action: String? = nil,
         perform: @escaping () -> Void = {}) {
        self.kind = kind
        self.text = text
        self.action = action
        self.perform = perform
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: kind.symbol)
                .font(.system(size: 11))
                .foregroundStyle(kind.colour)
                .frame(width: 14)
            Text(text)
                .font(.rcCaption)
                .foregroundStyle(Color.rcPrimary)
                .lineSpacing(1.5)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            if let action {
                Button(action, action: perform)
                    .controlSize(.small)
                    .fixedSize()
                    // Fits inside the box's padding, so a box with a button is
                    // as tall as one without.
                    .padding(.vertical, -4)
            }
        }
        // Boxed only when something is wrong or has just worked. A box round
        // every remark makes none of them stand out.
        .padding(.horizontal, kind == .info ? 0 : 9)
        .padding(.vertical, kind == .info ? 0 : 7)
        .background(RoundedRectangle(cornerRadius: 6)
            .fill(kind.colour.opacity(kind == .info ? 0 : 0.11)))
    }
}

/// An explanation kept one click away rather than always on the page.
struct RCInfo: View {
    let text: String
    @State private var isShown = false
    init(_ text: String) { self.text = text }

    var body: some View {
        Button { isShown.toggle() } label: {
            Image(systemName: "info.circle")
                .font(.system(size: 11))
                .foregroundStyle(Color.rcTertiary)
                // Trailing, so the glyph itself lines up with the card's edge.
                .frame(width: 18, height: 18, alignment: .trailing)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(text)
        .accessibilityLabel("More information")
        .popover(isPresented: $isShown, arrowEdge: .bottom) {
            Text(text)
                .font(.rcBody)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 270, alignment: .leading)
                .padding(14)
        }
    }
}

/// A number that can be typed, for the exact value of something set on the graph.
struct RCNumberField: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let format: String
    var width: CGFloat = 46

    @State private var text = ""
    @FocusState private var isFocused: Bool

    private var shown: String { String(format: format, value) }

    var body: some View {
        TextField(title, text: $text)
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .font(.rcValue)
            .multilineTextAlignment(.trailing)
            .frame(width: width)
            .focused($isFocused)
            .onSubmit(commit)
            .onAppear { text = shown }
            // The graph can move it, but not while it is being typed over.
            .onChange(of: shown) { if !isFocused { text = shown } }
            .onChange(of: isFocused) { if !isFocused { commit() } }
            .preference(key: RCTypingKey.self, value: isFocused)
            .accessibilityLabel(title)
    }

    private func commit() {
        // Left as it was, the value keeps what the format rounds away.
        if text != shown, let typed = Self.number(text) {
            value = min(max(typed, range.lowerBound), range.upperBound)
        }
        text = shown
    }

    /// Accepts a comma for the decimal point, and a unit typed after it.
    static func number(_ text: String) -> Double? {
        let digits = text.replacingOccurrences(of: ",", with: ".")
            .prefix { "+-.0123456789 ".contains($0) }
        return Double(digits.trimmingCharacters(in: .whitespaces)).flatMap {
            $0.isFinite ? $0 : nil
        }
    }
}

/// Whether a field on the page is being typed in, so that Return belongs to it.
struct RCTypingKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

/// What stopped the last run.
struct RCRunError: View {
    @ObservedObject var model: RoomCorrectionModel

    var body: some View {
        if let message = model.run.errorMessage {
            RCNotice(.warning, message,
                     action: model.run.needsFreshStart ? "Start Again" : nil) {
                model.startAgain()
            }
        }
    }
}

/// What is shown no longer follows from the measurements and the target.
struct RCStaleNotice: View {
    @ObservedObject var model: RoomCorrectionModel
    @ObservedObject private var design: CorrectionDesign

    init(model: RoomCorrectionModel) {
        self.model = model
        self.design = model.design
    }

    var body: some View {
        if design.isStale, !design.fittedChannels.isEmpty {
            if model.run.usablePositionCount == 0 {
                RCNotice(.warning, "None of the measured positions is in use.",
                         action: "Go to Measurements") { model.step = .measurements }
            } else {
                RCNotice(.warning, "Something has changed since this was calculated.",
                         action: "Calculate Again") {
                    Task { await model.calculateShowingProgress() }
                }
                .disabled(design.isFitting || model.applyRun.isBusy)
            }
        }
    }
}

/// Why a sweep cannot be started here, under the button that would start it.
struct RCSetupBlocker: View {
    @ObservedObject var model: RoomCorrectionModel

    var body: some View {
        let blockers = model.blockers
        if let first = blockers.first {
            RCNotice(.warning, blockers.count == 1
                     ? first : "\(blockers.count) things to fix in Setup.",
                     action: "Go to Setup") { model.step = .setup }
                .help(blockers.joined(separator: "\n"))
        }
    }
}

/// The one line in the bottom bar.
struct RCBarStatus: View {
    let text: String
    var isWarning = false

    var body: some View {
        HStack(spacing: 6) {
            if isWarning {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            Text(text)
                .foregroundStyle(isWarning ? Color.rcPrimary : Color.rcSecondary)
                .lineLimit(2)
        }
        .font(.rcCaption)
        .help(text)
    }
}

// MARK: - Rows

/// A title in the shared column, then its control.
struct RCRow<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .foregroundStyle(Color.rcSecondary)
                .frame(width: RCMetrics.label, alignment: .leading)
            content()
            Spacer(minLength: 0)
        }
        .font(.rcBody)
        .frame(minHeight: 22)
    }
}

/// A slider whose value and explanation stay in fixed columns.
struct RCSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double? = nil
    let readout: String
    var help: String? = nil
    var labelWidth: CGFloat = RCMetrics.label
    var readoutWidth: CGFloat = 74

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .foregroundStyle(Color.rcSecondary)
                .lineLimit(1)
                .frame(width: labelWidth, alignment: .leading)
            Group {
                if let step {
                    Slider(value: $value.stepped(step), in: range)
                } else {
                    Slider(value: $value, in: range)
                }
            }
            .controlSize(.small)
            .frame(minWidth: 60)
            .accessibilityLabel(title)
            .accessibilityValue(readout)
            Text(readout)
                .font(.rcValue)
                .foregroundStyle(Color.rcPrimary)
                .lineLimit(1)
                .frame(width: readoutWidth, alignment: .trailing)
            if let help { RCInfo(help) }
        }
        .font(.rcBody)
        .frame(height: 22)
    }
}

private extension Binding where Value == Double {
    /// Steps without the tick marks SwiftUI draws for a stepped slider.
    func stepped(_ step: Double) -> Binding<Double> {
        Binding(get: { wrappedValue }, set: {
            let rounded = ($0 / step).rounded() * step
            if rounded != wrappedValue { wrappedValue = rounded }
        })
    }
}

/// A headline figure and what it means.
struct RCReading: View {
    let title: String
    let value: String
    let caption: String
    var colour: Color = .rcPrimary

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.rcCaption)
                .foregroundStyle(Color.rcSecondary)
            Text(value)
                .font(.system(size: 20, weight: .medium).monospacedDigit())
                .foregroundStyle(colour)
            Text(caption)
                .font(.rcCaption)
                .foregroundStyle(Color.rcSecondary)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// Rules between rows of a table, not around it.
struct RCDivider: View {
    var body: some View {
        Rectangle().fill(Color.primary.opacity(0.06)).frame(height: 1)
    }
}

/// A closed section inside a card, opened by its whole heading.
struct RCDisclosure<Content: View>: View {
    let title: String
    var detail: String? = nil
    @Binding var isExpanded: Bool
    @ViewBuilder let content: () -> Content
    @Environment(\.rcOpensSections) private var opensSections

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Color.rcTertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 10)
                    Text(title).font(.rcTitle).foregroundStyle(Color.rcPrimary)
                    if let detail {
                        Text(detail).font(.rcCaption).foregroundStyle(Color.rcSecondary)
                    }
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 22)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            if isExpanded || opensSections { content().padding(.bottom, 4) }
        }
    }
}

// MARK: - Channels

/// A channel's name with the colour its curves are drawn in.
struct RCChannelName: View {
    let name: String
    let colour: Color
    /// Set back for a channel that is not taking part.
    var isActive = true

    var body: some View {
        HStack(spacing: 7) {
            Circle().fill(colour.opacity(isActive ? 1 : 0.5)).frame(width: 7, height: 7)
            Text(name)
                .foregroundStyle(isActive ? Color.rcPrimary : Color.rcSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(name)
        }
    }
}

/// Which channel the graph shows. Chips while they fit, a menu when they do not.
struct RCChannelPicker: View {
    @ObservedObject var model: RoomCorrectionModel
    let channels: [Int]
    let shown: Int?

    var body: some View {
        if channels.count == 1, let only = channels.first {
            RCChannelName(name: model.targetName(only), colour: model.channelColor(only))
                .font(.rcTitle)
        } else if !channels.isEmpty {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    ForEach(channels, id: \.self) { chip($0) }
                }
                Picker("Channel", selection: Binding(
                    get: { shown ?? channels[0] },
                    set: { model.focusedChannel = $0 })) {
                    ForEach(channels, id: \.self) { Text(model.targetName($0)).tag($0) }
                }
                .labelsHidden()
                .frame(width: 170)
            }
        }
    }

    private func chip(_ channel: Int) -> some View {
        let isShown = channel == shown
        let shape = RoundedRectangle(cornerRadius: 6)
        return Button { model.focusedChannel = channel } label: {
            RCChannelName(name: model.targetName(channel), colour: model.channelColor(channel))
                .font(.system(size: 11.5, weight: .medium))
                .opacity(isShown ? 1 : 0.7)
                .fixedSize()
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(shape.fill(isShown ? Color.accentColor.opacity(0.18) : .rcFill))
                .overlay(shape.strokeBorder(isShown ? Color.accentColor.opacity(0.7) : .clear,
                                            lineWidth: 1))
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isShown ? .isSelected : [])
    }
}

// MARK: - The graph

/// The response graph every step shares: one place, one size, one set of axes.
struct RCStage<Leading: View, Trailing: View, Plot: View>: View {
    let axis: FrequencyAxis
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let plot: () -> Plot
    @Environment(\.rcContentWidth) private var width

    var body: some View {
        let plotWidth = max(0, width - 2 * RCMetrics.cardPadding - RCMetrics.plotLeading
                               - RCMetrics.plotTrailing)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                leading()
                Spacer(minLength: 8)
                trailing().fixedSize()
            }
            .frame(height: 24)
            // One decade as wide as 50 dB is tall, per CTA-2034-A, so the
            // height follows from the width and is the same on every step.
            plot()
                .frame(width: plotWidth, height: plotWidth / axis.decadeSpan)
                .padding(.leading, RCMetrics.plotLeading)
                .padding(.bottom, RCMetrics.plotBottom)
        }
        .padding(RCMetrics.cardPadding)
        .rcSurface()
    }
}

struct RCLegend: View {
    struct Entry: Identifiable {
        let label: String
        let colour: Color
        var dash: [CGFloat] = []
        var id: String { label }
    }

    let entries: [Entry]

    var body: some View {
        HStack(spacing: 14) {
            ForEach(entries) { entry in
                HStack(spacing: 6) {
                    Path { path in
                        path.move(to: CGPoint(x: 0, y: 1.5))
                        path.addLine(to: CGPoint(x: 16, y: 1.5))
                    }
                    .stroke(entry.colour, style: StrokeStyle(lineWidth: 2, dash: entry.dash))
                    .frame(width: 16, height: 3)
                    Text(entry.label)
                        .font(.rcCaption)
                        .foregroundStyle(Color.rcSecondary)
                }
            }
        }
    }
}

/// What an empty graph is waiting for.
struct RCStageMessage: View {
    let title: String
    let detail: String
    /// The step that would fill it.
    var action: String? = nil
    var perform: () -> Void = {}

    var body: some View {
        VStack(spacing: 4) {
            Text(title).font(.rcTitle).foregroundStyle(Color.rcPrimary)
            Text(detail)
                .font(.rcBody)
                .foregroundStyle(Color.rcSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let action {
                Button(action, action: perform).controlSize(.small).padding(.top, 5)
            }
        }
        .frame(maxWidth: 380)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        // Opaque, so no gridline runs through the words.
        .background(RoundedRectangle(cornerRadius: RCMetrics.corner)
            .fill(Color(NSColor.controlBackgroundColor)))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
