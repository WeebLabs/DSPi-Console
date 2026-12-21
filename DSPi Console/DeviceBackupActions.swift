import AppKit
import UniformTypeIdentifiers

// File menu flows for "Back Up Device..." and "Restore Device from Backup...".
// The device work lives in DeviceBackupTransfer.swift.

extension FileMenuActions {

    /// Like `.dspipreset`, a dynamic type: the generated Info.plist has nowhere
    /// to declare a real UTI.
    private static var backupTypes: [UTType] {
        var types: [UTType] = []
        if let type = UTType(filenameExtension: DeviceBackup.fileExtension) { types.append(type) }
        types.append(.json)
        return types
    }

    // MARK: Back up

    static func backUpDevice() {
        let vm = AppState.shared.viewModel
        guard vm.isDeviceConnected else { return backupAlert("No device connected.", style: .warning) }
        guard !vm.platformName.isEmpty else {
            return backupAlert("Still identifying the device. Try again in a moment.", style: .warning)
        }

        // A backup is what flash holds.  Loading the other slots would throw
        // away anything unsaved, and capturing it would put settings in the
        // file that the device itself does not have.
        var unsaved: [String] = []
        if vm.hasUnsavedChanges { unsaved.append("the current preset") }
        let coordinator = SettingsSaveCoordinator.shared
        if coordinator.hasPendingChanges || coordinator.outputDirty { unsaved.append("device settings") }
        if vm.csStatus.dirty || coordinator.csDirty { unsaved.append("control surfaces") }

        let occupied = (0..<DeviceRestorePlanner.presetSlotCount).filter { vm.presetOccupied & UInt16(1 << $0) != 0 }
        if !occupied.isEmpty, !occupied.contains(vm.activePresetSlot) {
            unsaved.append("the current settings, which are not in a preset slot")
        }

        // In independent mode the master volume is stored apart from the
        // presets; compare it with the stored copy off the main thread.
        let checkMaster = vm.presetMasterVolumeMode == MASTER_VOLUME_MODE_INDEPENDENT
            && vm.transport.implements(VC.ROUTE.MASTER_VOLUME_SAVED, set: false) == true
        let live = vm.masterVolumeDB
        DispatchQueue.global(qos: .userInitiated).async {
            var masterUnsaved = false
            if checkMaster, let d = vm.transport.getData(VC.ROUTE.MASTER_VOLUME_SAVED, length: 4), d.count >= 4 {
                let saved = d.withUnsafeBytes { $0.loadUnaligned(as: Float.self) }
                masterUnsaved = abs(saved - live) > 0.05
            }
            DispatchQueue.main.async {
                if masterUnsaved { unsaved.append("the master volume") }
                guard unsaved.isEmpty else {
                    return backupAlert("""
                        There are unsaved changes to \(ListFormatter.localizedString(byJoining: unsaved)).

                        A backup holds what is stored on the device. Save or revert those changes first, \
                        then back up again.
                        """, style: .warning, title: "Back Up Device")
                }
                chooseBackupFile(vm: vm)
            }
        }
    }

    private static func chooseBackupFile(vm: DSPViewModel) {
        // Firmware from before CS_CHANNEL_MASK_CAPS has controls this build cannot read.
        if !vm.controlSurfacesSupported, vm.csCaps.capsVersion > 0 {
            let alert = NSAlert()
            alert.messageText = "Back Up Without Control Surfaces?"
            alert.informativeText = """
                This version of DSPi Console cannot read the control surfaces on the connected firmware, so \
                they would be missing from the backup. Updating the firmware keeps them, and they can be \
                backed up afterwards.
                """
            alert.addButton(withTitle: "Continue")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        let slotCount = vm.presetOccupied.nonzeroBitCount
        if slotCount > 1 {
            let alert = NSAlert()
            alert.messageText = "Back Up Device"
            alert.informativeText = """
                Each of the \(slotCount) stored presets is loaded in turn to read it, then the current \
                preset is loaded again. \(muteNote(vm))
                """
            alert.addButton(withTitle: "Continue")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }

        let panel = NSSavePanel()
        panel.title = "Back Up Device"
        let base = vm.deviceNameSupported && !vm.deviceName.isEmpty ? vm.deviceName : "DSPi"
        let day = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate])
        panel.nameFieldStringValue = "\(base) Backup \(day).\(DeviceBackup.fileExtension)"
        panel.allowedContentTypes = backupTypes
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let progress = ConfigurationProgressSheet()
        progress.begin("Reading device settings...")
        DeviceBackupCapture.run(vm: vm, progress: { progress.update($0, $1) }) { result in
            progress.end()
            switch result {
            case .failure(.locked):
                backupAlert("The backup was not made: \(DeviceLock.refusalMessage).", style: .warning)
            case .failure(.failed(let reason)):
                backupAlert("The backup was not made. \(reason)", style: .warning)
            case .success(let backup):
                do {
                    try DeviceBackupFile.encode(backup).write(to: url, options: .atomic)
                } catch {
                    return backupAlert("Failed to write file: \(error.localizedDescription)", style: .warning)
                }
                var lines = ["Saved \(backup.presets.count) preset\(backup.presets.count == 1 ? "" : "s") and the device settings."]
                lines.append("Wi-Fi network details and DSPi Link pairing are not part of a backup.")
                backupAlert(lines.joined(separator: "\n\n"), style: .informational, title: "Back Up Device")
            }
        }
    }

    /// The runtime mute is the firmware's user mute; boards without it play
    /// each slot in turn.
    private static func muteNote(_ vm: DSPViewModel) -> String {
        vm.transport.implements(VC.ROUTE.USER_MUTE, set: true) == false
            ? "This firmware cannot mute the outputs meanwhile, so turn the amplifier down first."
            : "The outputs are muted meanwhile."
    }

    // MARK: Restore

    static func restoreDeviceFromBackup() {
        let vm = AppState.shared.viewModel
        guard vm.isDeviceConnected else { return backupAlert("No device connected.", style: .warning) }
        guard !vm.platformName.isEmpty else {
            return backupAlert("Still identifying the device. Try again in a moment.", style: .warning)
        }

        let panel = NSOpenPanel()
        panel.title = "Restore Device from Backup"
        panel.allowedContentTypes = backupTypes
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let backup: DeviceBackup
        do {
            backup = try DeviceBackupFile.decode(try Data(contentsOf: url))
        } catch {
            return backupAlert(error.localizedDescription, style: .warning)
        }
        guard confirmRestore(backup, vm: vm) else { return }

        let progress = ConfigurationProgressSheet()
        progress.begin("Restoring...")
        let engine = DeviceRestoreEngine(backup: backup, vm: vm) { progress.update($0, $1) }
        engine.run { report in
            progress.end()
            showRestoreResult(report)
        }
    }

    private static func confirmRestore(_ backup: DeviceBackup, vm: DSPViewModel) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Restore Device from Backup"
        alert.alertStyle = .warning

        var provenance: [String] = []
        if let platform = backup.meta.platform, !platform.isEmpty { provenance.append(platform) }
        if let firmware = backup.meta.firmwareVersion, !firmware.isEmpty { provenance.append("firmware \(firmware)") }
        if let saved = ISO8601DateFormatter().date(from: backup.meta.savedUtc) {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            provenance.append(formatter.string(from: saved))
        }
        let count = DeviceRestorePlanner.presetOrder(backup).count
        var paragraphs: [String] = []
        let presets = "\(count) preset\(count == 1 ? "" : "s")"
        paragraphs.append(provenance.isEmpty ? "This backup holds \(presets)."
                                             : "Backed up from \(provenance.joined(separator: ", ")), with \(presets).")
        paragraphs.append("""
            Restoring overwrites the preset slots in the backup, the hardware I/O, control surfaces \
            and device settings. Audio is interrupted while it runs. Preset slots the backup does \
            not contain are left as they are.
            """)

        let platformDiffers = backup.meta.platform.map {
            !$0.isEmpty && $0.caseInsensitiveCompare(vm.platformName) != .orderedSame
        } ?? false
        let firmwareDiffers = backup.meta.firmwareVersion.map {
            !$0.isEmpty && $0 != PresetDocument.capture(from: vm).meta.firmwareVersion
        } ?? false
        if platformDiffers || firmwareDiffers {
            paragraphs.append("""
                The connected device runs \(vm.platformName)\(firmwareDiffers ? " with different firmware" : ""). \
                Settings it does not support are skipped and listed when the restore finishes.
                """)
        }
        if backup.isFromNewerSchema {
            paragraphs.append("This backup was made by a newer DSPi Console. Anything this version does not understand is skipped.")
        }
        if vm.transport.implements(VC.ROUTE.USER_MUTE, set: true) == false {
            paragraphs.append("This firmware cannot mute the outputs during the restore, so turn the amplifier down first.")
        }
        alert.informativeText = paragraphs.joined(separator: "\n\n")
        alert.addButton(withTitle: "Restore")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private static func showRestoreResult(_ report: DeviceRestoreReport) {
        if report.lockedOut {
            return backupAlert("Nothing was restored: \(DeviceLock.refusalMessage).", style: .warning)
        }
        var lines: [String] = []
        if let aborted = report.aborted {
            lines.append("The restore stopped early. \(aborted)")
        }
        let n = report.presetsRestored.count
        lines.append(n == 0 ? "No presets were restored."
                            : "Restored \(n) preset\(n == 1 ? "" : "s"): \(report.presetsRestored.joined(separator: ", ")).")
        if !report.settingsRestored.isEmpty {
            lines.append("Also restored: \(report.settingsRestored.joined(separator: ", ")).")
        }
        if !report.skipped.isEmpty {
            // Long lists would push the OK button off screen.
            let shown = report.skipped.prefix(25).map { "- \($0)" }
            var block = "Skipped:\n" + shown.joined(separator: "\n")
            if report.skipped.count > shown.count { block += "\n- and \(report.skipped.count - shown.count) more" }
            lines.append(block)
        }
        lines.append("Wi-Fi network details and DSPi Link pairing are not part of a backup and were left as they are.")
        backupAlert(lines.joined(separator: "\n\n"),
                    style: report.aborted == nil && report.skipped.isEmpty ? .informational : .warning,
                    title: "Restore Device from Backup")
    }

    private static func backupAlert(_ text: String, style: NSAlert.Style, title: String? = nil) {
        let alert = NSAlert()
        alert.messageText = title ?? (style == .warning ? "Error" : "Success")
        alert.informativeText = text
        alert.alertStyle = style
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
