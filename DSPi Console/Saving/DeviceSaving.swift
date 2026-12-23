import Combine
import Foundation

// How the device stores its settings.  The device saves by itself; this shows
// what it is doing and holds the few settings that belong to saving.  Wire
// layouts: the firmware's save_policy.h, NOTIFY_EVT_SAVE_STATE in notify.h.

// MARK: - Wire values

struct DeviceSaveState: Equatable {
    struct Flags: OptionSet {
        let rawValue: UInt16
        static let soundChanged   = Flags(rawValue: 0x0001)
        static let devicePending  = Flags(rawValue: 0x0002)
        /// A remembered value such as the volume.
        static let valuePending   = Flags(rawValue: 0x0004)
        static let waitsForSilence = Flags(rawValue: 0x0008)
        static let held           = Flags(rawValue: 0x0010)
        static let writeFailed    = Flags(rawValue: 0x0020)
        static let rolledBack     = Flags(rawValue: 0x0040)
        static let listRebuilt    = Flags(rawValue: 0x0080)
        static let temporary      = Flags(rawValue: 0x0100)
        static let soundAutomatic = Flags(rawValue: 0x0200)
        /// The active preset has wiring of its own, and it is in use.
        static let presetWiring   = Flags(rawValue: 0x0400)
    }
    static let replyLength: UInt16 = 16
    static let atSilence: UInt8 = 0xFF

    var flags: Flags
    var seconds: UInt8
    var lastResult: UInt8

    init(flags: Flags, seconds: UInt8 = 0, lastResult: UInt8 = 0) {
        self.flags = flags
        self.seconds = seconds
        self.lastResult = lastResult
    }

    init?(reply: Data) {
        guard reply.count >= Int(Self.replyLength) else { return nil }
        let b = [UInt8](reply)
        self.init(flags: Flags(rawValue: UInt16(b[0]) | UInt16(b[1]) << 8), seconds: b[3], lastResult: b[2])
    }

    init?(notification p: Data) {
        let b = [UInt8](p)
        guard b.count >= 8, b[0] == NOTIFY_V2_VERSION, b[1] == NOTIFY_EVT_SAVE_STATE else { return nil }
        self.init(flags: Flags(rawValue: UInt16(b[4]) | UInt16(b[5]) << 8), seconds: b[6], lastResult: b[7])
    }

    var isPending: Bool { !flags.isDisjoint(with: [.devicePending, .valuePending]) }
}

/// STORE.SAVE_POLICY.  Volume and limiter changes wait for silence in both modes.
struct SavePolicy: Equatable, Codable {
    static let secondsRange = 1...60
    var atSilence = false
    var seconds = 3

    init(atSilence: Bool = false, seconds: Int = 3) { self.atSilence = atSilence; self.seconds = seconds }
    init?(reply: Data) {
        guard reply.count >= 2, let mode = reply.first else { return nil }
        self.init(atSilence: mode == 1, seconds: Int(reply[reply.startIndex + 1]))
    }
    var payload: Data {
        Data([atSilence ? 1 : 0, UInt8(min(max(seconds, Self.secondsRange.lowerBound), Self.secondsRange.upperBound))])
    }
}

/// ROUTE.STARTUP_VOLUME: the master volume the device starts with.
struct StartupVolume: Equatable, Codable {
    var fixed = false
    var db: Float = -20

    init(fixed: Bool = false, db: Float = -20) { self.fixed = fixed; self.db = db }
    init?(reply: Data) {
        guard reply.count >= 5, let mode = reply.first else { return nil }
        self.init(fixed: mode == 1, db: reply.dropFirst().withUnsafeBytes { $0.loadUnaligned(as: Float.self) })
    }
    var payload: Data {
        var d = Data([fixed ? 1 : 0])
        withUnsafeBytes(of: db) { d.append(contentsOf: $0) }
        return d
    }
}

/// STORE.PRESET_RECALL: what the active preset brings back besides its sound.
/// What it does not recall stays as the device has it.
struct PresetRecall: OptionSet, Hashable {
    let rawValue: UInt8
    static let input           = PresetRecall(rawValue: 0x01)
    static let listeningVolume = PresetRecall(rawValue: 0x02)
    static let masterVolume    = PresetRecall(rawValue: 0x04)
    static let wiring          = PresetRecall(rawValue: 0x08)
    /// A preset saved before this existed brings these back.
    static let usual: PresetRecall = [.input, .listeningVolume]
    static let all: PresetRecall = [.input, .listeningVolume, .masterVolume, .wiring]
}

/// STORE.TEMPORARY: device settings a knob or an automation changed.  They
/// last until a restart unless they are kept.
struct TemporaryChanges: Equatable {
    var limiters: UInt16 = 0
    var latency = false
    var lgSoundSync = false
    var automaticRuns = false
    var byAutomation = false

    init() {}
    init?(reply: Data) {
        guard reply.count >= 4 else { return nil }
        let b = [UInt8](reply)
        limiters = UInt16(b[0]) | UInt16(b[1]) << 8
        latency = b[2] & 1 != 0
        lgSoundSync = b[2] & 2 != 0
        automaticRuns = b[2] & 4 != 0
        byAutomation = b[3] & 1 != 0
    }

    var isEmpty: Bool { limiters == 0 && !latency && !lgSoundSync && !automaticRuns }

    /// Only this output's limiter.
    func isOnlyLimiter(of output: Int) -> Bool {
        limiters == 1 << UInt16(output) && !latency && !lgSoundSync && !automaticRuns
    }

    /// "The limiter of Woofer L and output latency", for "... changed by a control".
    func subject(outputName: (Int) -> String) -> String {
        var parts: [String] = []
        let outputs = (0..<16).filter { limiters & (1 << UInt16($0)) != 0 }
        if outputs.count > 3 {
            parts.append("\(outputs.count) limiters")
        } else if !outputs.isEmpty {
            parts.append((outputs.count == 1 ? "limiter of " : "limiters of ")
                + ListFormatter.localizedString(byJoining: outputs.map(outputName)))
        }
        if latency { parts.append("output latency") }
        if lgSoundSync { parts.append("LG Sound Sync") }
        if automaticRuns { parts.append("Automatic Runs") }
        let text = ListFormatter.localizedString(byJoining: parts)
        return text.prefix(1).uppercased() + text.dropFirst()
    }
}

// MARK: - What to show

/// The save status in one line, most important first.
enum SaveStatus: Equatable {
    case failed
    case held
    case atSilence(volumeOnly: Bool)
    case saving(seconds: Int)
    case saved

    init(_ s: DeviceSaveState) {
        if s.flags.contains(.writeFailed) { self = .failed }
        else if s.flags.contains(.held) { self = .held }
        else if !s.isPending { self = .saved }
        else if s.seconds == DeviceSaveState.atSilence {
            self = .atSilence(volumeOnly: !s.flags.contains(.devicePending))
        } else { self = .saving(seconds: Int(s.seconds)) }
    }

    var title: String {
        switch self {
        case .failed:                return "The last save did not work"
        case .held:                  return "Applying changes"
        case .atSilence(let volume): return volume ? "Volume saves when the audio stops" : "Saves when the audio stops"
        case .saving(let s):         return s > 0 ? "Saving in \(s) s" : "Saving"
        case .saved:                 return "All changes saved"
        }
    }

    var detail: String {
        switch self {
        case .failed:    return "Your changes are active but not stored yet. The device tries again after the next change."
        case .held:      return "The device saves everything at once when this has finished."
        case .atSilence: return "Changes are active now. Saving mutes the audio for a moment, so the device waits until nothing is playing."
        case .saving:    return "Changes are active now. Further changes start the wait again."
        case .saved:     return "Everything on this page is stored on the device."
        }
    }

    var canSaveNow: Bool {
        switch self {
        case .failed, .atSilence, .saving: return true
        case .held, .saved:                return false
        }
    }
}

// MARK: - Model

/// The connected device's save state and settings.  Main thread unless noted.
final class DeviceSaving: ObservableObject {
    /// Nil without a device, and on firmware that does not save by itself.
    @Published private(set) var state: DeviceSaveState?
    @Published private(set) var policy: SavePolicy?
    @Published private(set) var startupVolume: StartupVolume?
    @Published private(set) var temporary = TemporaryChanges()
    /// The last save or clear of a preset that the device can take back.
    @Published private(set) var presetUndo: PresetUndo?

    private let transport: any DeviceTransport
    private let reads = DispatchQueue(label: "com.weeblabs.dspi.save-state", qos: .utility)
    private var ticking = false

    init(transport: any DeviceTransport) { self.transport = transport }

    var status: SaveStatus? { state.map(SaveStatus.init) }

    /// A limiter or other device setting that is not stored until the audio stops.
    var deviceWaitsForSilence: Bool { status == .atSilence(volumeOnly: false) }

    var soundChanged: Bool { state?.flags.contains(.soundChanged) == true }
    /// Wiring changes go to the active preset, not to the device's settings.
    var wiringIsPresets: Bool { state?.flags.contains(.presetWiring) == true }

    // MARK: Reads

    /// Everything, at connect and after another client's changes.  Blocks; call
    /// off the main thread.
    func fetch(afterConnect: Bool = false) {
        let supported = transport.implements(VC.STORE.SAVE_STATE, set: false) != false
        let state = supported ? transport.getData(VC.STORE.SAVE_STATE, length: DeviceSaveState.replyLength)
            .flatMap(DeviceSaveState.init(reply:)) : nil
        let policy = state == nil ? nil : transport.getData(VC.STORE.SAVE_POLICY, length: 2).flatMap(SavePolicy.init(reply:))
        let volume = state == nil ? nil : transport.getData(VC.ROUTE.STARTUP_VOLUME, length: 5).flatMap(StartupVolume.init(reply:))
        DispatchQueue.main.async {
            self.policy = policy
            self.startupVolume = volume
            self.apply(state)
            if afterConnect, let flags = state?.flags { self.announce(flags) }
        }
    }

    func clear() {
        state = nil
        policy = nil
        startupVolume = nil
        temporary = TemporaryChanges()
        presetUndo = nil
    }

    func apply(_ undo: PresetUndo?) { if presetUndo != undo { presetUndo = undo } }

    /// NOTIFY_EVT_SAVE_STATE and every read end here.
    func apply(_ new: DeviceSaveState?) {
        let showsTemporary = new?.flags.contains(.temporary) == true
        if showsTemporary { readTemporary() } else if !temporary.isEmpty { temporary = TemporaryChanges() }
        if state != new { state = new }
        tick()
    }

    /// The countdown is not announced, so it is read while one runs.
    private func tick() {
        guard !ticking, let state, state.isPending, state.seconds != DeviceSaveState.atSilence else { return }
        ticking = true
        reads.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            let new = self.transport.getData(VC.STORE.SAVE_STATE, length: DeviceSaveState.replyLength)
                .flatMap(DeviceSaveState.init(reply:))
            DispatchQueue.main.async {
                self.ticking = false
                if let new, self.state != nil { self.apply(new) }
            }
        }
    }

    private func readTemporary() {
        reads.async { [weak self] in
            guard let self, let new = self.transport.getData(VC.STORE.TEMPORARY, length: 4)
                .flatMap(TemporaryChanges.init(reply:)) else { return }
            DispatchQueue.main.async { if self.temporary != new { self.temporary = new } }
        }
    }

    /// What the last start of the device had to put right.
    private func announce(_ flags: DeviceSaveState.Flags) {
        if flags.contains(.rolledBack) {
            DeviceRefusal.notice.show("The last settings change was undone because the device stopped working right after it",
                                      seconds: 20, lines: 2)
        } else if flags.contains(.listRebuilt) {
            DeviceRefusal.notice.show("The device rebuilt its preset list. Check the preset names and the startup preset.",
                                      seconds: 20, lines: 2)
        }
    }

    // MARK: Writes

    func saveNow() { transport.send(VC.STORE.SAVE_NOW) }

    func setPolicy(_ new: SavePolicy) {
        policy = new
        transport.send(VC.STORE.SAVE_POLICY, data: new.payload)
    }

    func setStartupVolume(_ new: StartupVolume) {
        startupVolume = new
        transport.send(VC.ROUTE.STARTUP_VOLUME, data: new.payload)
    }

    func keepTemporary() { transport.send(VC.STORE.TEMPORARY, data: Data([1])) }
    /// The device announces each value it puts back.
    func undoTemporary() { transport.send(VC.STORE.TEMPORARY, data: Data([2])) }
}

// MARK: - Hold

/// STORE.SAVE_HOLD around a flow of many writes: the device stores them in one
/// go at the end, or puts back what it had if this app stops in between.
final class DeviceSaveHold {
    struct Refused: Error { let message: String }

    private enum Op: UInt8 { case save = 0, hold = 1, discard = 2 }
    private let transport: any DeviceTransport
    private let generation: UInt64
    /// Repeats the hold.  Ending goes through it too, so a repeat can never
    /// follow the end and start a new hold.
    private let queue = DispatchQueue(label: "com.weeblabs.dspi.save-hold", qos: .utility)
    private var timer: DispatchSourceTimer?

    /// Throws `Refused` when the device does not take it.  Blocks; call off the main thread.
    init(_ transport: any DeviceTransport) throws {
        self.transport = transport
        generation = transport.generation
        let status = send(.hold)
        guard status == .ok else {
            switch status {
            case .unsupported, .vcUnknown:
                throw Refused(message: "This version of DSPi Console needs newer firmware on the device. Update the firmware first.")
            default:
                let reason = VendorRefusal(command: VC.STORE.SAVE_HOLD, value: 0, status: status).reason
                throw Refused(message: "The device could not be prepared (\(reason)). Nothing was changed.")
            }
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        // The device gives up after 10 s without one.
        timer.schedule(deadline: .now() + 3, repeating: 3)
        timer.setEventHandler { [weak self] in _ = self?.send(.hold) }
        timer.resume()
        self.timer = timer
    }

    deinit { timer?.cancel() }

    private func send(_ op: Op) -> LinkStatus {
        guard transport.generation == generation else { return .noDevice }
        return transport.setAndWait(VC.STORE.SAVE_HOLD, data: Data([op.rawValue]))
    }

    /// Ends the hold and waits for the save.  True when everything is stored.
    func save() -> Bool {
        // The device reports an earlier failure until a save works.
        let failedBefore = state()?.flags.contains(.writeFailed) == true
        return end(.save) && waitUntilDone(giveUpOnFailure: !failedBefore) { !$0.isPending }
    }

    /// Ends the hold and waits until the stored settings are back.
    func discard() -> Bool { end(.discard) && waitUntilDone(giveUpOnFailure: false) { !$0.flags.contains(.held) } }

    private func end(_ op: Op) -> Bool {
        queue.sync {
            timer?.cancel()
            timer = nil
            return send(op) == .ok
        }
    }

    private func state() -> DeviceSaveState? {
        transport.getData(VC.STORE.SAVE_STATE, length: DeviceSaveState.replyLength).flatMap(DeviceSaveState.init(reply:))
    }

    private func waitUntilDone(giveUpOnFailure: Bool, _ done: (DeviceSaveState) -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline, transport.generation == generation {
            Thread.sleep(forTimeInterval: 0.1)
            guard let s = state() else { continue }
            if done(s) { return true }
            if giveUpOnFailure, s.flags.contains(.writeFailed) { return false }
        }
        return false
    }
}
