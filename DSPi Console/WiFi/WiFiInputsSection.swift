//
//  WiFiInputsSection.swift
//  DSPi Console
//
//  Settings > Inputs: the Wi-Fi audio protocols as a list, then the auto switch
//  that governs all of them in its own group below.  Shape in
//  Documentation/wifi_device_ux_shape.md.
//

import SwiftUI

struct WiFiInputsSection: View {
    @ObservedObject var switches: WirelessSwitches
    /// True when the device is not on local USB: values show, every write is disabled.
    var readOnly: Bool
    var locked: Bool
    /// The Source picker's selection, which leads the device's live bits after a switch.
    var inputSource: Int?
    /// Holds the stream name edit until the Settings save bar writes it, as for the board name.
    @ObservedObject var saveCoordinator = SettingsSaveCoordinator.shared

    static let title = "Wi-Fi Inputs"
    static let listFooter = "Protocols that are on appear in the Source picker."
    static let footer = "These settings change only over USB."

    static let badgeSize: CGFloat = 28
    static let badgeGap: CGFloat = 10

    var body: some View {
        let model = switches.wifiInputs(inputSource: inputSource)
        if model.isShown {
            Section {
                if readOnly { WiredOnlyCaption() }
                ForEach(model.items.filter(\.isAvailable)) { protocolRow($0, model) }
                ForEach(model.items.filter { !$0.isAvailable }) { unavailableRow($0) }
            } header: {
                let saving = switches.wifiInputsWriting > 0 || switches.vbanNameWriting > 0
                RadioRows.sectionHeader(Self.title, icon: "wifi",
                                        loading: saving || model.items.contains(where: \.writeQueued)
                                            || switches.vbanName?.writeQueued == true)
                    .accessibilityValue(saving ? BluetoothInputSection.savingText : "")
            } footer: {
                if model.groupAutoSwitch == nil { footerText(Self.listFooter + " " + Self.footer) }
            }

            if let group = model.groupAutoSwitch {
                Section {
                    autoSwitchRow(group, model)
                } footer: {
                    footerText(Self.listFooter + " " + Self.footer)
                }
            }
        }
    }

    private func footerText(_ text: String) -> some View {
        Text(text).font(.caption2).foregroundColor(.secondary)
    }

    // MARK: Protocol list

    private func protocolRow(_ item: WiFiInputs.Item, _ model: WiFiInputs) -> some View {
        let status = item.status
        let refusal = switches.wifiInputsError.flatMap { $0.index == item.id ? $0.message : nil }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: Self.badgeGap) {
                ProtocolBadge(icon: item.proto.icon, state: item.enabled ? .on : .off)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 8) {
                        Text(item.proto.name).font(.body)
                        if let status { StatusPill(status: status) }
                    }
                    Text(item.proto.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Toggle("", isOn: Binding(get: { item.enabled },
                                         set: { on in switches.writeWiFiInputs(model.writes(enable: item.id, on)) }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .disabled(locked || !item.canToggle)
                    .help(readOnly ? DeviceLinkStatus.wiredOnlyHelp : item.locked ? item.lockMessage : "")
                    .accessibilityLabel(item.proto.name)
            }
            notes(item, status: status, refusal: refusal)
                .padding(.leading, Self.badgeSize + Self.badgeGap)
            if item.showsStreamName {
                streamName(item)
                    .padding(.leading, Self.badgeSize + Self.badgeGap)
                    .padding(.top, 4)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .contain)
        .accessibilityValue([status?.word, item.locked ? Self.inUseText(status) : status?.detail, refusal]
            .compactMap { $0 }.joined(separator: ", "))
    }

    @ViewBuilder
    private func notes(_ item: WiFiInputs.Item, status: WiFiInputs.Status?, refusal: String?) -> some View {
        if item.locked {
            Self.note(Self.inUseText(status), icon: "lock.fill")
        } else if let detail = status?.detail {
            RadioRows.detailText(detail)
        }
        if let refusal {
            Label(refusal, systemImage: "exclamationmark.triangle.fill")
                .font(.caption2)
                .foregroundColor(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// One quiet line per protocol this device cannot run, so the list still names every protocol
    /// without drawing controls that do nothing.  The description moves to the tooltip.
    private func unavailableRow(_ item: WiFiInputs.Item) -> some View {
        HStack(spacing: Self.badgeGap) {
            ProtocolBadge(icon: item.proto.icon, state: .unavailable)
            Text(item.proto.name).font(.body).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(item.availability.note ?? "")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .help(item.proto.detail)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.proto.name)
        .accessibilityValue("Unavailable, " + (item.availability.note ?? "").lowercased())
        .accessibilityHint(item.proto.detail)
    }

    // MARK: Stream name

    /// VBAN's own setting: which stream its auto switch takes.
    private func streamName(_ item: WiFiInputs.Item) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(WiFiInputs.streamNameLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                let stored = item.streamName ?? ""
                DraftNameField(name: saveCoordinator.vbanNameBinding(stored: stored),
                               edited: saveCoordinator.vbanNameEdit.map { $0 != stored } ?? false,
                               clearHelp: "Remove the stream name", width: 160, sanitize: VbanStreamName.sanitize)
                    .disabled(locked)
                    .help(readOnly ? DeviceLinkStatus.wiredOnlyHelp : "Up to \(VbanStreamName.maxLength) letters, digits or symbols")
            }
            if item.streamNameMissing {
                Label(WiFiInputs.streamNameMissingNote, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                RadioRows.detailText(WiFiInputs.streamNameNote)
            }
            if let error = switches.vbanNameError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Auto switch

    /// A behaviour of the whole list, so it sits apart from the protocols it governs.
    private func autoSwitchRow(_ group: WiFiInputs.GroupAutoSwitch, _ model: WiFiInputs) -> some View {
        Toggle(isOn: Binding(get: { group == .on },
                             set: { on in switches.writeWiFiInputs(model.writes(autoSwitch: on)) })) {
            // The same tile column as the list above, so both groups share one left edge.
            HStack(spacing: Self.badgeGap) {
                ProtocolBadge(icon: "arrow.triangle.swap", state: .off)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Auto Switch").font(.body)
                    Text(WiFiInputs.autoSwitchCaption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let mixed = model.autoSwitchMixedDetail {
                        Self.note(mixed, icon: "circle.lefthalf.filled")
                    } else if let scope = model.autoSwitchScope {
                        RadioRows.detailText(scope)
                    }
                }
            }
        }
        .toggleStyle(.switch)
        .padding(.vertical, 2)
        .disabled(locked)
        .help(readOnly ? DeviceLinkStatus.wiredOnlyHelp : "")
        .accessibilityLabel("Wi-Fi Inputs Auto Switch")
        .accessibilityValue(group == .mixed ? "Mixed" : "")
    }

    // MARK: Helpers

    /// A caption line led by a small inline symbol, so its text stays on the description's left edge.
    static func note(_ text: String, icon: String) -> some View {
        Text("\(Image(systemName: icon)) \(text)")
            .font(.caption2)
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// "In use as the input", with what the status adds ("switched here automatically").
    static func inUseText(_ status: WiFiInputs.Status?) -> String {
        guard let detail = status?.detail else { return "In use as the input" }
        return "In use as the input, " + detail.prefix(1).lowercased() + detail.dropFirst()
    }
}

/// The protocol's glyph on a small rounded tile, lit in the accent colour while the protocol is on.
private struct ProtocolBadge: View {
    enum State { case on, off, unavailable }
    var icon: String
    var state: State

    var body: some View {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(state == .on ? Color.accentColor.opacity(0.22) : Color.primary.opacity(state == .off ? 0.08 : 0.04))
            .overlay(
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(state == .on ? AnyShapeStyle(Color.accentColor)
                                     : state == .off ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
            )
            .frame(width: WiFiInputsSection.badgeSize, height: WiFiInputsSection.badgeSize)
            .accessibilityHidden(true)
    }
}

/// The live status as a dot and word on a faint capsule of the same tone.
private struct StatusPill: View {
    var status: WiFiInputs.Status

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(status.color).frame(width: 6, height: 6)
            Text(status.word)
                .font(.caption.weight(.medium))
                .foregroundStyle(status.tone == .quiet ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule(style: .continuous).fill(status.color.opacity(0.16)))
        .fixedSize()
    }
}
