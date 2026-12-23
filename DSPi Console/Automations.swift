import Foundation

// Control Surfaces automations (caps v28; firmware automations_spec.md).
// Automation n is macro n plus trigger n: the macro holds the steps, and the
// trigger here says what starts them and what has to be true.

/// One comparison of a function with a value (8 bytes, spec 2.1).
/// An all-zero record is an empty term.
struct CsAutoTerm: Equatable {
    var noun: UInt8 = 0        // Byte 0: CsNoun, never CS_NOUN_MACRO
    var op: UInt8 = 0          // Byte 1: CS_AUTO_OP_*
    var flags: UInt8 = 0       // Byte 2: CS_FLAG_REQUIRE_ALL only, and only with several channels
    var index: UInt8 = 0       // Byte 3: filter band for CS_TARGET_DSP_BAND nouns
    var targets: UInt16 = 0    // Bytes 4-5: channel mask, as CsBinding.targets
    var value: Int16 = 0       // Bytes 6-7: as CsBinding.value

    var isConfigured: Bool { op != CS_AUTO_OP_NONE }

    /// The state an on/off term waits for.  "Is not On" and "is Off" are one test.
    var boolState: Bool { (op == CS_AUTO_OP_NE) != (value != 0) }

    func toData() -> Data {
        let v = UInt16(bitPattern: value)
        return Data([noun, op, flags, index, UInt8(targets & 0xFF), UInt8(targets >> 8), UInt8(v & 0xFF), UInt8(v >> 8)])
    }

    static func fromData(_ data: Data) -> CsAutoTerm? {
        guard data.count >= 8 else { return nil }
        let b = data.startIndex
        return CsAutoTerm(noun: data[b], op: data[b + 1], flags: data[b + 2], index: data[b + 3],
                          targets: UInt16(data[b + 4]) | (UInt16(data[b + 5]) << 8),
                          value: Int16(bitPattern: UInt16(data[b + 6]) | (UInt16(data[b + 7]) << 8)))
    }

    /// The firmware refuses "every channel" on a term with only one.
    func sanitized() -> CsAutoTerm {
        var t = self
        if t.targets.nonzeroBitCount < 2 { t.flags &= ~CS_FLAG_REQUIRE_ALL }
        return t
    }
}

/// What starts an automation and what it requires (54 bytes, spec 2.2).
/// All zero means it only runs by hand.
struct CsAutoTrigger: Equatable {
    var flags: UInt8 = 0
    var holdOff: UInt16 = 0    // 10 ms units
    var release: UInt16 = 0    // 10 ms units; 0 = CS_AUTO_RELEASE_DEFAULT_SECONDS
    var events: [CsAutoTerm] = Array(repeating: CsAutoTerm(), count: CS_AUTO_MAX_EVENTS)
    var conditions: [CsAutoTerm] = Array(repeating: CsAutoTerm(), count: CS_AUTO_MAX_CONDITIONS)

    enum Part: Hashable { case events, conditions }

    var isConfigured: Bool { self != CsAutoTrigger() }
    var isEnabled: Bool { flags & CS_AUTO_FLAG_ENABLED != 0 }
    var eventCount: Int { events.filter(\.isConfigured).count }
    var conditionCount: Int { conditions.filter(\.isConfigured).count }
    /// The release delay in effect, in seconds.
    var releaseSeconds: Float {
        get { release == 0 ? CS_AUTO_RELEASE_DEFAULT_SECONDS : csDecodeStepDelay(release) }
        set { release = newValue == CS_AUTO_RELEASE_DEFAULT_SECONDS ? 0 : max(1, csEncodeStepDelay(newValue)) }
    }

    /// True when the conditions are never read: nothing starts this automation
    /// and manual runs ignore them.
    var conditionsUnused: Bool {
        conditionCount > 0 && !isEnabled && flags & CS_AUTO_FLAG_GATE_MANUAL == 0
    }

    func terms(_ part: Part) -> [CsAutoTerm] { part == .events ? events : conditions }

    mutating func setTerm(_ part: Part, _ i: Int, _ term: CsAutoTerm) {
        if part == .events { events[i] = term.sanitized() } else { conditions[i] = term.sanitized() }
    }

    mutating func setFlag(_ flag: UInt8, _ on: Bool) {
        if on { flags |= flag } else { flags &= ~flag }
    }

    /// Append a term.  The first event brings the defaults of spec 2.2, and a
    /// condition with nothing to start the automation applies to manual runs.
    mutating func add(_ part: Part, _ term: CsAutoTerm) {
        guard let i = terms(part).firstIndex(where: { !$0.isConfigured }) else { return }
        if part == .events, eventCount == 0 {
            setFlag(CS_AUTO_FLAG_ENABLED | CS_AUTO_FLAG_FIRE_AT_BOOT, true)
            holdOff = CS_AUTO_HOLD_OFF_DEFAULT
        }
        if part == .conditions, conditionCount == 0, eventCount == 0 { setFlag(CS_AUTO_FLAG_GATE_MANUAL, true) }
        setTerm(part, i, term)
    }

    /// Remove a term and close the gap.  Settings that lose their meaning go
    /// with it, so an emptied trigger is the all-zero record again.
    mutating func remove(_ part: Part, _ i: Int) {
        var list = terms(part)
        guard list.indices.contains(i) else { return }
        list.remove(at: i)
        list.append(CsAutoTerm())
        if part == .events { events = list } else { conditions = list }
        if eventCount < 2 { setFlag(CS_AUTO_FLAG_ALL_EVENTS, false) }
        if eventCount == 0 {
            setFlag(CS_AUTO_FLAG_ENABLED | CS_AUTO_FLAG_FIRE_AT_BOOT, false)
            holdOff = 0
            release = 0
        }
        if conditionCount == 0 { setFlag(CS_AUTO_FLAG_GATE_MANUAL, false) }
    }

    func toData() -> Data {
        var d = Data([flags, 0, UInt8(holdOff & 0xFF), UInt8(holdOff >> 8), UInt8(release & 0xFF), UInt8(release >> 8)])
        for t in events + conditions { d.append(t.toData()) }
        return d
    }

    static func fromData(_ data: Data) -> CsAutoTrigger? {
        guard data.count >= Int(CS_AUTO_TRIGGER_LEN) else { return nil }
        let b = data.startIndex
        func u16(_ o: Int) -> UInt16 { UInt16(data[b + o]) | (UInt16(data[b + o + 1]) << 8) }
        func terms(_ o: Int, _ n: Int) -> [CsAutoTerm] {
            (0..<n).map { CsAutoTerm.fromData(data[(b + o + $0 * 8)..<(b + o + $0 * 8 + 8)]) ?? CsAutoTerm() }
        }
        return CsAutoTrigger(flags: data[b], holdOff: u16(2), release: u16(4),
                             events: terms(6, CS_AUTO_MAX_EVENTS),
                             conditions: terms(6 + 8 * CS_AUTO_MAX_EVENTS, CS_AUTO_MAX_CONDITIONS))
    }
}

/// CS.AUTO_STATUS response (24 bytes, spec 2.4).
struct CsAutoStatusPacket: Equatable {
    var state: UInt8 = 1                       // bit 0 armed, bit 1 boot window open
    var running: UInt8 = CS_MACRO_NONE         // automation in an automatic run; 0xFF = none
    var pendingMask: UInt8 = 0
    var trippedMask: UInt8 = 0
    var status: [UInt8] = Array(repeating: 0, count: CS_MAX_MACROS)
    var runCount: [UInt8] = Array(repeating: 0, count: CS_MAX_MACROS)   // since boot, stops at 255

    var isArmed: Bool { state & 0x01 != 0 }
    func isPending(_ i: Int) -> Bool { pendingMask & (1 << UInt8(i)) != 0 }
    func isTripped(_ i: Int) -> Bool { trippedMask & (1 << UInt8(i)) != 0 }

    static func fromData(_ data: Data) -> CsAutoStatusPacket? {
        guard data.count >= Int(CS_AUTO_STATUS_LEN) else { return nil }
        let b = data.startIndex
        return CsAutoStatusPacket(state: data[b + 2], running: data[b + 3], pendingMask: data[b + 4],
                                  trippedMask: data[b + 5],
                                  status: Array(data[(b + 8)..<(b + 16)]), runCount: Array(data[(b + 16)..<(b + 24)]))
    }
}

/// A NOTIFY_EVT_CS_AUTOMATION packet.
struct CsAutoEvent: Equatable {
    enum Reason: UInt8 { case started = 1, tripped, conditionFalse, eventEnded, manualRefused }
    var automation: Int
    var reason: Reason?

    init?(notification p: Data) {
        let s = p.startIndex
        guard p.count >= 8, p[s] == 0x02, p[s + 1] == NOTIFY_EVT_CS_AUTOMATION, Int(p[s + 4]) < CS_MAX_MACROS else { return nil }
        automation = Int(p[s + 4])
        reason = Reason(rawValue: p[s + 5])
    }
}

// MARK: - Device access

extension DSPViewModel {
    /// Read one live trigger into `csAutoTriggers[index]`.
    @discardableResult
    func fetchCsAutoTrigger(_ index: Int) -> CsAutoTrigger? {
        guard index >= 0, index < CS_MAX_MACROS,
              let d = transport.getData(VC.CS.AUTO_TRIGGER, value: UInt16(index), length: CS_AUTO_TRIGGER_LEN),
              let trigger = CsAutoTrigger.fromData(d) else { return nil }
        DispatchQueue.main.async { self.csAutoTriggers[index] = trigger }
        return trigger
    }

    /// Read the arm switch, queue, breaker trips and run counts.  A bound control
    /// can move the arm switch, which marks the config dirty on the device, so a
    /// change of it re-reads the dirty flag too.
    @discardableResult
    func fetchCsAutoStatus() -> CsAutoStatusPacket? {
        guard let d = transport.getData(VC.CS.AUTO_STATUS, length: CS_AUTO_STATUS_LEN),
              let st = CsAutoStatusPacket.fromData(d) else { return nil }
        DispatchQueue.main.async {
            let armChanged = self.csAutoStatus.isArmed != st.isArmed
            if self.csAutoStatus != st { self.csAutoStatus = st }
            if armChanged { DispatchQueue.global(qos: .userInitiated).async { self.fetchCsStatus() } }
        }
        return st
    }

    /// Apply one trigger (all zero clears it).  Blocks; call off-main.
    @discardableResult
    func setCsAutoTrigger(_ index: Int, trigger: CsAutoTrigger) -> UInt8 {
        let result = setCsDeferred(VC.CS.AUTO_TRIGGER, value: UInt16(index), data: trigger.toData(),
                                   slot: CS_LAST_SLOT_AUTO_FLAG | UInt8(index))
        fetchCsAutoTrigger(index)
        fetchCsStatus()
        fetchCsAutoStatus()
        return result
    }

    /// Apply a whole automation.  Steps go over one at a time, so its events are
    /// switched off first: an event must never start steps that are half written.
    /// A refused edit puts the old automation back.  Blocks; call off-main.
    @discardableResult
    func setCsAutomation(_ index: Int, macro: CsMacro, trigger: CsAutoTrigger, liveMacro: CsMacro) -> UInt8 {
        guard macro != liveMacro else { return setCsAutoTrigger(index, trigger: trigger) }
        let generation = transport.generation
        // Another controller may have changed the trigger since this app last read it.
        guard let old = fetchCsAutoTrigger(index) else { return 0xFF }
        var r = PIN_CONFIG_SUCCESS
        if old.isEnabled {
            var paused = old
            paused.setFlag(CS_AUTO_FLAG_ENABLED, false)
            r = setCsAutoTrigger(index, trigger: paused)
            // A trigger that stopped validating is refused in any form but the empty one.
            if ![PIN_CONFIG_SUCCESS, CS_STATUS_BUSY, CS_STATUS_PENDING, CS_STATUS_WIRED_ONLY, 0xFF].contains(r) {
                r = setCsAutoTrigger(index, trigger: CsAutoTrigger())
            }
            guard r == PIN_CONFIG_SUCCESS else { return r }
        }
        guard transport.generation == generation else { return 0xFF }
        r = setCsMacro(index, macro: macro)
        guard transport.generation == generation else { return 0xFF }
        if r == PIN_CONFIG_SUCCESS, trigger != old || old.isEnabled {
            r = setCsAutoTrigger(index, trigger: trigger)
        }
        guard r != PIN_CONFIG_SUCCESS, transport.generation == generation else { return r }
        // The old events come back only over the old steps.
        if setCsMacro(index, macro: liveMacro) == PIN_CONFIG_SUCCESS,
           transport.generation == generation, old.isConfigured {
            setCsAutoTrigger(index, trigger: old)
        }
        return r
    }

    /// Write a restore's automations over the device's.  Events must not start steps
    /// they were not saved with, so a refused half leaves an automation with none.
    func restoreCsAutomations(macros: [CsMacro], triggers: [CsAutoTrigger],
                              over oldMacros: [CsMacro], _ oldTriggers: [CsAutoTrigger],
                              isCurrent: () -> Bool = { true },
                              check: (UInt8, String) -> Void, skip: (String) -> Void) {
        var refused: Set<Int> = []
        for (i, m) in macros.enumerated() where i >= oldMacros.count || oldMacros[i] != m {
            guard isCurrent() else { return }
            let status = setCsMacro(i, macro: m)
            check(status, "Automation \(i + 1)")
            if status != PIN_CONFIG_SUCCESS { refused.insert(i) }
        }
        for (i, t) in triggers.enumerated() {
            guard isCurrent() else { return }
            let name = "Triggers and conditions of automation \(i + 1)"
            if refused.contains(i) {
                if t.isConfigured { skip("\(name) (its actions were refused)") }
                setCsAutoTrigger(i, trigger: CsAutoTrigger())
            } else if i >= oldTriggers.count || oldTriggers[i] != t {
                let status = setCsAutoTrigger(i, trigger: t)
                check(status, name)
                if status != PIN_CONFIG_SUCCESS, isCurrent() { setCsAutoTrigger(i, trigger: CsAutoTrigger()) }
            }
        }
    }

    /// Set the arm switch with CS_AUTO_ARM_OFF or CS_AUTO_ARM_RESET.  Immediate.
    /// Blocks; call off-main.
    @discardableResult
    func setCsAutoArm(_ mode: UInt8) -> Bool {
        let ok = transport.setAndWait(VC.CS.AUTO_ARM, data: Data([mode])) == .ok
        fetchCsAutoStatus()
        fetchCsStatus()
        return ok
    }
}
