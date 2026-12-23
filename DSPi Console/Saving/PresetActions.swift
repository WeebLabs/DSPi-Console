import AppKit

// Saving, copying, undoing and clearing presets, and what the app says about
// it.  The device decides what is unsaved (DeviceSaveState); the list of what
// changed is this app's own and may be incomplete.

// MARK: - What an undo would bring back

/// STORE.PRESET_UNDO: the last save or clear of a preset, while its earlier
/// version is still on the device.
struct PresetUndo: Equatable {
    enum Kind: UInt8 { case save = 1, clear = 2 }
    static let replyLength: UInt16 = 2

    var kind: Kind
    var slot: Int

    init(kind: Kind, slot: Int) { self.kind = kind; self.slot = slot }

    /// Nil when there is nothing to undo.
    init?(reply: Data) {
        let b = [UInt8](reply)
        guard b.count >= 2, let kind = Kind(rawValue: b[0]), b[1] < 10 else { return nil }
        self.init(kind: kind, slot: Int(b[1]))
    }

    var title: String { "Undo \(kind == .save ? "Save" : "Clear") of Preset \(slot + 1)…" }
}

// MARK: - Unsaved changes

/// The unsaved changes in words.
struct UnsavedChanges {
    var diff = PresetDiff(changes: [])
    /// Some were made before this app read the device, so it cannot list them.
    var predateApp = false
    /// Groups an automation changed.  Nil when none did, empty when unknown.
    var automatic: [String]?

    /// Nil when no automation changed the sound.
    var automaticText: String? {
        guard let automatic else { return nil }
        let what = automatic.isEmpty ? "the sound" : ListFormatter.localizedString(byJoining: automatic)
        return "An automation changed \(what). Saving keeps that in the preset too."
    }

    var text: String {
        var parts: [String] = []
        if diff.hasChanges {
            parts.append("The current preset has unsaved changes:\n\n\(diff.summary)")
            if predateApp { parts.append("There are also changes from before this app connected.") }
        } else if predateApp {
            parts.append("The current preset has unsaved changes from before this app connected.")
        } else {
            parts.append("The current preset has unsaved changes.")
        }
        if let automaticText { parts.append(automaticText) }
        parts.append("Save before continuing?")
        return parts.joined(separator: "\n\n")
    }

    /// The group a changed value belongs to, by its place in the parameter block.
    static func group(ofOffset offset: Int) -> String? {
        let starts: [(Int, String)] = [
            (BULK_BYPASS_OFFSET, "EQ bypass"), (BULK_LOUDNESS_OFFSET, "loudness"), (BULK_CROSSFEED_OFFSET, "crossfeed"),
            (BULK_CROSSPOINT_OFFSET, "the mixer"), (BULK_OUTPUTS_OFFSET, "output levels"), (BULK_DELAYS_OFFSET, "delays"),
            (BULK_PREAMP_OFFSET, "input levels"), (BULK_EQ_OFFSET, "filters"), (BULK_CROSSOVER_OFFSET, "crossovers"),
            (BULK_CHANNEL_NAMES_OFFSET, "channel names"), (BULK_LEVELLER_OFFSET, "the volume leveller"),
            (BULK_PSYBASS_OFFSET, "psychoacoustic bass"), (BULK_SUBHARM_OFFSET, "the subharmonic synthesizer"),
            (BULK_TUBE_OFFSET, "the tube preamp"), (BULK_SPATIAL_OFFSET, "the spatializer"), (BULK_UPMIX_OFFSET, "the upmixer"),
            (BULK_LINKS_OFFSET, "channel links"), (BULK_TONE_OFFSET, "tone"),
        ]
        guard offset < BULK_PRESET_RECALL_OFFSET else { return nil }
        return starts.last { $0.0 <= offset }?.1
    }
}

// MARK: - Actions

/// Everything here starts on the main thread and calls back on it.
enum PresetActions {

    /// Save Preset.  Asks first when an automation changed the sound.
    static func save(_ vm: DSPViewModel) {
        guard vm.isDeviceConnected else { return }
        if let text = vm.unsavedChanges.automaticText {
            let alert = NSAlert()
            alert.messageText = "Save \"\(vm.presetTitle(vm.activePresetSlot))\"?"
            alert.informativeText = text
            alert.addButton(withTitle: "Save")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        let title = vm.presetTitle(vm.activePresetSlot)
        store(vm) { if $0 { DeviceRefusal.notice.show("Saved \"\(title)\"", seconds: 3) } }
    }

    /// The save itself, with an alert when it fails.  `aborting` names what does
    /// not happen then.
    static func store(_ vm: DSPViewModel, aborting: String = "", then done: @escaping (Bool) -> Void) {
        let slot = vm.activePresetSlot
        DispatchQueue.global(qos: .userInitiated).async {
            let status = vm.saveActivePreset(slot)
            DispatchQueue.main.async {
                if status != PRESET_OK {
                    warn("Save Failed", "The preset could not be saved (\(presetFailureText(status)))."
                         + (aborting.isEmpty ? "" : " \(aborting)"))
                }
                done(status == PRESET_OK)
            }
        }
    }

    /// The live sound into another slot; the active preset stays active.
    static func copy(_ vm: DSPViewModel, to destination: Int) {
        let source = vm.activePresetSlot
        guard destination != source else { return }
        if vm.isPresetOccupied(destination) {
            let alert = NSAlert()
            alert.messageText = "Replace \"\(vm.presetTitle(destination))\"?"
            alert.informativeText = "Preset \(destination + 1) becomes a copy of \"\(vm.presetTitle(source))\" and keeps its name."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Replace")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        let copyNow = {
            DispatchQueue.global(qos: .userInitiated).async {
                if vm.presetNames[destination].isEmpty {
                    vm.setPresetName(slot: destination, name: "Preset \(destination + 1)")
                }
                let status = vm.copyPreset(from: source, to: destination)
                guard status != PRESET_OK else { return }
                DispatchQueue.main.async {
                    // A save makes its slot active, so the copy itself was made.
                    if vm.activePresetSlot == destination {
                        warn("Preset \(destination + 1) Is Now Active", "The copy was made, but \"\(vm.presetTitle(source))\" could not be loaded again (\(presetFailureText(status))).")
                    } else {
                        warn("Copy Failed", "The preset could not be copied (\(presetFailureText(status))).")
                    }
                }
            }
        }
        guard vm.hasUnsavedChanges || vm.hasAutomaticChanges else { return copyNow() }
        // The flash writes give a device switch time to land in between.
        let generation = vm.transport.generation
        switch PresetAlerts.showUnsavedChangesAlert(vm.unsavedChanges) {
        case .save:
            store(vm, aborting: "Nothing was copied.") { if $0, vm.transport.generation == generation { copyNow() } }
        case .discard:
            DispatchQueue.global(qos: .userInitiated).async {
                let status = vm.loadPreset(slot: source)
                guard vm.transport.generation == generation else { return }
                DispatchQueue.main.async { if status == PRESET_OK { copyNow() } else { loadFailed(status) } }
            }
        case .cancel:
            return
        }
    }

    /// Takes back the last save or clear.
    static func undo(_ vm: DSPViewModel) {
        guard vm.isDeviceConnected, let undo = vm.saving.presetUndo else { return }
        let alert = NSAlert()
        let isSave = undo.kind == .save
        alert.messageText = isSave ? "Undo the last save of \"\(vm.presetTitle(undo.slot))\"?" : "Bring back preset \(undo.slot + 1)?"
        var text = isSave ? "The preset goes back to what it was before that save, or to empty if that was its first. The version saved then is lost."
                          : "The preset comes back with its name, as it was before you cleared it."
        if undo.slot == vm.activePresetSlot {
            text += vm.hasUnsavedChanges ? " An earlier version is loaded at once, so your unsaved changes are lost too."
                                         : " An earlier version is loaded at once."
        }
        alert.informativeText = text
        alert.addButton(withTitle: isSave ? "Undo Save" : "Bring Back")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = vm.undoPreset(undo)
            DispatchQueue.main.async {
                switch result {
                case .done: break
                case .superseded: warn("Nothing Was Undone", "Another preset was saved or cleared in the meantime. Open the menu again to undo that instead.")
                case .failed: warn("Undo Failed", "The device did not bring the earlier version back.")
                }
            }
        }
    }

    static func loadFailed(_ status: UInt8) {
        warn("Load Failed", status == PRESET_ERR_CRC
             ? "The preset is damaged. Nothing was changed."
             : "The preset could not be loaded (\(presetFailureText(status))).")
    }

    static func warn(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
