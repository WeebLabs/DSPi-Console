import SwiftUI

/// The link control above the graph: whether the open channel is linked, and the
/// way in to change it.  Sized like the device picker at the other end of the row.
struct ChannelLinkControl: View {
    @ObservedObject var vm: DSPViewModel
    let channel: Int

    @State private var isOpen = false
    @State private var hovering = false

    private var holding: [Int] { vm.channelLinks.holding(channel) }
    private var mismatched: Bool { holding.contains { !vm.linkMismatch(vm.channelLinks[$0]).isEmpty } }

    var body: some View {
        let linked = !holding.isEmpty
        Button { isOpen.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: "link")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(!linked ? .secondary : mismatched ? .orange : .accentColor)
                Text(linked ? "Linked" : "Link")
                    .font(.system(size: NSFont.smallSystemFontSize))
                    .foregroundColor(linked || hovering || isOpen ? .primary : .secondary)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(hovering || isOpen ? 0.1 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The label, not its hover fill, lines up with the graph's edge.
        .padding(.leading, -7)
        .fixedSize()
        .onHover { hovering = $0 }
        .disabled(!vm.isDeviceReady)
        .help(helpText)
        .accessibilityLabel(linked ? "Linked" : "Link")
        .accessibilityHint(helpText)
        .popover(isPresented: $isOpen, arrowEdge: .bottom) {
            ChannelLinkPanel(vm: vm, channel: channel) { isOpen = false }
        }
        .onChange(of: channel) { _ in isOpen = false }
    }

    private var helpText: String {
        guard !holding.isEmpty else { return "Link this channel with others so they share settings" }
        let names = "Linked with \(vm.linkChannelList(vm.channelLinks.partners(of: channel)))"
        return mismatched ? names + ". Some shared settings don't match." : names
    }
}

/// The control's popover: makes a link, or edits the ones this channel is in.
struct ChannelLinkPanel: View {
    @ObservedObject var vm: DSPViewModel
    @ObservedObject private var limiter: LimiterParameters
    let channel: Int
    let close: () -> Void

    private enum Question {
        /// Another link holds something this one would take.
        case move(ChannelLink, at: Int)
        /// Settings to be held identical differ.
        case keep(ChannelLink, at: Int, LinkSettings)
    }

    @State private var editing: Int?
    @State private var creating = false
    @State private var picked: UInt16 = 0
    @State private var question: Question?
    @State private var name = ""
    /// The link `name` was read from, so it is never saved to another.
    @State private var nameIndex: Int?
    @FocusState private var nameFocused: Bool

    init(vm: DSPViewModel, channel: Int, close: @escaping () -> Void) {
        self.vm = vm
        self.limiter = vm.limiter
        self.channel = channel
        self.close = close
    }

    private var isInput: Bool { vm.isLinkInput(channel) }
    private var holding: [Int] { vm.channelLinks.holding(channel) }
    /// The link shown, or nil on the page that makes one.
    private var current: Int? {
        guard !creating else { return nil }
        return editing.flatMap { holding.contains($0) ? $0 : nil } ?? holding.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let question {
                questionPage(question)
            } else if let index = current {
                editPage(index)
            } else {
                newPage
            }
        }
        .padding(14)
        .frame(width: 330)
        .onDisappear { commitName() }
    }

    // MARK: New link

    @ViewBuilder
    private var newPage: some View {
        let partner = vm.stereoPartner(of: channel)
        let choices = vm.linkableChannels(with: channel)
        let selection = picked | csTargetMask([channel])
        Text("Link \(vm.linkChannelName(channel))").font(.headline)
        if choices.count < 2 {
            Text(isInput ? "There is no other active input to link." : "There is no other enabled output to link.")
                .font(.callout).foregroundColor(.secondary)
        } else {
            if let partner, holding.isEmpty {
                Button { make(csTargetMask([channel, partner])) } label: {
                    Text("Link with \(vm.linkChannelName(partner))").lineLimit(1).frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
            }
            section(partner != nil && holding.isEmpty ? "Or choose channels" : "Channels") {
                channelGrid(choices, selected: selection, showGain: false, locked: channel) { picked = $0 }
            }
        }
        HStack {
            if creating { Button("Back") { creating = false } }
            Spacer()
            Button("Link") { make(selection) }.disabled(selection.nonzeroBitCount < 2)
        }
    }

    private func make(_ channels: UInt16) {
        guard let index = vm.channelLinks.freeIndex else { return }
        creating = false
        picked = 0
        editing = index
        commit(vm.channelLinks.starting(channels, input: isInput), at: index)
    }

    // MARK: Edit

    @ViewBuilder
    private func editPage(_ index: Int) -> some View {
        let link = vm.channelLinks[index]
        let differs = vm.linkMismatch(link)
        HStack(spacing: 6) {
            if holding.count > 1 {
                Picker("", selection: Binding(get: { index }, set: { commitName(); editing = $0; showName($0) })) {
                    ForEach(holding, id: \.self) { Text(vm.linkTitle(vm.channelLinks[$0])).tag($0) }
                }
                .labelsHidden()
                .help("The links this channel is in")
            } else {
                Text("Link").font(.headline)
            }
            Spacer(minLength: 8)
            Button { commitName(); creating = true } label: { Image(systemName: "plus") }
                .buttonStyle(.borderless)
                .disabled(vm.channelLinks.freeIndex == nil)
                .help(vm.channelLinks.freeIndex == nil ? "All \(ChannelLinkTable.count) links are in use" : "Add another link for this channel")
                .accessibilityLabel("Add Link")
        }

        TextField("Name", text: $name, prompt: Text(vm.linkChannelList(link.channels)))
            .textFieldStyle(.roundedBorder)
            .labelsHidden()
            .focused($nameFocused)
            .help("The link's name, up to \(ChannelLink.nameSize - 1) characters. Leave it empty to use the channel names.")
            .onAppear { showName(index) }
            .onChange(of: index) { showName($0) }
            .onChange(of: link.name) { if !nameFocused { name = $0 } }
            .onChange(of: name) { let cut = csTruncated($0, bytes: ChannelLink.nameSize - 1); if cut != $0 { name = cut } }
            .onChange(of: nameFocused) { if !$0 { commitName() } }
            .onSubmit { commitName() }

        if !differs.isEmpty {
            note("Doesn't match. The channels have different \(differs.list(input: isInput)).") {
                Button("Match…") { question = .keep(link, at: index, differs) }
            }
        }

        section("Channels") {
            channelGrid(vm.linkableChannels(with: channel, including: link.channels), selected: link.channels,
                        showGain: link.settings.contains(.gain), locked: nil) { channels in
                var next = link
                next.channels = channels
                commit(next, at: index)
            }
        }

        section("Shared settings") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(LinkSettings.ordered.filter((isInput ? LinkSettings.inputs : .outputs).contains), id: \.self) {
                    settingRow($0, link: link, index: index)
                }
                if !isInput, vm.firmwareSupportsLimiter { limiterRow(link) }
            }
        }

        HStack {
            Button("Unlink", role: .destructive) {
                nameFocused = false
                vm.setChannelLinks(vm.channelLinks.placing(ChannelLink(), at: index))
                close()
            }
            .help("Every channel keeps its current settings")
            Spacer()
            Button("Done") { commitName(); close() }.keyboardShortcut(.defaultAction)
        }
    }

    private func showName(_ index: Int) {
        name = vm.channelLinks[index].name
        nameIndex = index
    }

    private func commitName() {
        guard let index = current, index == nameIndex, question == nil else { return }
        var link = vm.channelLinks[index]
        let text = name.trimmingCharacters(in: .whitespaces)
        guard link.isActive, link.name != text else { return }
        link.name = text
        vm.setChannelLinks(vm.channelLinks.placing(link, at: index))
    }

    private func settingRow(_ setting: LinkSettings, link: ChannelLink, index: Int) -> some View {
        let on = link.settings.contains(setting)
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(setting.title(input: isInput))
                Spacer()
                Toggle("", isOn: Binding(get: { on }, set: { set(setting, $0, link: link, index: index) }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .accessibilityLabel(setting.title(input: isInput))
            }
            if on, LinkSettings.keepable.contains(setting) {
                Toggle("Keep differences between channels", isOn: Binding(
                    get: { link.keep.contains(setting) },
                    set: { keep in
                        var next = link
                        if keep { next.keep.insert(setting) } else { next.keep.remove(setting) }
                        commit(next, at: index)
                    }))
                    .toggleStyle(.checkbox)
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .help(link.keep.contains(setting)
                          ? "The channels move together. Option-drag a slider to move one channel alone."
                          : "Every channel has the same value.")
            }
            if on, setting == .eq { bandPicker(link, index: index) }
        }
    }

    private func set(_ setting: LinkSettings, _ on: Bool, link: ChannelLink, index: Int) {
        var next = link
        if on {
            next.settings.insert(setting)
            if setting == .eq { next.eqBands = ChannelLink.allBands }
            next.keep.formUnion(setting.intersection(.keepable))
        } else {
            next.settings.remove(setting)
        }
        next.tidy()
        // Turning off the last setting would delete the link; Unlink does that.
        guard next.isActive else { return }
        commit(next, at: index)
    }

    private func bandPicker(_ link: ChannelLink, index: Int) -> some View {
        HStack(spacing: 3) {
            ForEach(0..<ChannelLink.shownBands, id: \.self) { band in
                let on = link.shares(.eq, band: band)
                Button {
                    var next = link
                    next.setBand(band, !on)
                    guard next.eqBands != 0 else { return }
                    commit(next, at: index)
                } label: {
                    Text("\(band + 1)")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(on ? .primary : .secondary)
                        .frame(maxWidth: .infinity, minHeight: 20)
                        .background(RoundedRectangle(cornerRadius: 4)
                            .fill(on ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.06)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(on ? "Band \(band + 1) is shared" : "Band \(band + 1) is separate on each channel")
                .accessibilityLabel("Band \(band + 1)")
                .accessibilityValue(on ? "Shared" : "Separate")
            }
        }
    }

    // MARK: Limiter

    /// The limiter keeps its own groups, saved with the output configuration, because
    /// they share gain reduction too.  This row sets the group for the link's outputs.
    private func limiterRow(_ link: ChannelLink) -> some View {
        let outputs = link.list.map { $0 - vm.chOut1 }.filter { limiter.outputs.indices.contains($0) }
        let groups = outputs.map { limiter.outputs[$0].linkGroup }
        let on = groups.first.map { g in g != 0 && groups.allSatisfy { $0 == g } } ?? false
        let used = Set(limiter.outputs.prefix(vm.numOutputChannels).map(\.linkGroup))
        let group = groups.first { $0 != 0 } ?? (1...4).first { !used.contains($0) }
        return HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text("Limiter")
                Text(on ? "\(limiterLinkGroupName(groups[0])), shares gain reduction"
                        : group == nil ? "All four limiter groups are in use" : "Saved with the output configuration")
                    .font(.caption).foregroundColor(.secondary)
            }
            Spacer()
            Toggle("", isOn: Binding(get: { on }, set: { link in
                SettingsSaveCoordinator.shared.beginOutputEdit()
                for output in outputs { vm.setLimiterLinkGroup(output: output, link ? group ?? 0 : 0) }
            }))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
            .disabled(!on && group == nil)
            .accessibilityLabel("Limiter")
        }
    }

    // MARK: Questions

    /// Stores `link`, asking first when it would take settings from another link or
    /// has to overwrite some channels.
    private func commit(_ link: ChannelLink, at index: Int, moving: Bool = false) {
        var link = link
        // A name still being typed would be lost with the field when a question replaces it.
        if question == nil, current == index, nameIndex == index { link.name = name.trimmingCharacters(in: .whitespaces) }
        question = nil
        let old = vm.channelLinks[index]
        if !moving, !vm.channelLinks.conflicts(link, at: index).links.isEmpty {
            question = .move(link, at: index)
            return
        }
        let grows = link.channels & ~old.channels != 0 || !link.identical.isSubset(of: old.identical)
            || link.eqBands & ~old.eqBands != 0
        let differs = grows ? vm.linkMismatch(link) : []
        if differs.isEmpty {
            vm.setChannelLinks(vm.channelLinks.placing(link, at: index))
        } else {
            question = .keep(link, at: index, differs)
        }
    }

    @ViewBuilder
    private func questionPage(_ question: Question) -> some View {
        switch question {
        case let .move(link, index):
            let clash = vm.channelLinks.conflicts(link, at: index)
            let names = clash.links.map { vm.linkTitle(vm.channelLinks[$0]) }
            Text("Already linked").font(.headline)
            Text("\(clash.settings.list(input: isInput)) \(clash.settings.rawValue.nonzeroBitCount > 1 ? "are" : "is") shared in "
                 + "\(ListFormatter.localizedString(byJoining: names)). A setting can follow only one link at a time.")
                .font(.callout).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Cancel") { self.question = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Move to This Link") { commit(link, at: index, moving: true) }.keyboardShortcut(.defaultAction)
            }
        case let .keep(link, index, differs):
            Text("Which channel should they match?").font(.headline)
            Text("The channels have different \(differs.list(input: isInput)). The one you pick is copied to the "
                 + (link.channels.nonzeroBitCount > 2 ? "others." : "other.")
                 + (link.keep.contains(.gain) && link.settings.contains(.gain)
                    ? " \(LinkSettings.gain.title(input: isInput)) differences stay as they are." : ""))
                .font(.callout).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 6) {
                ForEach(link.list, id: \.self) { ch in
                    Button {
                        self.question = nil
                        vm.setChannelLinks(vm.channelLinks.placing(link, at: index), match: (index, ch))
                    } label: {
                        Text("Keep \(vm.linkChannelName(ch))").lineLimit(1).frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                }
            }
            Button("Cancel") { self.question = nil }.keyboardShortcut(.cancelAction)
        }
    }

    // MARK: Parts

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption).foregroundColor(.secondary)
            content()
        }
    }

    private func note<Action: View>(_ text: String, @ViewBuilder _ action: () -> Action) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").font(.caption).foregroundColor(.orange)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            action().controlSize(.small)
        }
    }

    private func channelGrid(_ channels: [Int], selected: UInt16, showGain: Bool, locked: Int?,
                             set: @escaping (UInt16) -> Void) -> some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible())], alignment: .leading, spacing: 6) {
            ForEach(channels, id: \.self) { ch in
                let bit = csTargetMask([ch]), on = selected & bit != 0
                HStack(spacing: 4) {
                    Toggle(isOn: Binding(get: { on }, set: { set($0 ? selected | bit : selected & ~bit) })) {
                        Text(vm.linkChannelName(ch)).lineLimit(1).truncationMode(.middle)
                    }
                    .toggleStyle(.checkbox)
                    .disabled(ch == locked)
                    .help(vm.linkChannelName(ch))
                    Spacer(minLength: 0)
                    if showGain, on {
                        Text(String(format: "%.1f dB", vm.linkGain(ch)))
                            .font(.caption.monospacedDigit()).foregroundColor(.secondary).fixedSize()
                    }
                }
            }
        }
    }
}
