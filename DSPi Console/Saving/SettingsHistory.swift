import Combine
import Foundation

/// Undo for the Settings window.  Every edit there takes effect at once and the
/// device stores it by itself, so going back means writing the earlier values
/// again.  An edit announces itself just before it lands with one of the
/// `willEdit` calls, which record what the device holds.  Main thread.
final class SettingsHistory: ObservableObject {
    static let shared = SettingsHistory()

    struct Wiring: Equatable {
        var io: PinIOConfig
        var decode: DecodeConfig
    }

    struct Device: Equatable {
        var startupMode: Int
        var defaultSlot: Int
        var savePolicy: SavePolicy?
        var startupVolume: StartupVolume?
        var dacMute: DacHwMuteConfig
        var latencyId: UInt8?
        var lgSoundSync: Bool
        var name: String
        var sourceNames: [String]
    }

    enum Entry: Equatable {
        case wiring(Wiring)
        case controls(ControlsConfig)
        case device(Device)

        var subject: String {
            switch self {
            case .wiring:   return "inputs, outputs and pins"
            case .controls: return "controls"
            case .device:   return "device settings"
            }
        }
        func isSameKind(as other: Entry) -> Bool { subject == other.subject }
    }

    @Published private(set) var entries: [Entry] = []
    @Published private(set) var isUndoing = false
    /// True while a deferred controls operation is in flight.  They share one
    /// device status channel, so everything that starts one waits for this.
    @Published private(set) var csBusy = false
    /// Counts undone control edits, so the page seeds its drafts again.
    @Published private(set) var controlsRestored = 0

    private static let limit = 50
    /// Edits closer together than this are one step, such as a slider's.
    private static let stepGap: TimeInterval = 1

    private var csOpsInFlight = 0
    private var lastEdit = Date.distantPast
    private var lastSerial: String?
    private var cancellables = Set<AnyCancellable>()
    private var vm: DSPViewModel { AppState.shared.viewModel }

    private init() {
        // The entries hold one device's values and must never reach another.
        AppState.shared.viewModel.$selectedDevice
            .compactMap { $0?.serial }
            .receive(on: RunLoop.main)
            .sink { [weak self] serial in
                guard let self else { return }
                if let last = self.lastSerial, last != serial { self.forget() }
                self.lastSerial = serial
            }
            .store(in: &cancellables)
        // Wiring belongs to the device or to one preset.  An earlier value must
        // not be written to another owner.
        let vm = AppState.shared.viewModel
        vm.saving.$state.combineLatest(vm.$activePresetSlot)
            .map { state, slot in state?.flags.contains(.presetWiring) == true ? slot : -1 }
            .removeDuplicates()
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.forgetWiring() }
            .store(in: &cancellables)
    }

    private func forgetWiring() {
        entries.removeAll { if case .wiring = $0 { return true } else { return false } }
    }

    var canUndo: Bool { !entries.isEmpty && !isUndoing && !csBusy && vm.isDeviceConnected }

    // MARK: Recording

    func willEditWiring() { record(.wiring(wiring)) }
    func willEditControls() { record(.controls(vm.controlsConfig)) }
    func willEditDevice() { record(.device(device)) }

    /// A restore or an erase replaced everything the entries describe.
    func forget() { entries = [] }

    private var wiring: Wiring { Wiring(io: vm.currentPinIOConfig(), decode: vm.decodeConfig) }

    private var device: Device {
        Device(startupMode: vm.presetStartupMode, defaultSlot: vm.presetDefaultSlot,
               savePolicy: vm.saving.policy, startupVolume: vm.saving.startupVolume,
               dacMute: vm.dacHwMuteConfig,
               latencyId: vm.outputLatencySupported ? vm.outputLatencyStatus.requestedId : nil,
               lgSoundSync: vm.lgSoundSyncEnabled,
               name: vm.deviceName, sourceNames: vm.inputSourceNames)
    }

    private func current(like entry: Entry) -> Entry {
        switch entry {
        case .wiring:   return .wiring(wiring)
        case .controls: return .controls(vm.controlsConfig)
        case .device:   return .device(device)
        }
    }

    func record(_ entry: Entry, at now: Date = Date()) {
        guard !isUndoing else { return }
        let continues = entries.last.map { $0.isSameKind(as: entry) } == true
            && now.timeIntervalSince(lastEdit) < Self.stepGap
        lastEdit = now
        if !continues, entries.last != entry {
            entries.append(entry)
            if entries.count > Self.limit { entries.removeFirst() }
        }
        // An edit the device refused leaves nothing to go back to.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.dropUnchanged() }
    }

    private func dropUnchanged() {
        guard !isUndoing, Date().timeIntervalSince(lastEdit) >= Self.stepGap else { return }
        while let last = entries.last, last == current(like: last) { entries.removeLast() }
    }

    // MARK: Undo

    func undo() {
        guard canUndo else { return }
        lastEdit = .distantPast
        dropUnchanged()
        guard let entry = entries.popLast() else { return }
        isUndoing = true
        let vm = self.vm
        let generation = vm.transport.generation
        let live = current(like: entry)
        DispatchQueue.global(qos: .userInitiated).async {
            var problems: [String] = []
            // Checked before every write: the next device would store what is left.
            let isCurrent = { vm.transport.generation == generation }
            switch (entry, live) {
            case (.wiring(let old), _) where isCurrent():
                problems = Self.restore(old, vm: vm, isCurrent: isCurrent)
            case (.controls(let old), .controls(let now)):
                problems = Self.restore(old, over: now, vm: vm, on: generation)
            case (.device(let old), .device(let now)):
                Self.restore(old, over: now, vm: vm, isCurrent: isCurrent)
            default: break
            }
            DispatchQueue.main.async {
                self.isUndoing = false
                if case .controls = entry { self.controlsRestored += 1 }
                guard vm.transport.generation == generation, !problems.isEmpty else { return }
                DeviceRefusal.notice.show("Undo could not put everything back", detail: problems.joined(separator: "\n"))
            }
        }
    }

    private static func restore(_ old: Wiring, vm: DSPViewModel, isCurrent: () -> Bool) -> [String] {
        let current = DispatchQueue.main.sync { vm.currentPinIOConfig() }
        var target = old.io
        target.inputSource = nil   // chosen in the main window, not here
        let result = vm.applyPinIO(current: current, target: target)
        DispatchQueue.main.sync { if isCurrent(), vm.decodeConfig != old.decode { vm.setDecodeConfig(old.decode) } }
        return result.problems
    }

    private static func restore(_ old: ControlsConfig, over live: ControlsConfig, vm: DSPViewModel,
                                on generation: UInt64) -> [String] {
        var problems: [String] = []
        DispatchQueue.main.sync { SettingsHistory.shared.beginCsOperation(isEdit: false) }
        vm.writeControls(old, over: live, on: generation,
                         check: { if $0 != PIN_CONFIG_SUCCESS { problems.append("\($1) was refused") } },
                         skip: { problems.append($0) })
        DispatchQueue.main.async { SettingsHistory.shared.endCsOperation() }
        return problems
    }

    private static func restore(_ old: Device, over now: Device, vm: DSPViewModel, isCurrent: () -> Bool) {
        func write(_ differs: Bool, _ set: () -> Void) { if differs, isCurrent() { set() } }
        write(old.startupMode != now.startupMode || old.defaultSlot != now.defaultSlot) {
            vm.setPresetStartup(mode: old.startupMode, defaultSlot: old.defaultSlot)
        }
        if let policy = old.savePolicy {
            write(policy != now.savePolicy) { DispatchQueue.main.sync { vm.saving.setPolicy(policy) } }
        }
        if let volume = old.startupVolume {
            write(volume != now.startupVolume) { DispatchQueue.main.sync { vm.saving.setStartupVolume(volume) } }
        }
        write(old.dacMute != now.dacMute) { vm.setDacHwMuteConfig(old.dacMute) }
        if let id = old.latencyId { write(id != now.latencyId) { vm.setOutputLatency(id) } }
        write(old.lgSoundSync != now.lgSoundSync) { vm.setLgSoundSyncEnabled(old.lgSoundSync) }
        write(old.name != now.name) { vm.setDeviceName(old.name) }
        for (source, name) in old.sourceNames.enumerated() where now.sourceNames.indices.contains(source) {
            write(now.sourceNames[source] != name) { vm.setInputSourceName(source: source, name: name) }
        }
    }

    // MARK: Controls operations

    /// Claims the controls status channel.  Every path that ends the operation,
    /// abandoned ones included, releases it exactly once.  A count and not a
    /// flag: the page can go away while its operation still runs.
    func beginCsOperation(isEdit: Bool = true) {
        if isEdit { willEditControls() }
        csOpsInFlight += 1
        csBusy = true
    }

    func endCsOperation() {
        csOpsInFlight = max(0, csOpsInFlight - 1)
        csBusy = csOpsInFlight > 0
    }
}
