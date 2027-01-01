import Foundation
import Combine

// Moving a whole device between the hardware and a `DeviceBackup`.
//
// Backup reads every occupied preset slot by loading it and capturing the live
// state as a `PresetDocument`, then reloads the slot that was active.  Restore
// writes the device settings, then applies each slot's document live through
// `PresetDocumentApply` and saves it to its slot.  Both run under one device
// lock, with blocking transfers off the main thread and `@Published` state
// touched only on it, and both hold a runtime mute while slots change.

// MARK: - Runtime mute

/// ROUTE.USER_MUTE held for the duration of a backup or restore, so the
/// speakers do not play every slot in turn.  The firmware keeps the flag in
/// RAM only: it is not in a preset slot or the directory, a slot load leaves it
/// alone (only the factory-defaults path clears it), and this app does not
/// capture it into a document.  So it cannot leak into what is saved, and the
/// prior value is put back at the end.  The user's automations are paused
/// meanwhile: they would react to the mute and to every preset.
struct DeviceRuntimeMute {
    /// The value before engaging, or nil when the device has no such control
    /// (or the reads failed), in which case nothing was changed.
    var prior: UInt8?
    /// Automations were on, and go on again.
    var automationsPaused = false

    /// Blocking; call off the main thread.
    static func engage(_ transport: any DeviceTransport) -> DeviceRuntimeMute {
        var mute = DeviceRuntimeMute(prior: nil)
        mute.pauseAutomations(transport)
        guard transport.implements(VC.ROUTE.USER_MUTE, set: true) != false,
              let d = transport.getData(VC.ROUTE.USER_MUTE, length: 1), let prior = d.first,
              transport.setAndWait(VC.ROUTE.USER_MUTE, data: Data([1])) == .ok else { return mute }
        mute.prior = prior
        return mute
    }

    var isEngaged: Bool { prior != nil }

    mutating func release(_ transport: any DeviceTransport) {
        if let prior {
            _ = transport.setAndWait(VC.ROUTE.USER_MUTE, data: Data([prior != 0 ? 1 : 0]))
        }
        resumeAutomations(transport)
    }

    /// Automations, when they are on, stop reacting.
    mutating func pauseAutomations(_ transport: any DeviceTransport) {
        guard transport.implements(VC.CS.AUTO_ARM, set: true) != false,
              transport.getData(VC.CS.AUTO_ARM, length: 1)?.first == CS_AUTO_ARM_ON,
              transport.setAndWait(VC.CS.AUTO_ARM, data: Data([CS_AUTO_ARM_OFF])) == .ok else { return }
        automationsPaused = true
    }

    /// Automations react to what changes from now on.
    mutating func resumeAutomations(_ transport: any DeviceTransport) {
        guard automationsPaused else { return }
        automationsPaused = false
        _ = transport.setAndWait(VC.CS.AUTO_ARM, data: Data([CS_AUTO_ARM_ON]))
    }
}

// MARK: - Input and volume

/// The input and volumes in use.  Loading a preset may change them, and they
/// are not part of its sound, so a flow that loads presets puts them back.
struct DeviceListening {
    private let input, userVolume, masterVolume: Data?

    /// Blocking, like `putBack`; call off the main thread.
    static func read(_ transport: any DeviceTransport) -> DeviceListening {
        DeviceListening(input: transport.getData(VC.INPUT.SOURCE, length: 1),
                        userVolume: transport.getData(VC.ROUTE.USER_VOLUME, length: 4),
                        masterVolume: transport.getData(VC.ROUTE.MASTER_VOLUME, length: 4))
    }

    /// Returns when the device uses them again.  Says so when it does not.
    func putBack(_ transport: any DeviceTransport) {
        var done = true
        for (command, was) in [(VC.ROUTE.USER_VOLUME, userVolume), (VC.ROUTE.MASTER_VOLUME, masterVolume)] {
            guard let was, transport.getData(command, length: 4) != was else { continue }
            done = transport.setAndWait(command, data: was) == .ok && done
        }
        // Sent even when it still reads the same: that cancels a switch the load queued.
        if let input {
            done = transport.setAndWait(VC.INPUT.SOURCE, data: input) == .ok && Self.waitForInput(transport, input) && done
        }
        if !done { DeviceRefusal.notice.show("The input or volume could not be put back", lines: 2) }
    }

    /// The device switches on its main loop, after a fade to silence.
    private static func waitForInput(_ transport: any DeviceTransport, _ input: Data) -> Bool {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if transport.getData(VC.INPUT.SOURCE, length: 1) == input { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return false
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

    /// Sets what the active preset recalls and waits until the wiring has
    /// followed.  Nil when done, or why not.
    static func setRecall(_ vm: DSPViewModel, _ recall: PresetRecall) -> String? {
        let transport = vm.transport
        let status = transport.setAndWait(VC.STORE.PRESET_RECALL, data: Data([recall.rawValue]))
        guard status == .ok else { return VendorRefusal(command: VC.STORE.PRESET_RECALL, value: 0, status: status).reason }
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let state = transport.getData(VC.STORE.SAVE_STATE, length: DeviceSaveState.replyLength)
                .flatMap(DeviceSaveState.init(reply:))
            if let state, state.flags.contains(.presetWiring) == recall.contains(.wiring) {
                // The pins themselves follow on the device's main loop.
                Thread.sleep(forTimeInterval: 0.3)
                vm.fetchAllParams()
                return nil
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return "the device did not change the wiring"
    }
}

// MARK: - Backup

enum DeviceBackupCapture {

    enum Failure: Error {
        case locked
        case failed(String)
    }

    static func reason(_ error: Error) -> String {
        (error as? DeviceSaveHold.Refused)?.message ?? error.localizedDescription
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
            // Loading slots moves the input and the volume, which are put back at the end.
            let hold: DeviceSaveHold
            do { hold = try DeviceSaveHold(transport) } catch {
                transport.releaseDeviceLock()
                finish(.failure(.failed(Self.reason(error))))
                return
            }
            let listening = DeviceListening.read(transport)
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
            vm.saving.fetch()
            let sources = transport.implements(VC.RADIO.WL_SOURCES, set: false) == true
                ? transport.getData(VC.RADIO.WL_SOURCES, length: WirelessSwitches.replyLength)
                    .flatMap(WirelessSources.init(reply:))
                : nil
            let vbanName = sources?.row(WirelessSources.vban)?.isBuilt == true
                && transport.implements(VC.RADIO.VBAN_NAME, set: false) != false
                ? transport.getData(VC.RADIO.VBAN_NAME, length: VbanStreamName.replyLength).flatMap(VbanStreamName.init(reply:))
                : nil
            vm.fetchAllParams()
            guard transport.generation == generation else {
                transport.releaseDeviceLock()
                finish(.failure(.failed("The device changed during the backup.")))
                return
            }

            var backup = DeviceStateCapture.onMain(vm: vm, sources: sources, vbanName: vbanName)
            let active = backup.device.activeSlot ?? 0
            let slots = (0..<DeviceRestorePlanner.presetSlotCount).filter { occupied & UInt16(1 << $0) != 0 }

            // The live state is the active slot (the caller checked there are
            // no unsaved changes), so it is captured without a load.
            if slots.contains(active) {
                backup.presets.append(DeviceStepsCapture.entry(vm: vm, slot: active))
            }

            // The device's own wiring shows only while no preset replaces it.
            var deviceIO: PresetDocument.IoBlock?
            func noteDeviceIO() {
                DeviceSteps.onMain {
                    guard deviceIO == nil, !vm.presetRecall.contains(.wiring) else { return }
                    deviceIO = PresetDocument.capture(from: vm).io.sharedWiring
                }
            }
            noteDeviceIO()

            let others = slots.filter { $0 != active }
            var mute = DeviceRuntimeMute(prior: nil)
            if !others.isEmpty || deviceIO == nil { mute = DeviceRuntimeMute.engage(transport) }

            var failure: String?
            var reload = !others.isEmpty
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
                noteDeviceIO()
            }
            if deviceIO == nil, failure == nil {
                // Every preset has its own.  The reload below undoes this.
                reload = true
                let recall = DeviceSteps.onMain { vm.presetRecall }
                if let why = DeviceSteps.setRecall(vm, recall.subtracting(.wiring)) {
                    failure = "The device's own wiring could not be read (\(why))."
                }
                noteDeviceIO()
            }
            if let deviceIO { backup.device.outputConfig?.io = deviceIO }

            // Put the original slot back, success or not.
            if reload, transport.generation == generation {
                report("Reloading the original preset...", 1)
                _ = DeviceSteps.renewLock(transport, reason: reason)
                if vm.loadPreset(slot: active) == PRESET_OK {
                    _ = DeviceSteps.waitForActive(transport, slot: active, timeout: 5)
                } else if failure == nil {
                    failure = "The original preset slot \(active + 1) could not be reloaded."
                }
                if transport.generation == generation { listening.putBack(transport) }
                vm.fetchAllParams()
            }
            if transport.generation == generation { mute.release(transport) }
            _ = hold.save()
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
    static func onMain(vm: DSPViewModel, sources: WirelessSources?, vbanName: VbanStreamName? = nil) -> DeviceBackup {
        DeviceSteps.onMain { capture(vm: vm, sources: sources, vbanName: vbanName) }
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

    private static func capture(vm: DSPViewModel, sources: WirelessSources?, vbanName: VbanStreamName?) -> DeviceBackup {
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
        d.masterVolumeDb = vm.masterVolumeDB
        d.startupVolume = vm.saving.startupVolume
        d.savePolicy = vm.saving.policy
        if vm.lgSoundSyncSupported { d.lgSoundSyncEnabled = vm.lgSoundSyncEnabled }
        if vm.outputLatencySupported { d.outputLatencyId = Int(vm.outputLatencyStatus.requestedId) }
        if vm.dacHwMuteSupported { d.dacHwMute = PresetDocument.DacHwMuteBlock(vm.dacHwMuteConfig) }
        var oc = DeviceBackup.OutputConfigBlock()
        oc.io = live.io
        oc.io.dacHwMute = nil   // kept once, in `dacHwMute`
        let limiters = live.channels.filter(\.isOutput)
            .sorted { ($0.outputIndex ?? 0) < ($1.outputIndex ?? 0) }.compactMap(\.limiter)
        oc.limiters = limiters.isEmpty ? nil : limiters
        oc.decode = live.decode
        d.outputConfig = oc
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
                if vm.csDisplayPowerSupported { cs.displayPower = vm.csDisplayPower.toData().hexString }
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
    /// Keeps the device from storing a half-done restore.
    private var hold: DeviceSaveHold?
    private var automationsWereArmed = false
    /// Whether automations are on is the backup's to say.
    private var controlsReplaced = false
    /// The preset and input an early stop goes back to.
    private var before = (slot: 0, input: INPUT_SOURCE_USB)
    private var soundReplaced = false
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
            do { hold = try DeviceSaveHold(transport) } catch {
                report.aborted = DeviceBackupCapture.reason(error)
                transport.releaseDeviceLock()
                DispatchQueue.main.async(execute: finish)
                return
            }
            before = DeviceSteps.onMain { (vm.activePresetSlot, vm.inputSource) }
            mute = DeviceRuntimeMute.engage(transport)
            report.muted = mute.isEngaged
            automationsWereArmed = mute.automationsPaused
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
        case .wiring:                  wiring(then: next)
        case .masterVolume:            masterVolume(); next()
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
        case .wiring:                  return "Inputs and outputs"
        case .masterVolume:            return "Master volume"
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
        if sameDevice {
            DispatchQueue.main.async { self.progress("Saving...", 1) }
            if report.aborted != nil {
                if hold?.discard() != true { report.skip("The earlier device settings could not all be put back") }
                mute.pauseAutomations(transport)
                if soundReplaced { reloadSound() } else { putInputBack() }
            } else {
                // Stored as they are to stay.
                if controlsReplaced { mute.automationsPaused = false }
                mute.resumeAutomations(transport)
                if hold?.save() != true {
                    report.skip("The device settings are active but could not be stored. Use Save Now in Settings to try again")
                }
                mute.pauseAutomations(transport)
            }
            // Its own wiring gave way to the device's, and no restored preset took its place.
            if report.aborted == nil, soundReplaced, backup.presets.isEmpty { reloadSound() }
        }
        hold = nil
        phase = ""
        if sameDevice {
            DispatchQueue.main.async { self.progress("Reading the device back...", 1) }
            vm.fetchAll()
            mute.release(transport)
            vm.fetchCsAutoStatus()
        }
        transport.releaseDeviceLock()
        guard sameDevice else { return }
        DeviceSteps.onMain {
            SettingsHistory.shared.forget()
            AppState.shared.wirelessSwitches.refresh(discardingEdits: true)
        }
    }

    /// The preset that was active, in place of a half-restored one or without its wiring.
    private func reloadSound() {
        guard vm.loadPreset(slot: before.slot) == PRESET_OK,
              DeviceSteps.waitForActive(transport, slot: before.slot, timeout: 5) else {
            report.skip("The preset that was active could not be loaded again")
            return
        }
        putInputBack()
    }

    private func putInputBack() {
        guard transport.getData(VC.INPUT.SOURCE, length: 1)?.first.map(Int.init) != before.input else { return }
        if vm.setInputSourceAndWait(before.input) != PIN_CONFIG_SUCCESS { report.skip("The input could not be put back") }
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
            controlsReplaced = true
            if state.automations, vm.fetchCsAutoStatus()?.isArmed ?? state.armed {
                automationsWereArmed = true
                _ = vm.setCsAutoArm(CS_AUTO_ARM_OFF)
            }
            for (slot, b) in state.cs.enumerated() where b.isConfigured {
                _ = vm.setCsBinding(slot: slot, binding: CsBinding())
            }
        }
        if backup.controlInterfaces != nil, state.ifaces, isLocalUSB {
            if state.uart.enabled {
                var c = state.uart; c.enabled = false; _ = vm.setUartCtrlConfig(c)
            }
            if state.i2c.enabled {
                var c = state.i2c; c.enabled = false; _ = vm.setI2cCtrlConfig(c)
            }
        }
        if backup.device.dacHwMute != nil, var m = state.mute, m.enabled {
            m.enabled = false
            _ = transport.setAndWait(VC.OUTPUT.DAC_MUTE_CONFIG, data: m.toData())
            Thread.sleep(forTimeInterval: 0.15)
            vm.fetchDacHwMuteConfig()
        }
        DispatchQueue.main.async { self.vm.refreshPinMap(force: true) }
    }

    private func deviceSettings() {
        let d = backup.device
        let cur = DeviceSteps.onMain {
            (nameOK: vm.deviceNameSupported, name: vm.deviceName,
             namesOK: vm.inputSourceNamesSupported, names: vm.inputSourceNames,
             lgOK: vm.lgSoundSyncSupported)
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
        if let on = backup.lgSoundSyncEnabled {
            if cur.lgOK {
                vm.setLgSoundSyncEnabled(on)
                report.restored("LG Sound Sync")
            } else if on {
                report.skip("LG Sound Sync (not supported by this firmware)")
            }
        }
        if let policy = d.savePolicy {
            DeviceSteps.onMain { vm.saving.setPolicy(policy) }
            report.restored("When settings are saved")
        }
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
        DeviceSteps.onMain {}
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

    private func wiring(then next: @escaping () -> Void) {
        guard var doc = backup.wiring else { next(); return }
        doc.io.dacHwMute = nil
        // The writes must not land in a preset that has its own.
        let recall = DeviceSteps.onMain { vm.presetRecall }
        if recall.contains(.wiring) {
            soundReplaced = true
            if let why = DeviceSteps.setRecall(vm, recall.subtracting(.wiring)) {
                report.skip("Inputs and outputs (\(why))")
                next()
                return
            }
        }
        let options = PresetApplyOptions(audioProcessing: false, volumeLevels: false,
                                         hardwareIO: true, restoreMode: true)
        // An input cannot be switched off while it plays, and each preset chooses its own.
        if !backup.presets.isEmpty, before.input != INPUT_SOURCE_USB {
            let device = ViewModelPinIODevice(vm)
            if device.perform(.inputSource(INPUT_SOURCE_USB)) != PIN_CONFIG_SUCCESS
                || !device.waitForApply(.inputSource(INPUT_SOURCE_USB)) {
                report.skip("The input in use could not be left, so it may keep its old settings")
            }
        }
        DispatchQueue.main.async { [self] in
            PresetDocumentApply.apply(doc, to: vm, options: options, holdingLock: true) { [self] applied in
                work.async { [self] in
                    merge(applied, prefix: "Inputs and outputs")
                    report.restored("Inputs and outputs")
                    next()
                }
            }
        }
    }

    private func masterVolume() {
        DeviceSteps.onMain {
            if let db = backup.masterVolumeDb { vm.setMasterVolume(db) }
            if let start = backup.startupVolume { vm.saving.setStartupVolume(start) }
        }
        report.restored("Master volume")
    }

    private func preset(_ slot: Int, then next: @escaping () -> Void) {
        guard let entry = backup.presets.first(where: { $0.slot == slot }) else { next(); return }
        var doc = entry.document
        doc.io.dacHwMute = nil
        let label = "Preset \(presetLabel(slot))"
        let lost = backup.settingsLost(of: entry)
        if !lost.isEmpty {
            report.skip("\(label): its own \(ListFormatter.localizedString(byJoining: lost)) (now one setting for the whole device, taken from the startup preset)")
        }
        soundReplaced = true
        var recall = backup.recall(of: entry)
        let current = DeviceSteps.onMain { vm.presetRecall }
        // Own wiring starts from the device's, not from the preset restored before this one.
        let why = recall.contains(.wiring) && current.contains(.wiring)
            ? DeviceSteps.setRecall(vm, current.subtracting(.wiring)) : nil
        if let why = why ?? DeviceSteps.setRecall(vm, recall) {
            report.skip("\(label): what it brings back besides its sound (\(why))")
            recall.remove(.wiring)
        }
        if let db = recall.contains(.masterVolume) ? doc.global.masterVolumeDb : backup.masterVolumeDb {
            DeviceSteps.onMain { vm.setMasterVolume(db) }
        }
        let options = PresetApplyOptions(audioProcessing: true, volumeLevels: true,
                                         hardwareIO: recall.contains(.wiring), onlyPresetWiring: true, restoreMode: true)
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

    /// Runs on `work`, and returns when the device has stored the preset.
    private func savePreset(_ slot: Int, name: String, label: String) {
        DeviceSteps.waitForBands(vm)
        // Settle the other deferred writes the apply queued.
        Thread.sleep(forTimeInterval: 0.3)
        guard transport.generation == generation else { return }
        // Named first: the save stores the name with the preset, which an early stop then keeps.
        let oldName = DeviceSteps.onMain { vm.presetNames[slot] }
        vm.setPresetName(slot: slot, name: name)
        let status = vm.savePresetUnlocked(slot: slot)
        guard status == PRESET_OK else {
            if transport.generation == generation { vm.setPresetName(slot: slot, name: oldName) }
            report.skip("\(label) could not be saved (\(presetFailureText(status)))")
            return
        }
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
             live: vm.controlsConfig)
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
        DispatchQueue.main.async { SettingsHistory.shared.beginCsOperation(isEdit: false) }
        defer { DispatchQueue.main.async { SettingsHistory.shared.endCsOperation() } }
        vm.writeControls(ControlsConfig(bindings: plan.bindings, names: plan.names, irCommands: plan.irCommands,
                                        macros: plan.macros, triggers: plan.triggers,
                                        armed: cur.caps.automationsSupported
                                            ? block.automationsArmed ?? automationsWereArmed : nil,
                                        displayConfig: plan.displayConfig, displayPower: plan.displayPower,
                                        displayPages: plan.displayPages),
                         over: cur.live, on: generation,
                         check: { if $0 != PIN_CONFIG_SUCCESS { report.skip("\($1) was refused (\(Self.csStatusText($0)))") } },
                         skip: report.skip)
        report.controlSurfaceRecords = plan.configuredCount
        report.restored("Control surfaces")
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
            if s == PIN_CONFIG_SUCCESS { report.restored("UART control interface") }
            else { report.skip("UART control interface was refused (\(Self.csStatusText(s)))") }
        } else if uart != nil {
            report.restored("UART control interface")
        }
        if let i2c, i2c != cur.2 {
            let s = vm.setI2cCtrlConfig(i2c)
            if s == PIN_CONFIG_SUCCESS { report.restored("I2C control interface") }
            else { report.skip("I2C control interface was refused (\(Self.csStatusText(s)))") }
        } else if i2c != nil {
            report.restored("I2C control interface")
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
        case 0xFF:                     return "no answer from the device"
        default:                       return String(format: "status 0x%02X", status)
        }
    }
}
