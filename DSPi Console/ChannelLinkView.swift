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
        /// The change would leave the link with nothing to do.
        case unlink(at: Int, String)
    }

    @State private var editing: Int?
    @State private var creating = false
    /// The channels ticked for a new link, or nil until one is changed.
    @State private var picked: UInt16?
    @State private var question: Question?
    @State private var choosingBands = false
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
        .padding(12)
        .frame(width: 260)
        .onDisappear { commitName() }
    }

    // MARK: New link

    @ViewBuilder
    private var newPage: some View {
        // A first link is nearly always the stereo pair, so its partner starts ticked.
        let partner = holding.isEmpty ? vm.stereoPartner(of: channel) : nil
        let choices = vm.linkableChannels(with: channel)
        let selection = (picked ?? csTargetMask(partner.map { [$0] } ?? [])) | csTargetMask([channel])
        Text("Link \(vm.linkChannelName(channel))").font(.headline)
        if choices.count < 2 {
            Text(isInput ? "There is no other active input to link." : "There is no other enabled output to link.")
                .font(.callout).foregroundColor(.secondary)
        } else {
            section("Channels") {
                channelGrid(choices, selected: selection, locked: channel) { picked = $0 }
            }
            HStack {
                if creating { Button("Back") { creating = false; picked = nil } }
                Spacer()
                Button("Link") { make(selection) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selection.nonzeroBitCount < 2)
            }
        }
    }

    private func make(_ channels: UInt16) {
        guard let index = vm.channelLinks.freeIndex else { return }
        creating = false
        picked = nil
        editing = index
        commit(vm.channelLinks.starting(channels, input: isInput), at: index)
    }

    // MARK: Edit

    @ViewBuilder
    private func editPage(_ index: Int) -> some View {
        let link = vm.channelLinks[index]
        let differs = vm.linkMismatch(link)
        HStack(spacing: 8) {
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
            if holding.count > 1 {
                Menu {
                    Picker("", selection: Binding(get: { index }, set: { commitName(); editing = $0; showName($0) })) {
                        ForEach(holding, id: \.self) { Text(vm.linkTitle(vm.channelLinks[$0])).tag($0) }
                    }
                    .labelsHidden()
                    .pickerStyle(.inline)
                } label: { Image(systemName: "chevron.up.chevron.down").contentShape(Rectangle()) }
                    .menuStyle(.button)
                    .buttonStyle(.borderless)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("This channel is in \(holding.count) links. Choose which one to show.")
                    .accessibilityLabel("Choose Link")
            }
            Button { commitName(); creating = true } label: { Image(systemName: "plus") }
                .buttonStyle(.borderless)
                .disabled(vm.channelLinks.freeIndex == nil)
                .help(vm.channelLinks.freeIndex == nil ? "All \(ChannelLinkTable.count) links are in use" : "Add another link for this channel")
                .accessibilityLabel("Add Link")
        }

        if !differs.isEmpty {
            note("The channels have different \(differs.list(input: isInput)).") {
                Button("Match…") { ask(.keep(link, at: index, differs)) }
            }
        }

        section("Channels") {
            channelGrid(vm.linkableChannels(with: channel, including: link.channels), selected: link.channels, locked: nil) { channels in
                guard channels.nonzeroBitCount > 1 else {
                    ask(.unlink(at: index, "A link needs at least two channels."))
                    return
                }
                var next = link
                next.channels = channels
                commit(next, at: index)
            }
        }

        section("Shared settings") {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(LinkSettings.ordered.filter((isInput ? LinkSettings.inputs : .outputs).contains), id: \.self) {
                    settingRow($0, link: link, index: index)
                }
                if !isInput, vm.firmwareSupportsLimiter { limiterRow(link) }
            }
        }

        HStack {
            Button("Unlink", role: .destructive) {
                unlink(index)
            }
            .help("Every channel keeps its current settings")
            Spacer()
            Button("Done") { commitName(); close() }.keyboardShortcut(.defaultAction)
        }
    }

    private func unlink(_ index: Int) {
        nameFocused = false
        vm.setChannelLinks(vm.channelLinks.placing(ChannelLink(), at: index))
        close()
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

    /// Every setting is one row of one height, with its detail inline, so turning
    /// one on never moves the rest.
    private func row<Detail: View>(_ title: String, isOn: Binding<Bool>,
                                   @ViewBuilder detail: () -> Detail) -> some View {
        HStack(spacing: 10) {
            Text(title)
            Spacer(minLength: 0)
            detail().font(.callout).foregroundColor(.secondary).lineLimit(1)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .accessibilityLabel(title)
        }
        .frame(height: 26)
    }

    private func detailLabel(_ text: String) -> some View {
        HStack(spacing: 4) {
            Text(text)
            Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
        }
        .contentShape(Rectangle())
    }

    private func settingRow(_ setting: LinkSettings, link: ChannelLink, index: Int) -> some View {
        let on = link.settings.contains(setting)
        return row(setting.title(input: isInput),
                   isOn: Binding(get: { on }, set: { set(setting, $0, link: link, index: index) })) {
            if on, LinkSettings.keepable.contains(setting) {
                keepMenu(setting, link: link, index: index)
            } else if on, setting == .eq {
                // Always as wide as the longest summary: the popover is centred on this
                // button and would shift sideways as bands are switched.
                Button { choosingBands.toggle() } label: {
                    ZStack(alignment: .trailing) {
                        detailLabel("\(ChannelLink.shownBands - 1) of \(ChannelLink.shownBands) bands").hidden()
                        detailLabel(bandSummary(link))
                    }
                    .monospacedDigit()
                }
                    .buttonStyle(.plain)
                    .help("Choose which bands are shared")
                    .popover(isPresented: $choosingBands, arrowEdge: .bottom) {
                        bandPicker(vm.channelLinks[index], index: index).padding(10).frame(width: 290)
                    }
            }
        }
    }

    private func bandSummary(_ link: ChannelLink) -> String {
        let bands = (0..<ChannelLink.shownBands).filter { link.shares(.eq, band: $0) }
        if bands.count == ChannelLink.shownBands { return "All bands" }
        return bands.count == 1 ? "Band \(bands[0] + 1)" : "\(bands.count) of \(ChannelLink.shownBands) bands"
    }

    private func keepMenu(_ setting: LinkSettings, link: ChannelLink, index: Int) -> some View {
        let keeps = link.keep.contains(setting)
        return Menu {
            Picker("", selection: Binding(get: { keeps }, set: { keep in
                var next = link
                if keep { next.keep.insert(setting) } else { next.keep.remove(setting) }
                commit(next, at: index)
            })) {
                Text("Keep differences").tag(true)
                Text("Same value").tag(false)
            }
            .labelsHidden()
            .pickerStyle(.inline)
        } label: { detailLabel(keeps ? "Keep differences" : "Same value") }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(keeps ? "The channels move together. Option-drag a slider to move one channel alone."
                        : "Every channel has the same value.")
            .accessibilityLabel("\(setting.title(input: isInput)) sharing")
            .accessibilityValue(keeps ? "Keep differences" : "Same value")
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
        change(next, at: index)
    }

    /// Stores `next`, or asks when it shares nothing any more, which would remove the link.
    private func change(_ next: ChannelLink, at index: Int) {
        var next = next
        next.tidy()
        guard next.isActive else {
            ask(.unlink(at: index, "A link needs at least one shared setting."))
            return
        }
        commit(next, at: index)
    }

    private func bandPicker(_ link: ChannelLink, index: Int) -> some View {
        HStack(spacing: 3) {
            ForEach(0..<ChannelLink.shownBands, id: \.self) { band in
                let on = link.shares(.eq, band: band)
                Button {
                    var next = link
                    next.setBand(band, !on)
                    change(next, at: index)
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
        return row("Limiter", isOn: Binding(get: { on }, set: { link in
            SettingsSaveCoordinator.shared.beginOutputEdit()
            for output in outputs { vm.setLimiterLinkGroup(output: output, link ? group ?? 0 : 0) }
        })) {
            if on { Text(limiterLinkGroupName(groups[0])) } else if group == nil { Text("No free group") }
        }
        .disabled(!on && group == nil)
        .help(group == nil ? "All four limiter groups are in use"
                           : "The outputs share gain reduction. Saved with the output configuration, not the preset.")
    }

    // MARK: Questions

    /// The question replaces the edit page, so a name still being typed is saved first
    /// and the band popover closed, or it would reopen on return.
    private func ask(_ next: Question) {
        commitName()
        choosingBands = false
        question = next
    }

    /// Stores `link`, asking first when it would take settings from another link or
    /// has to overwrite some channels.
    private func commit(_ link: ChannelLink, at index: Int, moving: Bool = false) {
        var link = link
        // A name still being typed would be lost with the field when a question replaces it.
        if question == nil, current == index, nameIndex == index { link.name = name.trimmingCharacters(in: .whitespaces) }
        question = nil
        let old = vm.channelLinks[index]
        if !moving, !vm.channelLinks.conflicts(link, at: index).links.isEmpty {
            ask(.move(link, at: index))
            return
        }
        let grows = link.channels & ~old.channels != 0 || !link.identical.isSubset(of: old.identical)
            || link.eqBands & ~old.eqBands != 0
        let differs = grows ? vm.linkMismatch(link) : []
        if differs.isEmpty {
            vm.setChannelLinks(vm.channelLinks.placing(link, at: index))
        } else {
            ask(.keep(link, at: index, differs))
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
        case let .unlink(index, reason):
            Text("Remove this link?").font(.headline)
            Text("\(reason) Every channel keeps its current settings.")
                .font(.callout).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Cancel") { self.question = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Unlink", role: .destructive) { unlink(index) }
            }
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

    private func channelGrid(_ channels: [Int], selected: UInt16, locked: Int?,
                             set: @escaping (UInt16) -> Void) -> some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible())], alignment: .leading, spacing: 6) {
            ForEach(channels, id: \.self) { ch in
                let bit = csTargetMask([ch]), on = selected & bit != 0
                Toggle(isOn: Binding(get: { on }, set: { set($0 ? selected | bit : selected & ~bit) })) {
                    Text(vm.linkChannelName(ch)).lineLimit(1).truncationMode(.middle)
                }
                .toggleStyle(.checkbox)
                .disabled(ch == locked)
                .help(vm.linkChannelName(ch))
            }
        }
    }
}
