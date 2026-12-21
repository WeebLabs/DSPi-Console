import SwiftUI

/// The channel selector shared by controls, remote buttons, macro steps and
/// display pages.  A popover rather than a menu, so it stays open while several
/// channels are ticked.
struct CsChannelPicker: View {
    let nd: CsNounDesc
    let noun: Int
    let band: Int
    let layout: CsChannelLayout
    let name: (Int) -> String
    let targets: UInt16
    let onChange: (UInt16) -> Void

    @State private var isOpen = false

    var body: some View {
        Button { isOpen.toggle() } label: {
            HStack(spacing: 4) {
                Text(layout.summary(targets, nd, name: name))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 220)
                    .fixedSize(horizontal: true, vertical: false)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .frame(width: 16, height: 16)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.13)))
            }
            .padding(.trailing, 2)
            .contentShape(Rectangle())
        }
        // Drawn like the pop-up buttons beside it in a grouped Form.
        .buttonStyle(.plain)
        .fixedSize()
        .help(helpText)
        .accessibilityLabel("Channels")
        .accessibilityValue(layout.summary(targets, nd, name: name))
        .popover(isPresented: $isOpen, arrowEdge: .bottom) {
            CsChannelChecklist(nd: nd, noun: noun, band: band, layout: layout, name: name,
                               targets: targets, onChange: onChange)
        }
    }

    private var helpText: String {
        let names = csTargetList(targets).map(name)
        return names.isEmpty ? "Choose channels" : names.joined(separator: ", ")
    }
}

/// The popover's content: All / None, then the channels two to a row, each row
/// a stereo pair with a button that takes both.
struct CsChannelChecklist: View {
    let nd: CsNounDesc
    let noun: Int
    let band: Int
    let layout: CsChannelLayout
    let name: (Int) -> String
    let targets: UInt16
    let onChange: (UInt16) -> Void

    private static let columnWidth: CGFloat = 128
    private static let pairWidth: CGFloat = 34

    /// Channels grouped as the device numbers them, so a pair never spans the
    /// last input and the first output.
    private var sections: [(title: String, channels: [Int])] {
        let all = layout.choices(nd, noun: noun, band: band)
        switch nd.targetKind {
        case CS_TARGET_INPUT_CH:  return [("Inputs", all)]
        case CS_TARGET_OUTPUT_CH: return [("Outputs", all)]
        default:
            return [("Inputs", all.filter { $0 < layout.inputCount }),
                    ("Outputs", all.filter { $0 >= layout.inputCount })].filter { !$0.1.isEmpty }
        }
    }

    var body: some View {
        let sections = self.sections
        let all = csTargetMask(sections.flatMap(\.channels))
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button("All") { onChange(all) }.disabled(targets == all)
                Button("None") { onChange(0) }.disabled(targets == 0)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            ForEach(sections, id: \.title) { section in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(section.title)
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        // With one section, All already says this.
                        if sections.count > 1 {
                            let mask = csTargetMask(section.channels)
                            Button("Only \(section.title)") { onChange(mask) }
                                .buttonStyle(.borderless)
                                .font(.caption)
                                .disabled(targets == mask)
                        }
                    }
                    ForEach(pairs(section.channels), id: \.first) { pairRow($0) }
                }
            }
        }
        .padding(14)
        .frame(width: 2 * Self.columnWidth + Self.pairWidth + 2 * 8 + 28)
    }

    private func pairs(_ channels: [Int]) -> [[Int]] {
        stride(from: 0, to: channels.count, by: 2).map { Array(channels[$0..<min($0 + 2, channels.count)]) }
    }

    private func pairRow(_ pair: [Int]) -> some View {
        let mask = csTargetMask(pair)
        let on = targets & mask == mask
        return HStack(spacing: 8) {
            ForEach(pair, id: \.self) { ch in
                Toggle(isOn: Binding(
                    get: { targets & csTargetMask([ch]) != 0 },
                    set: { onChange($0 ? targets | csTargetMask([ch]) : targets & ~csTargetMask([ch])) })) {
                    Text(name(ch)).lineLimit(1).truncationMode(.middle)
                }
                .toggleStyle(.checkbox)
                .frame(width: Self.columnWidth, alignment: .leading)
                .help(name(ch))
            }
            if pair.count == 2 {
                Button { onChange(on ? targets & ~mask : targets | mask) } label: {
                    Text("Both").font(.caption)
                }
                .buttonStyle(.borderless)
                .foregroundColor(on ? .accentColor : .secondary)
                .frame(width: Self.pairWidth)
                .help(on ? "Clear this pair" : "Select this pair")
                .accessibilityLabel("Pair \(name(pair[0])) and \(name(pair[1]))")
            }
        }
    }
}

/// A display page's custom title.  Empty shows the automatic label as the
/// placeholder, which is what the panel then draws.
struct CsPageLabelField: View {
    let label: String
    let automatic: String
    let onCommit: (String) -> Void

    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField("Label", text: $text, prompt: Text(automatic))
            .textFieldStyle(.roundedBorder)
            .labelsHidden()
            .focused($focused)
            .help("The title the display shows for this page, up to \(CS_PAGE_LABEL_MAX) characters. Leave it empty for the automatic one.")
            .onAppear { text = label }
            .onChange(of: text) { new in
                let cut = csTruncated(new, bytes: CS_PAGE_LABEL_MAX)
                if cut != new { text = cut }
            }
            .onChange(of: label) { if !focused { text = $0 } }
            .onChange(of: focused) { if !$0 { commit(); text = text.trimmingCharacters(in: .whitespaces) } }
            .onSubmit { commit() }
            // Saving with a button does not end editing, so typing has to
            // reach the device on its own after a short pause.
            .task(id: text) {
                guard focused else { return }
                try? await Task.sleep(nanoseconds: 300_000_000)
                if !Task.isCancelled { commit() }
            }
    }

    private func commit() {
        let value = csTruncated(text, bytes: CS_PAGE_LABEL_MAX).trimmingCharacters(in: .whitespaces)
        if value != label { onCommit(value) }
    }
}
