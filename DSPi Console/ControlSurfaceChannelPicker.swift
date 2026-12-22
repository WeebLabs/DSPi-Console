import AppKit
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
                Text(layout.summary(targets, nd, noun: noun, band: band, name: name))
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
        .accessibilityValue(layout.summary(targets, nd, noun: noun, band: band, name: name))
        .popover(isPresented: $isOpen, arrowEdge: .bottom) {
            CsChannelChecklist(nd: nd, noun: noun, band: band, layout: layout, name: name,
                               targets: targets, onChange: onChange)
        }
    }

    private var helpText: String {
        let names = csTargetList(layout.moved(targets, nd, noun: noun, band: band)).map(name)
        return names.isEmpty ? "Choose channels" : names.joined(separator: ", ")
    }
}

/// The popover's content: whole-set buttons, then the channels two to a row, each
/// row a stereo pair with a checkbox of its own.  Channels linked for this function
/// are one row, because the device moves them together.
struct CsChannelChecklist: View {
    let nd: CsNounDesc
    let noun: Int
    let band: Int
    let layout: CsChannelLayout
    let name: (Int) -> String
    let targets: UInt16
    let onChange: (UInt16) -> Void

    private static let pairWidth: CGFloat = 30
    private static let checkboxWidth: CGFloat = 24

    /// Fits the longest name offered, so a name is cut only past the upper bound.
    private func columnWidth(_ channels: [Int]) -> CGFloat {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let widest = channels.map { (name($0) as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        return min(max(widest.rounded(.up) + Self.checkboxWidth, 100), 230)
    }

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
        let linked = layout.linked(nd, noun: noun, band: band)
        let all = csTargetMask(sections.flatMap(\.channels))
        let column = columnWidth(sections.flatMap(\.channels))
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button("All") { onChange(all) }.disabled(targets == all)
                // With one section, All already says this.
                if sections.count > 1 {
                    ForEach(sections, id: \.title) { section in
                        let mask = csTargetMask(section.channels)
                        Button(section.title) { onChange(mask) }
                            .disabled(targets == mask)
                            .help("Select only the \(section.title.lowercased())")
                    }
                }
                Button("None") { onChange(0) }.disabled(targets == 0)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            ForEach(sections, id: \.title) { section in
                VStack(alignment: .leading, spacing: 6) {
                    let rows = rows(section.channels, linked)
                    HStack {
                        Text(section.title)
                        Spacer()
                        if rows.contains(where: { $0.link == nil && $0.channels.count == 2 }) {
                            Text("Pair").frame(width: Self.pairWidth)
                        }
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)
                    ForEach(rows, id: \.channels.first) { row in
                        if let link = row.link { linkRow(link) } else { pairRow(row.channels, column: column) }
                    }
                }
            }

            if nd.hasBand, CsChannelLayout.crossoverBands.contains(band) {
                Text("Inputs have no crossover bands. Choose Band 1 to 10 to include them.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(width: 2 * column + Self.pairWidth + 2 * 8 + 28)
    }

    /// The section's rows in channel order; a link sits where its first channel would.
    private func rows(_ channels: [Int], _ linked: [CsChannelLayout.Linked]) -> [(channels: [Int], link: CsChannelLayout.Linked?)] {
        var rows: [(channels: [Int], link: CsChannelLayout.Linked?)] = []
        for ch in channels {
            if let link = linked.first(where: { $0.targets & csTargetMask([ch]) != 0 }) {
                if csTargetList(link.targets).first == ch { rows.append(([ch], link)) }
            } else if let i = rows.firstIndex(where: { $0.link == nil && $0.channels[0] / 2 == ch / 2 }) {
                rows[i].channels.append(ch)
            } else {
                rows.append(([ch], nil))
            }
        }
        return rows
    }

    /// Ticked when any of its channels is chosen, since that one moves the rest.
    /// Ticking it stores them all, so the control still works where they are not linked.
    private func linkRow(_ link: CsChannelLayout.Linked) -> some View {
        let names = csTargetList(link.targets).map(name).joined(separator: ", ")
        return Toggle(isOn: Binding(
            get: { targets & link.targets != 0 },
            set: { onChange($0 ? targets | link.targets : targets & ~link.targets) })) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(link.name.isEmpty ? names : link.name).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "link")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(.secondary)
                        .accessibilityLabel("Linked")
                }
                if !link.name.isEmpty {
                    Text(names).font(.caption).foregroundColor(.secondary).lineLimit(1).truncationMode(.tail)
                }
            }
        }
        .toggleStyle(.checkbox)
        .help("Linked: \(names)")
    }

    private func pairRow(_ pair: [Int], column: CGFloat) -> some View {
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
                .frame(width: column, alignment: .leading)
                .help(name(ch))
            }
            if pair.count == 2 {
                CsPairCheckbox(state: on ? .on : (targets & mask == 0 ? .off : .mixed),
                               help: on ? "Clear both channels" : "Select both channels",
                               label: "Pair \(name(pair[0])) and \(name(pair[1]))") {
                    onChange(on ? targets & ~mask : targets | mask)
                }
                .fixedSize()
                .frame(width: Self.pairWidth)
            }
        }
    }
}

/// A native checkbox that can show a dash for a half-selected pair.  SwiftUI's
/// mixed Toggle writes one channel at a time, so the second write would undo the first.
private struct CsPairCheckbox: NSViewRepresentable {
    let state: NSControl.StateValue
    let help: String
    let label: String
    let action: () -> Void

    final class Coordinator: NSObject {
        var action: () -> Void = {}
        @objc func clicked() { action() }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(checkboxWithTitle: "", target: context.coordinator, action: #selector(Coordinator.clicked))
        button.imagePosition = .imageOnly
        button.allowsMixedState = true
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.action = action
        button.state = state
        button.toolTip = help
        button.setAccessibilityLabel(label)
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
