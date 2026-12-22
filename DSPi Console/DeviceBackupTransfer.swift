import Foundation
import Combine

// Moving a whole device between the hardware and a `DeviceBackup`.
//
// Backup reads every occupied preset slot by loading it and capturing the live
// state as a `PresetDocument`, then reloads the slot that was active.  Restore
// applies each slot's document live through `PresetDocumentApply` and saves it
// back to its slot, then the device-wide settings.  Both run under one device
// lock, with blocking transfers off the main thread and `@Published` state
// touched only on it, and both hold a runtime mute while slots change.

// MARK: - Runtime mute

/// ROUTE.USER_MUTE held for the duration of a backup or restore, so the
/// speakers do not play every slot in turn.  The firmware keeps the flag in
/// RAM only: it is not in a preset slot or the directory, a slot load leaves it
/// alone (only the factory-defaults path clears it), and this app does not
/// capture it into a document.  So it cannot leak into what is saved, and the
/// prior value is put back at the end.
struct DeviceRuntimeMute {
    /// The value before engaging, or nil when the device has no such control
    /// (or the reads failed), in which case nothing was changed.
    let prior: UInt8?

    /// Blocking; call off the main thread.
    static func engage(_ transport: any DeviceTransport) -> DeviceRuntimeMute {
        guard transport.implements(VC.ROUTE.USER_MUTE, set: true) != false,
              let d = transport.getData(VC.ROUTE.USER_MUTE, length: 1), let prior = d.first else {
            return DeviceRuntimeMute(prior: nil)
        }
        guard transport.setAndWait(VC.ROUTE.USER_MUTE, data: Data([1])) == .ok else {
            return DeviceRuntimeMute(prior: nil)
        }
        return DeviceRuntimeMute(prior: prior)
    }

    var isEngaged: Bool { prior != nil }

    func release(_ transport: any DeviceTransport) {
        guard let prior else { return }
        _ = transport.setAndWait(VC.ROUTE.USER_MUTE, data: Data([prior != 0 ? 1 : 0]))
    }
}

// MARK: - Shared device helpers

private enum DeviceSteps {
    /// Poll STORE.PRESET_ACTIVE until it names `slot`: the signal that a
    /// deferred load or save has run on the device.
    static func waitForActive(_ transport: any DeviceTransport, slot: Int, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let d = transport.getData(VC.STORE.PRESET_ACTIVE, length: 1), d.first.map(Int.init) == slot {
                return true
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return false
    }

    /// Wait for the band writer to drain, so a save captures every band.
    static func waitForBands(_ vm: DSPViewModel, timeout: TimeInterval = 10) {
        let deadline = Date().addingTimeInterval(timeout)
        while !vm.bandWriter.isIdle, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
    }

    /// Re-take the device lock.  The holder taking it again extends the hub's
    /// 60 s deadline, which a whole-device flow can outlast.
    static func renewLock(_ transport: any DeviceTransport, reason: String) -> Bool {
        transport.acquireDeviceLock(reason: reason, timeout: DeviceLock.maxTimeout)
    }

    static func onMain<T>(_ body: () -> T) -> T { DispatchQueue.main.sync(execute: body) }
}

// MARK: - Backup

enum DeviceBackupCapture {

    enum Failure: Error {
        case locked
        case failed(String)
    }

    /// Read the whole device into a backup.  Call on the main thread;
    /// `progress` and `completion` land on it.  The device ends on the slot it
    /// started on whether or not the backup succeeds.
    static func run(vm: DSPViewModel,
                    progress: @escaping (String, Double) -> Void,
                    completion: @escaping (Result<DeviceBackup, Failure>) -> Void) {
        let transport = vm.transport
        let reason = "Backing up the device"
        let report: (String, Double) -> Void = { text, f in DispatchQueue.main.async { progress(text, f) } }
        let finish: (Result<DeviceBackup, Failure>) -> Void = { r in DispatchQueue.main.async { completion(r) } }

        DispatchQueue.global(qos: .userInitiated).async {
            guard transport.acquireDeviceLock(reason: reason, timeout: DeviceLock.maxTimeout) else {
                finish(.failure(.locked))
                return
            }
            let generation = transport.generation
            report("Reading device settings...", 0)

            // Device-wide state, re-read under the lock so it is current.
            let occupied = vm.fetchPresetDirectory()
            for slot in 0..<DeviceRestorePlanner.presetSlotCount where occupied & UInt16(1 << slot) != 0 {
                vm.fetchPresetName(slot: slot)
            }
            vm.fetchDeviceName()
            vm.fetchInputSourceNames()
            vm.fetchOutputLatency()
            vm.fetchDacHwMuteConfig()
            vm.fetchControlInterfaces()
            vm.fetchControlSurfaces()
            let sources = transport.implements(VC.RADIO.WL_SOURCES, set: false) == true
                ? transport.getData(VC.RADIO.WL_SOURCES, length: WirelessSwitches.replyLength)
                    .flatMap(WirelessSources.init(reply:))
                : nil
            let vbanName = sources?.row(WirelessSources.vban)?.isBuilt == true
                && transport.implements(VC.RADIO.VBAN_NAME, set: false) != false
                ? transport.getData(VC.RADIO.VBAN_NAME, length: VbanStreamName.replyLength).flatMap(VbanStreamName.init(reply:))
                : nil
            let savedMaster = transport.getData(VC.ROUTE.MASTER_VOLUME_SAVED, length: 4)
                .flatMap { $0.count >= 4 ? $0.withUnsafeBytes { $0.loadUnaligned(as: Float.self) } : nil }
            vm.fetchAllParams()
            guard transport.generation == generation else {
                transport.releaseDeviceLock()
                finish(.failure(.failed("The device changed during the backup.")))
                return
            }

            var backup = DeviceStateCapture.onMain(vm: vm, sources: sources, vbanName: vbanName,
                                                   savedMasterVolume: savedMaster)
            let active = backup.device.activeSlot ?? 0
            let slots = (0..<DeviceRestorePlanner.presetSlotCount).filter { occupied & UInt16(1 << $0) != 0 }

            // The live state is the active slot (the caller checked there are
            // no unsaved changes), so it is captured without a load.
            if slots.contains(active) {
                backup.presets.append(DeviceStepsCapture.entry(vm: vm, slot: active))
            }

            let others = slots.filter { $0 != active }
            var mute = DeviceRuntimeMute(prior: nil)
            if !others.isEmpty { mute = DeviceRuntimeMute.engage(transport) }

            var failure: String?
            for (i, slot) in others.enumerated() {
                report("Reading preset \(slot + 1)...", Double(i + 1) / Double(others.count + 1))
                guard transport.generation == generation else { failure = "The device changed during the backup."; break }
                guard DeviceSteps.renewLock(transport, reason: reason) else { failure = DeviceLock.refusalMessage; break }
                let status = vm.loadPreset(slot: slot)
                guard status == PRESET_OK, DeviceSteps.waitForActive(transport, slot: slot, timeout: 5) else {
                    failure = "Preset slot \(slot + 1) could not be loaded (\(presetFailureText(status)))."
                    break
                }
                // A preset may change the input source, which the device
                // switches on its main loop after the load; read again once
                // that has had time to land.
                Thread.sleep(forTimeInterval: 0.3)
                vm.fetchAllParams()
                guard transport.generation == generation else { failure = "The device changed during the backup."; break }
                backup.presets.append(DeviceStepsCapture.entry(vm: vm, slot: slot))
            }

            // Put the original slot back, success or not.
            if !others.isEmpty, transport.generation == generation {
                report("Reloading the original preset...", 1)
                _ = DeviceSteps.renewLock(transport, reason: reason)
                if vm.loadPreset(slot: active) == PRESET_OK {
                    _ = DeviceSteps.waitForActive(transport, slot: active, timeout: 5)
                    Thread.sleep(forTimeInterval: 0.3)
                    vm.fetchAllParams()
                    DispatchQueue.main.async { vm.updateSavedSnapshot() }
                } else if failure == nil {
                    failure = "The original preset slot \(active + 1) could not be reloaded."
                }
            }
            if transport.generation == generation { mute.release(transport) }
            transport.releaseDeviceLock()

            if let failure {
                finish(.failure(.failed(failure)))
            } else {
                backup.presets.sort { $0.slot < $1.slot }
                finish(.success(backup))
            }
        }
    }
}

/// The main-thread reads behind a backup.
private enum DeviceStepsCapture {
    static func entry(vm: DSPViewModel, slot: Int) -> DeviceBackup.PresetEntry {
        DeviceSteps.onMain {
            let name = slot < vm.presetNames.count ? vm.presetNames[slot] : ""
            return DeviceBackup.PresetEntry(slot: slot, name: name,
                                            document: PresetDocument.capture(from: vm, name: name))
        }
    }
}

enum DeviceStateCapture {
    /// Everything outside the preset slots, from the view model.  Blocks on
    /// the main thread; call from a background queue after the fetches.
    static func onMain(vm: DSPViewModel, sources: WirelessSources?, vbanName: VbanStreamName? = nil,
                       savedMasterVolume: Float?) -> DeviceBackup {
        DeviceSteps.onMain { capture(vm: vm, sources: sources, vbanName: vbanName, savedMasterVolume: savedMasterVolume) }
    }

    /// The settings in effect of every built source; the Bluetooth row also as
    /// `bluetoothConfig`, which builds from before the source list restore.
    static func wirelessBlock(_ sources: WirelessSources?, vbanName: VbanStreamName? = nil) -> DeviceBackup.WirelessBlock? {
        let rows = sources?.rows.filter(\.isBuilt) ?? []
        guard !rows.isEmpty else { return nil }
        var w = DeviceBackup.WirelessBlock()
        w.sources = rows.map { .init(source: $0.index, settings: Int($0.inEffect)) }
        w.bluetoothConfig = rows.first { $0.index == WirelessSources.bluetooth }.map { Int($0.inEffect) }
        w.vbanStreamName = vbanName?.inEffect
        return w
    }

    private static func capture(vm: DSPViewModel, sources: WirelessSources?, vbanName: VbanStreamName?,
                                savedMasterVolume: Float?) -> DeviceBackup {
        var b = DeviceBackup()
        let live = PresetDocument.capture(from: vm)
        b.meta.savedUtc = ISO8601DateFormatter().string(from: Date())
        b.meta.appVersion = GeneralSettingsTab.appVersion
        b.meta.platform = vm.platformName.isEmpty ? nil : vm.platformName
        b.meta.firmwareVersion = live.meta.firmwareVersion
        b.meta.wireFormatVersion = vm.firmwareWireFormatVersion
        b.meta.serial = vm.selectedDevice?.serial
        b.meta.deviceName = vm.deviceNameSupported && !vm.deviceName.isEmpty ? vm.deviceName : nil

        var d = DeviceBackup.DeviceBlock()
        if vm.deviceNameSupported { d.name = vm.deviceName }
        if vm.inputSourceNamesSupported {
            let bluetoothSlot = vm.transport.implements(VC.RADIO.BT_AUDIO_STATUS, set: false) != false
            let sources = Array(0...INPUT_SOURCE_MAX) + (bluetoothSlot ? [INPUT_SOURCE_BLUETOOTH] : [])
            d.inputSourceNames = sources.filter { vm.inputSourceNames.indices.contains($0) }
                .map { DeviceBackup.SourceName(source: $0, name: vm.inputSourceNames[$0]) }
        }
        d.startupMode = vm.presetStartupMode
        d.defaultSlot = vm.presetDefaultSlot
        d.activeSlot = vm.activePresetSlot
        d.outputConfigMode = vm.presetOutputConfigMode
        d.masterVolumeMode = vm.presetMasterVolumeMode
        if vm.presetMasterVolumeMode == MASTER_VOLUME_MODE_INDEPENDENT {
            d.savedMasterVolumeDb = savedMasterVolume ?? vm.masterVolumeDB
        }
        if vm.outputLatencySupported { d.outputLatencyId = Int(vm.outputLatencyStatus.requestedId) }
        if vm.dacHwMuteSupported { d.dacHwMute = PresetDocument.DacHwMuteBlock(vm.dacHwMuteConfig) }
        if vm.presetOutputConfigMode == OUTPUT_CONFIG_MODE_INDEPENDENT {
            var oc = DeviceBackup.OutputConfigBlock()
            oc.io = live.io
            oc.io.dacHwMute = nil   // kept once, in `dacHwMute`
            let limiters = live.channels.filter(\.isOutput)
                .sorted { ($0.outputIndex ?? 0) < ($1.outputIndex ?? 0) }.compactMap(\.limiter)
            oc.limiters = limiters.isEmpty ? nil : limiters
            oc.decode = live.decode
            d.outputConfig = oc
        }
        b.device = d

        if vm.controlSurfacesSupported {
            var cs = DeviceBackup.ControlSurfacesBlock()
            cs.capsVersion = Int(vm.csCaps.capsVersion)
            cs.bindings = vm.csBindings.map { $0.toData().hexString }
            cs.names = vm.csNames
            let irCount = vm.csIrSupported ? min(Int(vm.csCaps.maxIrCommands), CS_MAX_IR_COMMANDS) : 0
            cs.irCommands = vm.csIrCommands.prefix(irCount).map { $0.toData().hexString }
            cs.macros = vm.csMacros.prefix(vm.csMacroCount).map { $0.fullData().hexString }
            if vm.csAutomationsSupported {
                cs.automations = vm.csAutoTriggers.prefix(vm.csMacroCount).map { $0.toData().hexString }
                cs.automationsArmed = vm.csAutoStatus.isArmed
            }
            if vm.csDisplaySupported {
                cs.displayConfig = vm.csDisplayCfg.toData().hexString
                cs.displayPages = vm.csDisplayPages.prefix(vm.csDisplayPageCount).map { $0.toData().hexString }
            }
            b.controlSurfaces = cs
        }
        if vm.controlInterfacesSupported {
            var ci = DeviceBackup.ControlInterfacesBlock()
            ci.uart = vm.uartCtrlConfig.toData().hexString
            ci.i2c = vm.i2cCtrlConfig.toData().hexString
            b.controlInterfaces = ci
        }
        b.wireless = wirelessBlock(sources, vbanName: vbanName)
        return b
    }
}

// MARK: - Restore

/// What a restore did, for the result dialog.  Written from the engine's work
/// queue and from the refusal sink on main, so every field is behind a lock.
final class DeviceRestoreReport {
    private let lock = NSLock()
    private var _presetsRestored: [String] = []
    private var _settingsRestored: [String] = []
    private var _controlSurfaceRecords = 0
    private var _skipped: [String] = []
    private var _aborted: String?
    private var _lockedOut = false
    private var _muted = true

    var presetsRestored: [String] { lock.withLock { _presetsRestored } }
    var settingsRestored: [String] { lock.withLock { _settingsRestored } }
    var skipped: [String] { lock.withLock { _skipped } }
    var controlSurfaceRecords: Int {
        get { lock.withLock { _controlSurfaceRecords } }
        set { lock.withLock { _controlSurfaceRecords = newValue } }
    }
    /// Set when the restore stopped early.
    var aborted: String? {
        get { lock.withLock { _aborted } }
        set { lock.withLock { _aborted = newValue } }
    }
    var lockedOut: Bool {
        get { lock.withLock { _lockedOut } }
        set { lock.withLock { _lockedOut = newValue } }
    }
    /// False when the device had no runtime mute, so audio played throughout.
    var muted: Bool {
        get { lock.withLock { _muted } }
        set { lock.withLock { _muted = newValue } }
    }

    func skip(_ reason: String) {
        lock.withLock {
            if !_skipped.contains(reason) { _skipped.append(reason) }
        }
    }

    func restored(_ what: String) {
        lock.withLock {
            if !_settingsRestored.contains(what) { _settingsRestored.append(what) }
        }
    }

    func presetRestored(_ label: String) {
        lock.withLock { _presetsRestored.append(label) }
    }
}

final class DeviceRestoreEngine {
    private let backup: DeviceBackup
    private let vm: DSPViewModel
    private let transport: any DeviceTransport
    private let progress: (String, Double) -> Void
    private let report = DeviceRestoreReport()
    private let work = DispatchQueue(label: "com.weeblabs.dspi.device-restore")
    private let reason = "Restoring a backup"

    private var generation: UInt64 = 0
    private var mute = DeviceRuntimeMute(prior: nil)
    /// Bindings were cleared live and not yet saved, so an early stop reverts
    /// control surfaces to what flash holds.
    private var csTouched = false
    private var automationsWereArmed = false
    /// Source settings refused with VC_ERR_STATE (turning off the current
    /// input), tried again after the presets, which may change the input.
    private var wirelessRetry: [DeviceBackup.WirelessBlock.SourceSettings] = []
    /// Context for refusals the device reports asynchronously.  Set on `work`,
    /// read by the refusal sink on main.
    private let phaseLock = NSLock()
    private var _phase = ""
    private var phase: String {
        get { phaseLock.withLock { _phase } }
        set { phaseLock.withLock { _phase = newValue } }
    }
    /// Pin holders `releasePinHolders` turned off and no later phase has
    /// re-applied yet; an aborted restore writes these back.
    private var disabledUart: UartCtrlConfig?
    private var disabledI2c: I2cCtrlConfig?
    private var disabledDacMute: DacHwMuteConfig?
    private var refusalWatch: AnyCancellable?

    init(backup: DeviceBackup, vm: DSPViewModel, progress: @escaping (String, Double) -> Void) {
        self.backup = backup
        self.vm = vm
        self.transport = vm.transport
        self.progress = progress
    }

    /// Run the whole restore.  Call on the main thread; `completion` lands on it.
    func run(completion: @escaping (DeviceRestoreReport) -> Void) {
        let steps = DeviceRestorePlanner.steps(for: backup)
        // Fire-and-forget writes report refusals here rather than to a caller.
        refusalWatch = DeviceRefusal.notice.refusals.sink { [weak self] refusal in
            guard let self else { return }
            let phase = self.phase
            self.report.skip("\(phase.isEmpty ? "" : phase + ": ")\(refusal.command) was refused (\(refusal.reason))")
        }
        let finish: () -> Void = { [self] in
            refusalWatch = nil
            completion(report)
        }

        work.async { [self] in
            guard transport.acquireDeviceLock(reason: reason, timeout: DeviceLock.maxTimeout) else {
                report.lockedOut = true
                DispatchQueue.main.async(execute: finish)
                return
            }
            generation = transport.generation
            mute = DeviceRuntimeMute.engage(transport)
            report.muted = mute.isEngaged
            runStep(steps, index: 0) { [self] in
                work.async { [self] in
                    wrapUp()
                    DispatchQueue.main.async(execute: finish)
                }
            }
        }
    }

    // MARK: Sequencing

    /// Runs on `work`.  Each step calls `next` when done; a preset step does so
    /// after its main-thread apply.
    private func runStep(_ steps: [DeviceRestoreStep], index: Int, done: @escaping () -> Void) {
        guard index < steps.count, report.aborted == nil else { done(); return }
        guard transport.generation == generation else {
            report.aborted = "The device changed during the restore."
            done()
            return
        }
        guard DeviceSteps.renewLock(transport, reason: reason) else {
            report.aborted = DeviceLock.refusalMessage
            done()
            return
        }
        let fraction = Double(index) / Double(max(steps.count, 1))
        let next: () -> Void = { [self] in work.async { self.runStep(steps, index: index + 1, done: done) } }
        let step = steps[index]
        let label = title(step)
        phase = label
        DispatchQueue.main.async { self.progress(label + "...", fraction) }

        switch step {
        case .releasePinHolders:       releasePinHolders(); next()
        case .deviceSettings:          deviceSettings(); next()
        case .wireless:                wireless(final: false); next()
        case .independentOutputConfig: independentOutputConfig(then: next)
        case .independentMasterVolume: independentMasterVolume(); next()
        case .preset(let slot):        preset(slot, then: next)
        case .startup:                 startup(); next()
        case .dacMute:                 dacMute(); next()
        case .controlSurfaces:         controlSurfaces(); next()
        case .controlInterfaces:       controlInterfaces(); next()
        case .outputLatency:           outputLatency(); next()
        }
    }

    private func title(_ step: DeviceRestoreStep) -> String {
        switch step {
        case .releasePinHolders:       return "Releasing pins"
        case .deviceSettings:          return "Device settings"
        case .wireless:                return "Wireless inputs"
        case .independentOutputConfig: return "Output configuration"
        case .independentMasterVolume: return "Master volume"
        case .preset(let slot):        return "Preset \(presetLabel(slot))"
        case .startup:                 return "Startup preset"
        case .dacMute:                 return "DAC hardware mute"
        case .controlSurfaces:         return "Control surfaces"
        case .controlInterfaces:       return "Control interfaces"
        case .outputLatency:           return "Output latency"
        }
    }

    private func presetLabel(_ slot: Int) -> String {
        let name = backup.presets.first { $0.slot == slot }?.name ?? ""
        return name.isEmpty ? "slot \(slot + 1)" : "\"\(name)\" (slot \(slot + 1))"
    }

    private var isLocalUSB: Bool { DeviceSteps.onMain { WirelessSettingsTab.isLocalUSB() } }

    /// Runs on `work` after the last step, or after an early stop.
    private func wrapUp() {
        let sameDevice = transport.generation == generation
        if sameDevice, !wirelessRetry.isEmpty, report.aborted == nil {
            phase = "Wireless inputs"
            let retry = wirelessRetry
            wirelessRetry = []
            if let list = readSources() {
                for entry in retry { applySource(entry, list: list, final: true) }
            }
            vm.fetchWirelessInputConfig()
        }
        if sameDevice, csTouched, report.aborted != nil {
            // Stopped between clearing the bindings and saving them: put back
            // what flash holds rather than leave the device half-configured.
            _ = vm.csRevert()
        }
        if sameDevice, report.aborted != nil { restorePinHolders() }
        phase = ""
        if sameDevice {
            DispatchQueue.main.async { self.progress("Reading the device back...", 1) }
            vm.fetchAll()
            mute.release(transport)
        }
        transport.releaseDeviceLock()
        guard sameDevice else { return }
        // Everything written is now what flash holds, so start the app's
        // unsaved-change tracking from here.
        DeviceSteps.onMain {
            vm.updateSavedSnapshot()
            if !vm.csStatus.dirty { vm.captureCsCleanSnapshot() }
            SettingsSaveCoordinator.shared.discardPendingAfterRestore()
            AppState.shared.wirelessSwitches.refresh(discardingEdits: true)
        }
    }

    // MARK: Phases

    private func releasePinHolders() {
        let state = DeviceSteps.onMain {
            (cs: vm.controlSurfacesSupported ? vm.csBindings : [],
             ifaces: vm.controlInterfacesSupported, uart: vm.uartCtrlConfig, i2c: vm.i2cCtrlConfig,
             mute: vm.dacHwMuteSupported ? vm.dacHwMuteConfig : nil,
             automations: vm.csAutomationsSupported, armed: vm.csAutoStatus.isArmed)
        }
        if backup.controlSurfaces?.isReadable == true {
            // Nothing may start by itself while its steps and events are replaced.
            // A bound control moves the switch without a notification, so read it now.
            automationsWereArmed = state.automations && vm.fetchCsAutoStatus()?.isArmed ?? state.armed
            if automationsWereArmed {
                csTouched = true
                _ = vm.setCsAutoArm(CS_AUTO_ARM_OFF)
            }
            for (slot, b) in state.cs.enumerated() where b.isConfigured {
                csTouched = true
                _ = vm.setCsBinding(slot: slot, binding: CsBinding())
            }
        }
        if backup.controlInterfaces != nil, state.ifaces, isLocalUSB {
            if state.uart.enabled {
                disabledUart = state.uart
                var c = state.uart; c.enabled = false; _ = vm.setUartCtrlConfig(c)
            }
            if state.i2c.enabled {
                disabledI2c = state.i2c
                var c = state.i2c; c.enabled = false; _ = vm.setI2cCtrlConfig(c)
            }
        }
        if backup.device.dacHwMute != nil, var m = state.mute, m.enabled {
            disabledDacMute = m
            m.enabled = false
            _ = transport.setAndWait(VC.OUTPUT.DAC_MUTE_CONFIG, data: m.toData())
            Thread.sleep(forTimeInterval: 0.15)
            vm.fetchDacHwMuteConfig()
        }
        DispatchQueue.main.async { self.vm.refreshPinMap(force: true) }
    }

    /// Runs on `work` after an early stop: turn back on what `releasePinHolders`
    /// disabled and no later phase re-applied.  Best effort; a pin taken
    /// meanwhile just leaves that holder off.
    private func restorePinHolders() {
        if let m = disabledDacMute {
            phase = "DAC hardware mute"
            let status = transport.setAndWait(VC.OUTPUT.DAC_MUTE_CONFIG, data: m.toData())
            if status != .ok {
                report.skip("DAC hardware mute was left off (\(VendorRefusal(command: VC.OUTPUT.DAC_MUTE_CONFIG, value: 0, status: status).reason))")
            }
            Thread.sleep(forTimeInterval: 0.15)
            vm.fetchDacHwMuteConfig()
        }
        if let c = disabledUart {
            phase = "Control interfaces"
            let s = vm.setUartCtrlConfig(c)
            if s != PIN_CONFIG_SUCCESS { report.skip("UART control interface was left off (\(Self.csStatusText(s)))") }
        }
        if let c = disabledI2c {
            phase = "Control interfaces"
            let s = vm.setI2cCtrlConfig(c)
            if s != PIN_CONFIG_SUCCESS { report.skip("I2C control interface was left off (\(Self.csStatusText(s)))") }
        }
        disabledDacMute = nil; disabledUart = nil; disabledI2c = nil
    }

    private func deviceSettings() {
        let d = backup.device
        let cur = DeviceSteps.onMain {
            (nameOK: vm.deviceNameSupported, name: vm.deviceName,
             namesOK: vm.inputSourceNamesSupported, names: vm.inputSourceNames,
             ocm: vm.presetOutputConfigMode, mvm: vm.presetMasterVolumeMode)
        }
        if let name = d.name {
            if cur.nameOK {
                let clean = DSPViewModel.sanitizeInputSourceName(name)
                if clean != cur.name { vm.setDeviceName(clean) }
                report.restored("Board name")
            } else if !name.isEmpty {
                report.skip("Board name (not supported by this firmware)")
            }
        }
        if let names = d.inputSourceNames {
            let bluetooth = transport.implements(VC.RADIO.BT_AUDIO_STATUS, set: false) == true
            if cur.namesOK {
                for entry in names {
                    let valid = (0...INPUT_SOURCE_MAX).contains(entry.source)
                        || (entry.source == INPUT_SOURCE_BLUETOOTH && bluetooth)
                    guard valid, cur.names.indices.contains(entry.source) else {
                        if !entry.name.isEmpty { report.skip("Name \"\(entry.name)\" of input source \(entry.source) (no such source here)") }
                        continue
                    }
                    let clean = DSPViewModel.sanitizeInputSourceName(entry.name)
                    if clean != cur.names[entry.source] { vm.setInputSourceName(source: entry.source, name: clean) }
                }
                report.restored("Input source names")
            } else if names.contains(where: { !$0.name.isEmpty }) {
                report.skip("Input source names (not supported by this firmware)")
            }
        }
        if let mode = d.outputConfigMode {
            if mode == OUTPUT_CONFIG_MODE_INDEPENDENT || mode == OUTPUT_CONFIG_MODE_WITH_PRESET {
                if mode != cur.ocm { vm.setOutputConfigMode(mode) }
                report.restored("Output configuration mode")
            } else {
                report.skip("Output configuration mode \(mode) (not understood by this version)")
            }
        }
        if let mode = d.masterVolumeMode {
            if mode == MASTER_VOLUME_MODE_INDEPENDENT || mode == MASTER_VOLUME_MODE_WITH_PRESET {
                if mode != cur.mvm { vm.setMasterVolumeMode(mode) }
                report.restored("Master volume mode")
            } else {
                report.skip("Master volume mode \(mode) (not understood by this version)")
            }
        }
        // Read the directory back so the modes the presets depend on are the
        // device's, not just our optimistic copy.
        _ = vm.fetchPresetDirectory()
        _ = DeviceSteps.onMain { () }
    }

    private func wireless(final: Bool) {
        guard let block = backup.wireless, !block.restoreSettings.isEmpty || block.vbanStreamName != nil else { return }
        let entries = block.restoreSettings
        guard transport.implements(VC.RADIO.WL_SOURCES, set: true) == true, let list = readSources() else {
            let why = transport.implements(VC.RADIO.BT_AUDIO_STATUS, set: false) == true
                ? "update the firmware to restore it" : "this device has no wireless inputs"
            for entry in entries where UInt8(truncatingIfNeeded: entry.settings) & WirelessSources.Bit.enabled != 0 {
                report.skip("\(WirelessSources.name(entry.source)) input (\(why))")
            }
            return
        }
        guard isLocalUSB else {
            report.skip("Wireless input settings (can only be changed over USB)")
            return
        }
        // The name first, so an auto switch the rows turn on already has its stream.
        if let name = block.vbanStreamName { applyVbanName(name, list: list) }
        for entry in entries { applySource(entry, list: list, final: final) }
        // The source picker (and a preset's Bluetooth source) follows this.
        vm.fetchWirelessInputConfig()
        _ = DeviceSteps.onMain { () }
    }

    private func applyVbanName(_ name: String, list: WirelessSources) {
        guard list.row(WirelessSources.vban)?.isBuilt == true,
              transport.implements(VC.RADIO.VBAN_NAME, set: true) != false else {
            if !name.isEmpty { report.skip("VBAN stream name (not in this firmware)") }
            return
        }
        let status = transport.setAndWait(VC.RADIO.VBAN_NAME, data: VbanStreamName.setPayload(name))
        if status == .ok {
            report.restored("VBAN stream name")
        } else {
            report.skip("VBAN stream name (\(VendorRefusal(command: VC.RADIO.VBAN_NAME, value: 0, status: status).reason))")
        }
    }

    private func readSources() -> WirelessSources? {
        transport.getData(VC.RADIO.WL_SOURCES, length: WirelessSwitches.replyLength).flatMap(WirelessSources.init(reply:))
    }

    /// One row SET, after dropping the bits this device's row does not take.
    private func applySource(_ entry: DeviceBackup.WirelessBlock.SourceSettings, list: WirelessSources, final: Bool) {
        let name = WirelessSources.name(entry.source)
        let wanted = UInt8(truncatingIfNeeded: entry.settings)
        guard let row = list.row(entry.source), row.isBuilt else {
            if wanted & WirelessSources.Bit.enabled != 0 { report.skip("\(name) input (not in this firmware)") }
            return
        }
        let settings = wanted & row.writableBits
        if wanted & WirelessSources.Bit.autoSwitch != 0, settings & WirelessSources.Bit.autoSwitch == 0 {
            report.skip("\(name) auto switch (not supported by this firmware)")
        }
        if wanted & ~row.writableBits & ~WirelessSources.Bit.autoSwitch != 0 {
            report.skip("\(name) settings this firmware does not know were left out")
        }
        let status = transport.setAndWait(VC.RADIO.WL_SOURCES,
                                          data: WirelessSources.setPayload(source: entry.source, settings: settings))
        if status == .vcState && !final {
            // Turning the current input off is refused; the presets may change the input.
            wirelessRetry.append(.init(source: entry.source, settings: Int(settings)))
        } else if status != .ok {
            report.skip("\(name) input settings (\(VendorRefusal(command: VC.RADIO.WL_SOURCES, value: 0, status: status).reason))")
        } else {
            report.restored("\(name) input")
        }
    }

    private func independentOutputConfig(then next: @escaping () -> Void) {
        guard let block = backup.device.outputConfig else { next(); return }
        let independent = DeviceSteps.onMain { vm.presetOutputConfigMode == OUTPUT_CONFIG_MODE_INDEPENDENT }
        guard independent else { next(); return }
        var doc = block.asDocument()
        doc.io.dacHwMute = nil
        let options = PresetApplyOptions(audioProcessing: false, volumeLevels: false,
                                         hardwareIO: true, restoreMode: true)
        DispatchQueue.main.async { [self] in
            PresetDocumentApply.apply(doc, to: vm, options: options, holdingLock: true) { [self] applied in
                work.async { [self] in
                    merge(applied, prefix: "Output configuration")
                    Thread.sleep(forTimeInterval: 0.3)
                    if transport.generation == generation {
                        let ok = transport.legacyAction(VC.STORE.OUTPUT_CONFIG_SAVE, family: .preset)?.first == PRESET_OK
                        if ok { report.restored("Output configuration") }
                        else { report.skip("Output configuration could not be saved to the device") }
                    }
                    next()
                }
            }
        }
    }

    private func independentMasterVolume() {
        guard let db = backup.device.savedMasterVolumeDb else { return }
        DeviceSteps.onMain { vm.setMasterVolume(db) }
        if transport.legacyAction(VC.ROUTE.MASTER_VOLUME_SAVE, family: .preset)?.first == PRESET_OK {
            report.restored("Master volume")
        } else {
            report.skip("Master volume could not be saved to the device")
        }
    }

    private func preset(_ slot: Int, then next: @escaping () -> Void) {
        guard let entry = backup.presets.first(where: { $0.slot == slot }) else { next(); return }
        var doc = entry.document
        doc.io.dacHwMute = nil   // board-level; restored once from the device block
        let label = "Preset \(presetLabel(slot))"
        let withIO = DeviceSteps.onMain { vm.presetOutputConfigMode == OUTPUT_CONFIG_MODE_WITH_PRESET }
        let options = PresetApplyOptions(audioProcessing: true, volumeLevels: true,
                                         hardwareIO: withIO, restoreMode: true)
        DispatchQueue.main.async { [self] in
            PresetDocumentApply.apply(doc, to: vm, options: options, holdingLock: true) { [self] applied in
                work.async { [self] in
                    merge(applied, prefix: label)
                    savePreset(slot, name: entry.name, label: label)
                    next()
                }
            }
        }
    }

    /// Runs on `work`.  PRESET_SAVE is deferred on the device, so wait for it
    /// to finish before the next slot's writes start.
    private func savePreset(_ slot: Int, name: String, label: String) {
        DeviceSteps.waitForBands(vm)
        // Settle the other deferred writes the apply queued.
        Thread.sleep(forTimeInterval: 0.3)
        guard transport.generation == generation else { return }
        let wasActive = transport.getData(VC.STORE.PRESET_ACTIVE, length: 1)?.first.map(Int.init) == slot
        let status = transport.legacyAction(VC.STORE.PRESET_SAVE, value: UInt16(slot), family: .preset)?.first ?? 0xFF
        guard status == PRESET_OK else {
            report.skip("\(label) could not be saved (\(presetFailureText(status)))")
            return
        }
        if wasActive {
            // Saving the already-active slot changes nothing readable (the save
            // only rewrites last_active), so give the deferred flash write time to run.
            Thread.sleep(forTimeInterval: 1.0)
        } else if !DeviceSteps.waitForActive(transport, slot: slot, timeout: 5) {
            report.skip("\(label): the device did not confirm the save")
            return
        }
        vm.setPresetName(slot: slot, name: name)
        report.presetRestored(label.replacingOccurrences(of: "Preset ", with: ""))
    }

    private func startup() {
        let d = backup.device
        let cur = DeviceSteps.onMain { (vm.presetStartupMode, vm.presetDefaultSlot) }
        let mode = d.startupMode ?? cur.0
        let slot = d.defaultSlot ?? cur.1
        guard (0...1).contains(mode), (0..<DeviceRestorePlanner.presetSlotCount).contains(slot) else {
            report.skip("Startup preset setting (values not understood by this version)")
            return
        }
        if mode != cur.0 || slot != cur.1 { vm.setPresetStartup(mode: mode, defaultSlot: slot) }
        report.restored("Startup preset")
    }

    private func dacMute() {
        guard let block = backup.device.dacHwMute else { return }
        let supported = DeviceSteps.onMain { vm.dacHwMuteSupported }
        guard supported else {
            if block.enabled { report.skip("DAC hardware mute (not supported by this firmware)") }
            return
        }
        let config = block.config
        let status = transport.setAndWait(VC.OUTPUT.DAC_MUTE_CONFIG, data: config.toData())
        guard status == .ok else {
            report.skip("DAC hardware mute (\(VendorRefusal(command: VC.OUTPUT.DAC_MUTE_CONFIG, value: 0, status: status).reason))")
            return
        }
        disabledDacMute = nil
        // The device claims the pin on its main loop; a held pin shows up as
        // a readback that did not take.
        Thread.sleep(forTimeInterval: 0.15)
        if config.enabled,
           let d = transport.getData(VC.OUTPUT.DAC_MUTE_CONFIG, length: 16),
           let back = DacHwMuteConfig.fromData(d), !back.enabled || back.pin != config.pin {
            report.skip("DAC hardware mute (GPIO \(config.pin) could not be claimed)")
        } else {
            report.restored("DAC hardware mute")
        }
        vm.fetchDacHwMuteConfig()
    }

    private func controlSurfaces() {
        guard let block = backup.controlSurfaces else { return }
        let cur = DeviceSteps.onMain {
            (ok: vm.controlSurfacesSupported,
             caps: CsRestoreCaps(caps: vm.csCaps, nouns: vm.csNounDescs, displayMaxPages: vm.csDisplayMaxPages,
                                 inputCount: vm.chOut1, outputCount: vm.numOutputChannels),
             names: vm.csNames, ir: vm.csIrCommands, macros: vm.csMacros, triggers: vm.csAutoTriggers,
             cfg: vm.csDisplayCfg, pages: vm.csDisplayPages)
        }
        guard block.isReadable else {
            report.skip("Control surfaces (saved by a test build whose format was never released)")
            return
        }
        guard cur.ok else {
            // Zero-filled hex is an empty record in either layout.
            let records = block.bindings + block.irCommands + block.macros + block.automations + block.displayPages
            if records.contains(where: { $0.contains { $0 != "0" } }) {
                report.skip("Control surfaces (not supported by this firmware)")
            }
            return
        }
        let plan = CsRestorePlan.make(block, for: cur.caps,
                                      savedInputCount: DeviceBackup.inputCount(platform: backup.meta.platform))
        plan.skipped.forEach(report.skip)
        DispatchQueue.main.async { SettingsSaveCoordinator.shared.beginCsOperation() }
        defer { DispatchQueue.main.async { SettingsSaveCoordinator.shared.endCsOperation() } }
        csTouched = true

        func check(_ status: UInt8, _ what: String) {
            if status != PIN_CONFIG_SUCCESS { report.skip("\(what) was refused (\(Self.csStatusText(status)))") }
        }
        let containers: Set<Int> = [CS_TYPE_IR, CS_TYPE_DISPLAY, CS_TYPE_AUX_OUT, CS_TYPE_AUX_PWM]
        func writeBindings(containers wanted: Bool) {
            for (slot, b) in plan.bindings.enumerated()
            where b.isConfigured && containers.contains(Int(b.type)) == wanted {
                check(vm.setCsBinding(slot: slot, binding: b), "Control surface slot \(slot + 1)")
            }
        }
        // Containers (IR, display, aux outputs) first and macros next, since
        // the other records refer to them.
        writeBindings(containers: true)
        vm.restoreCsAutomations(macros: plan.macros, triggers: plan.triggers,
                                over: cur.macros, cur.triggers, check: check, skip: report.skip)
        writeBindings(containers: false)
        for (slot, name) in plan.names.enumerated() where slot >= cur.names.count || cur.names[slot] != name {
            check(vm.setCsName(slot: slot, name: name), "Name of control surface slot \(slot + 1)")
        }
        for (sub, cmd) in plan.irCommands.enumerated() where sub >= cur.ir.count || cur.ir[sub] != cmd {
            check(vm.setCsIrCommand(sub: sub, command: cmd), "IR remote command \(sub + 1)")
        }
        if let cfg = plan.displayConfig, cfg != cur.cfg {
            check(vm.setCsDisplayCfg(cfg), "Display settings")
        }
        for (i, page) in plan.displayPages.enumerated() where i >= cur.pages.count || cur.pages[i] != page {
            check(vm.setCsDisplayPage(i, page: page), "Display page \(i + 1)")
        }
        guard transport.generation == generation else { return }
        if cur.caps.automationsSupported, block.automationsArmed ?? automationsWereArmed,
           !vm.setCsAutoArm(CS_AUTO_ARM_RESET) {
            report.skip("Automatic Runs was left off (the device refused the change)")
        }
        let saved = vm.csSave()
        if saved == PIN_CONFIG_SUCCESS {
            csTouched = false
            report.controlSurfaceRecords = plan.configuredCount
            report.restored("Control surfaces")
        } else {
            report.skip("Control surfaces could not be saved (\(Self.csStatusText(saved)))")
        }
    }

    private func controlInterfaces() {
        guard let block = backup.controlInterfaces else { return }
        let cur = DeviceSteps.onMain { (vm.controlInterfacesSupported, vm.uartCtrlConfig, vm.i2cCtrlConfig) }
        let uart = block.decodedUart, i2c = block.decodedI2c
        guard cur.0 else {
            if uart?.enabled == true || i2c?.enabled == true {
                report.skip("UART / I2C control interfaces (not supported by this firmware)")
            }
            return
        }
        guard isLocalUSB else {
            report.skip("UART / I2C control interfaces (can only be changed over USB)")
            return
        }
        if let uart, uart != cur.1 {
            let s = vm.setUartCtrlConfig(uart)
            if s == PIN_CONFIG_SUCCESS { report.restored("UART control interface"); disabledUart = nil }
            else { report.skip("UART control interface was refused (\(Self.csStatusText(s)))") }
        } else if uart != nil {
            report.restored("UART control interface")
            disabledUart = nil
        }
        if let i2c, i2c != cur.2 {
            let s = vm.setI2cCtrlConfig(i2c)
            if s == PIN_CONFIG_SUCCESS { report.restored("I2C control interface"); disabledI2c = nil }
            else { report.skip("I2C control interface was refused (\(Self.csStatusText(s)))") }
        } else if i2c != nil {
            report.restored("I2C control interface")
            disabledI2c = nil
        }
    }

    private func outputLatency() {
        guard let id = backup.device.outputLatencyId else { return }
        let cur = DeviceSteps.onMain { (vm.outputLatencySupported, vm.outputLatencyOptions, vm.outputLatencyStatus) }
        guard cur.0 else {
            report.skip("Output latency (not supported by this firmware)")
            return
        }
        guard id > 0, id <= Int(UInt8.max), cur.1.contains(where: { Int($0.id) == id }) else {
            report.skip("Output latency option \(id) (not offered by this firmware)")
            return
        }
        if Int(cur.2.requestedId) != id {
            vm.setOutputLatency(UInt8(id))
            let now = DeviceSteps.onMain { vm.outputLatencyStatus.requestedId }
            guard Int(now) == id else {
                report.skip("Output latency (the device kept another setting; it may not suit the output types)")
                return
            }
        }
        report.restored("Output latency")
    }

    // MARK: Helpers

    /// Fold one document's apply report into the restore's, naming the source.
    private func merge(_ applied: PresetApplyReport, prefix: String) {
        if applied.lockedOut { report.skip("\(prefix): the device lock was lost") }
        for missing in applied.missingChannels { report.skip("\(prefix): channel \(missing) (not on this device)") }
        for skipped in applied.skipped { report.skip("\(prefix): \(skipped)") }
    }

    static func csStatusText(_ status: UInt8) -> String {
        switch status {
        case PIN_CONFIG_INVALID_PIN:   return "a pin is not valid here"
        case PIN_CONFIG_PIN_IN_USE:    return "a pin is already in use"
        case CS_STATUS_INVALID_TYPE:   return "component type not supported"
        case CS_STATUS_INVALID_NOUN:   return "function not supported"
        case CS_STATUS_INVALID_ACTION: return "action not allowed"
        case CS_STATUS_INVALID_VALUE:  return "a value is out of range"
        case CS_STATUS_INVALID_TARGET: return "a channel is not valid here"
        case CS_STATUS_INVALID_MACRO:  return "automation not valid"
        case CS_STATUS_INVALID_STEP:   return "an action of the automation is not valid"
        case CS_STATUS_INVALID_PAGE:   return "display page not valid"
        case CS_STATUS_INVALID_AUX:    return "an auxiliary output is not valid here"
        case CS_STATUS_INVALID_TRIGGER: return "a trigger or condition is not valid here"
        case CS_STATUS_WIRED_ONLY:     return "one of its actions can only be set up over USB"
        case CS_STATUS_BUSY:           return "the device stayed busy"
        case CS_STATUS_FLASH_ERROR:    return "flash write failed"
        case 0xFF:                     return "no answer from the device"
        default:                       return String(format: "status 0x%02X", status)
        }
    }
}
