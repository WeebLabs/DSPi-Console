import SwiftUI

/// The Settings window's foot: what the device is doing about the changes, a way
/// back, and a way not to wait.
struct DeviceSaveBar: View {
    @ObservedObject var saving: DeviceSaving
    @ObservedObject var history = SettingsHistory.shared
    var outputName: (Int) -> String
    /// False on pages whose edits have no undo step: the button would take
    /// back an earlier edit made on another page.
    var offersUndo = true
    /// The active preset, on a page whose changes it holds when it has its own wiring.
    var wiringPreset: String?
    var savePreset: () -> Void = {}

    private var showsWiring: Bool { wiringPreset != nil && saving.wiringIsPresets }

    var body: some View {
        VStack(spacing: 0) {
            if let wiringPreset, showsWiring {
                PresetWiringRow(title: wiringPreset, hasUnsavedChanges: saving.soundChanged, save: savePreset)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                Divider().opacity(0.6)
            }
            if !saving.temporary.isEmpty {
                TemporaryChangesRow(saving: saving, outputName: outputName)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                Divider().opacity(0.6)
            }
            HStack(spacing: 8) {
                statusLine
                Spacer(minLength: 8)
                if history.isUndoing { ProgressView().controlSize(.small) }
                if offersUndo, let last = history.entries.last {
                    Button("Undo") { history.undo() }
                        .disabled(!history.canUndo)
                        .help("Put back the last change to the \(last.subject)")
                }
                if saving.status?.canSaveNow == true {
                    Button(saving.status == .failed ? "Try Again" : "Save Now") { saving.saveNow() }
                        .help(DeviceSaveCopy.saveNow)
                }
            }
            .controlSize(.small)
            // The buttons come and go; the bar keeps its height.
            .frame(minHeight: 20)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .background(.bar)
        .overlay(alignment: .top) {
            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5)
        }
        .animation(.easeOut(duration: 0.18), value: saving.temporary)
    }

    @ViewBuilder
    private var statusLine: some View {
        if let status = saving.status {
            HStack(spacing: 8) {
                SaveStatusIcon(status: status)
                VStack(alignment: .leading, spacing: 1) {
                    Text(showsWiring && status == .saved ? "Device settings saved" : status.title)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(status == .saved ? .secondary : .primary)
                    if status == .failed {
                        Text(status.detail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .help(showsWiring && status == .saved ? "" : status.detail)
            .accessibilityElement(children: .combine)
        } else {
            Label("Update the firmware to have the device save its settings", systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }
}

enum DeviceSaveCopy {
    static let saveNow = "Save without waiting. Audio is muted for a moment."
    static let keep = "Store these settings on the device"
    static let discard = "Go back to the stored settings"
}

struct SaveStatusIcon: View {
    let status: SaveStatus

    var body: some View {
        Image(systemName: name)
            .font(.system(size: 12))
            .foregroundStyle(tint)
            .frame(width: 16)
            .accessibilityHidden(true)
    }

    private var name: String {
        switch status {
        case .failed:    return "exclamationmark.triangle.fill"
        case .atSilence: return "clock"
        case .held, .saving: return "arrow.down.circle"
        case .saved:     return "checkmark.circle"
        }
    }

    private var tint: Color { status == .failed ? .orange : .secondary }
}

/// Settings that a knob or an automation changed, with the choice to keep them.
struct TemporaryChangesRow: View {
    @ObservedObject var saving: DeviceSaving
    var outputName: (Int) -> String
    /// Where the change is already in view, naming it again is noise.
    var namesSubject = true

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: saving.temporary.byAutomation ? "bolt" : "dial.medium")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 16)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption)
                Text("Lasts until the device restarts, unless you keep it.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            Button("Discard") { saving.undoTemporary() }.help(DeviceSaveCopy.discard)
            Button("Keep") { saving.keepTemporary() }.help(DeviceSaveCopy.keep)
        }
        .controlSize(.small)
    }

    private var title: String {
        let by = saving.temporary.byAutomation ? "hanged by an automation" : "hanged by a control"
        return namesSubject ? saving.temporary.subject(outputName: outputName) + " c" + by : "C" + by
    }
}

/// The main window's reminder.  Only for what would be lost with the power off
/// and what went wrong; a waiting volume is not worth a glance.
struct DeviceSaveReminder: View {
    @ObservedObject var saving: DeviceSaving
    var outputName: (Int) -> String
    @State private var showsDetail = false

    var body: some View {
        if let label {
            Button { showsDetail = true } label: {
                Label(label.text, systemImage: label.icon)
                    .font(.caption)
                    .foregroundStyle(saving.status == .failed ? .orange : .secondary)
            }
            .buttonStyle(.borderless)
            .help("Show details")
            .popover(isPresented: $showsDetail, arrowEdge: .bottom) { detail }
            .transition(.opacity)
        }
    }

    private var label: (text: String, icon: String)? {
        if saving.status == .failed { return ("Not saved", "exclamationmark.triangle.fill") }
        if !saving.temporary.isEmpty {
            return ("Temporary change", saving.temporary.byAutomation ? "bolt" : "dial.medium")
        }
        return saving.deviceWaitsForSilence ? ("Not saved yet", "clock") : nil
    }

    var detail: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let status = saving.status, status.canSaveNow {
                VStack(alignment: .leading, spacing: 2) {
                    Text(status.title).font(.callout.weight(.medium))
                    Text(status.detail).font(.caption).foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                Button(status == .failed ? "Try Again" : "Save Now") {
                    saving.saveNow()
                    showsDetail = false
                }
                .controlSize(.small)
                .help(DeviceSaveCopy.saveNow)
            }
            if !saving.temporary.isEmpty {
                if saving.status?.canSaveNow == true { Divider() }
                TemporaryChangesRow(saving: saving, outputName: outputName)
            }
        }
        .padding(14)
        .frame(width: 340, alignment: .leading)
    }
}

/// A name that is stored on the device when the field is left.  Escape puts the
/// stored name back.
struct CommitNameField: View {
    let stored: String
    let clearHelp: String
    var width: CGFloat = 190
    var sanitize: (String) -> String = DSPViewModel.sanitizeInputSourceName
    let commit: (String) -> Void
    @FocusState private var focused: Bool
    /// The field's own text.  A focused NSTextField ignores a binding that
    /// rewrites what was typed, so the filtering has to write back here.
    @State private var text = ""
    /// The connection the text was typed for.  Another device must not get it.
    @State private var generation: UInt64 = 0
    private var currentGeneration: UInt64 { AppState.shared.transport.generation }

    var body: some View {
        HStack(spacing: 4) {
            TextField("Name", text: $text, prompt: Text("Add a name"))
                .textFieldStyle(.plain)
                .labelsHidden()
                .focused($focused)
                .onSubmit { focused = false }
                .onExitCommand { text = stored; focused = false }
            Button { generation = currentGeneration; text = ""; store() } label: {
                Image(systemName: "xmark.circle.fill").font(.system(size: 11))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.tertiary)
            .help(clearHelp)
            .accessibilityLabel(clearHelp)
            .opacity(text.isEmpty ? 0 : 1)
            .disabled(text.isEmpty)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(width: width)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(focused ? 0.09 : 0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(focused ? 0.7 : 0), lineWidth: 1)
        )
        .animation(.easeOut(duration: 0.12), value: focused)
        .onAppear { text = stored }
        .onChange(of: text) { _, typed in
            let clean = sanitize(typed)
            if clean != typed { text = clean }
        }
        .onChange(of: focused) { _, now in if now { generation = currentGeneration } else { store() } }
        .onDisappear { store() }
        // A rename from elsewhere, an undo or another device.
        .onChange(of: stored) { _, new in text = new }
    }

    private func store() {
        guard generation == currentGeneration else { text = stored; return }
        let name = sanitize(text).trimmingCharacters(in: .whitespaces)
        if name != text { text = name }
        if name != stored { commit(name) }
    }
}
