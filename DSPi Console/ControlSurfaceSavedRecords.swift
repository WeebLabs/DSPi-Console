import Foundation

// Control surface records as a backup file holds them.  Records before
// CS_CHANNEL_MASK_CAPS have the same lengths as today's but another layout and
// name one channel or a target group, so the file's capsVersion alone decides
// how they are read.

/// One decoded record with its channels in the saving device's numbering.
/// The mask is wider than the wire's: an old record can name channel 17.
struct CsSavedRecord<Record> {
    var record: Record
    var targets: UInt32
    /// An old record whose group was empty or did not suit its function.
    var lostGroup = false
}

struct CsSavedMacro {
    var name: String
    var stepCount: Int
    var steps: [CsSavedRecord<CsMacroStep>]
    var isConfigured: Bool { stepCount > 0 || !name.isEmpty }
}

struct CsSavedTrigger {
    var trigger: CsAutoTrigger      // terms as saved; the lists below carry their channels
    var events: [CsSavedRecord<CsAutoTerm>]
    var conditions: [CsSavedRecord<CsAutoTerm>]
}

struct CsSavedRecords {
    var bindings: [CsSavedRecord<CsBinding>] = []
    var irCommands: [CsSavedRecord<IrCommand>] = []
    var macros: [CsSavedMacro] = []
    var triggers: [CsSavedTrigger] = []
    var displayPages: [CsSavedRecord<CsDisplayPage>] = []
}

extension DeviceBackup.ControlSurfacesBlock {
    /// False for a file from an unreleased build that wrote caps 27 with the
    /// old layouts.  Its group list gives it away; reading on would misread it.
    var isReadable: Bool {
        capsVersion < Int(CS_CHANNEL_MASK_CAPS) || (groups ?? []).isEmpty
    }

    /// Every record, whichever layout the file has.  `nouns` says what space an
    /// old target is in.  A record that does not parse reads as empty.
    func records(nouns: [CsNounDesc]) -> CsSavedRecords {
        guard isReadable else { return CsSavedRecords() }
        guard capsVersion >= Int(CS_CHANNEL_MASK_CAPS) else {
            return CsLegacyDecoder(groups: groups ?? [], nouns: nouns).records(self)
        }
        func each<R>(_ hex: [String], _ parse: (Data) -> R?, empty: R, _ targets: (R) -> UInt16) -> [CsSavedRecord<R>] {
            hex.map {
                let r = Data(hex: $0).flatMap(parse) ?? empty
                return CsSavedRecord(record: r, targets: UInt32(targets(r)))
            }
        }
        var out = CsSavedRecords()
        out.bindings = each(bindings, CsBinding.fromData, empty: CsBinding(), \.targets)
        out.irCommands = each(irCommands, IrCommand.fromData, empty: IrCommand(), \.targets)
        out.displayPages = each(displayPages, CsDisplayPage.fromData, empty: CsDisplayPage(), \.targets)
        out.macros = macros.map {
            let m = Data(hex: $0).flatMap(CsMacro.fromData) ?? CsMacro()
            return CsSavedMacro(name: m.name, stepCount: Int(m.stepCount),
                                steps: m.steps.map { CsSavedRecord(record: $0, targets: UInt32($0.targets)) })
        }
        out.triggers = automations.map {
            let t = Data(hex: $0).flatMap(CsAutoTrigger.fromData) ?? CsAutoTrigger()
            func terms(_ list: [CsAutoTerm]) -> [CsSavedRecord<CsAutoTerm>] {
                list.map { CsSavedRecord(record: $0, targets: UInt32($0.targets)) }
            }
            return CsSavedTrigger(trigger: t, events: terms(t.events), conditions: terms(t.conditions))
        }
        return out
    }
}

/// Reads the record layouts used before CS_CHANNEL_MASK_CAPS.  Only old backups
/// hold them, and the conversion matches the firmware's own flash migration.
private struct CsLegacyDecoder {
    /// Old binding, IR command and macro step flag: `target` is a group index.
    static let groupFlag: UInt8 = 0x20
    /// The same meaning in an old display page's flags.
    static let pageGroupFlag: UInt8 = 0x02

    /// A 40-byte typed group, its mask in the target space of `kind`.
    struct Group {
        var kind: UInt8
        var mask: UInt32
        var name: String

        init?(_ d: Data) {
            guard d.count >= 40, d[1] == 0, d[2] == 0, d[3] == 0 else { return nil }
            kind = d[0]
            mask = (0..<4).reduce(UInt32(0)) { $0 | (UInt32(d[4 + $1]) << (8 * UInt32($1))) }
            name = csReadName(d, at: 8)
        }

        func suits(_ nd: CsNounDesc) -> Bool {
            mask != 0 && (kind == nd.targetKind || (kind == CS_TARGET_DSP_CH && nd.hasBand))
        }
    }

    let groups: [Group?]
    let nouns: [CsNounDesc]

    init(groups: [String], nouns: [CsNounDesc]) {
        self.groups = groups.map { Data(hex: $0).flatMap(Group.init) }
        self.nouns = nouns
    }

    func records(_ block: DeviceBackup.ControlSurfacesBlock) -> CsSavedRecords {
        var out = CsSavedRecords()
        out.bindings = block.bindings.map { binding(Data(hex: $0)) }
        out.irCommands = block.irCommands.map { irCommand(Data(hex: $0)) }
        out.macros = block.macros.map { macro(Data(hex: $0)) }
        out.displayPages = block.displayPages.map { page(Data(hex: $0)) }
        return out
    }

    private func targets(noun: UInt8, target: UInt8, grouped: Bool) -> (mask: UInt32, lostGroup: Bool) {
        guard nouns.indices.contains(Int(noun)), nouns[Int(noun)].isTargeted else { return (0, false) }
        guard grouped else { return (target < 32 ? UInt32(1) << UInt32(target) : 0, false) }
        guard groups.indices.contains(Int(target)), let g = groups[Int(target)], g.suits(nouns[Int(noun)]) else {
            return (0, true)
        }
        return (g.mask, false)
    }

    private func wrap<R>(_ record: R, noun: UInt8, target: UInt8, grouped: Bool) -> CsSavedRecord<R> {
        let t = targets(noun: noun, target: target, grouped: grouped)
        return CsSavedRecord(record: record, targets: t.mask, lostGroup: t.lostGroup)
    }

    private func i16(_ d: Data, _ o: Int) -> Int16 { Int16(bitPattern: u16(d, o)) }
    private func u16(_ d: Data, _ o: Int) -> UInt16 { UInt16(d[o]) | (UInt16(d[o + 1]) << 8) }

    /// 24 bytes: event 6, target 7, index 8, base_bright 9, values 10-17, delays 18-21, extras 22.
    private func binding(_ data: Data?) -> CsSavedRecord<CsBinding> {
        guard let d = data, d.count >= 24 else { return CsSavedRecord(record: CsBinding(), targets: 0) }
        let b = CsBinding(type: d[0], noun: d[1], action: d[2], flags: d[3] & ~Self.groupFlag,
                          gpio0: d[4], gpio1: d[5], event: d[6], index: d[8], baseBright: d[9], extras: d[22],
                          value: i16(d, 10), step: i16(d, 12), rangeMin: i16(d, 14), rangeMax: i16(d, 16),
                          onDelay: u16(d, 18), offDelay: u16(d, 20))
        // A container leaves noun and target zero, which would otherwise read as channel 1.
        let containers = [CS_TYPE_IR, CS_TYPE_DISPLAY, CS_TYPE_AUX_OUT, CS_TYPE_AUX_PWM]
        guard !containers.contains(Int(d[0])) else { return CsSavedRecord(record: b, targets: 0) }
        return wrap(b, noun: d[1], target: d[7], grouped: d[3] & Self.groupFlag != 0)
    }

    /// 16 bytes: target 3, index 4, protocol 5, value 6, step 8, code 12.
    private func irCommand(_ data: Data?) -> CsSavedRecord<IrCommand> {
        guard let d = data, d.count >= 16 else { return CsSavedRecord(record: IrCommand(), targets: 0) }
        let code = (0..<4).reduce(UInt32(0)) { $0 | (UInt32(d[12 + $1]) << (8 * UInt32($1))) }
        let c = IrCommand(noun: d[0], action: d[1], flags: d[2] & ~Self.groupFlag, index: d[4],
                          value: i16(d, 6), step: i16(d, 8), proto: d[5], code: code)
        return wrap(c, noun: d[0], target: d[3], grouped: d[2] & Self.groupFlag != 0)
    }

    /// 132 bytes, framed as today; each 12-byte step: target 3, index 4, value 6, step 8, delay 10.
    private func macro(_ data: Data?) -> CsSavedMacro {
        guard let d = data, d.count >= 132 else { return CsSavedMacro(name: "", stepCount: 0, steps: []) }
        let steps = (0..<CS_MAX_MACRO_STEPS).map { i -> CsSavedRecord<CsMacroStep> in
            let s = Data(d[(36 + i * 12)..<(48 + i * 12)])
            guard s.contains(where: { $0 != 0 }) else { return CsSavedRecord(record: CsMacroStep(), targets: 0) }
            let step = CsMacroStep(noun: s[0], action: s[1], flags: s[2] & ~Self.groupFlag, index: s[4],
                                   value: i16(s, 6), step: i16(s, 8), preDelay: u16(s, 10))
            return wrap(step, noun: s[0], target: s[3], grouped: s[2] & Self.groupFlag != 0)
        }
        return CsSavedMacro(name: csReadName(d, at: 0), stepCount: min(Int(d[32]), CS_MAX_MACRO_STEPS), steps: steps)
    }

    /// 4 bytes: noun, target, index, flags.  A page that showed a named group
    /// keeps the title the panel drew for it.
    private func page(_ data: Data?) -> CsSavedRecord<CsDisplayPage> {
        guard let d = data, d.count >= 4 else { return CsSavedRecord(record: CsDisplayPage(), targets: 0) }
        let grouped = d[3] & Self.pageGroupFlag != 0
        var p = CsDisplayPage(noun: d[0], index: d[2], flags: d[3] & ~Self.pageGroupFlag)
        if grouped, groups.indices.contains(Int(d[1])), let g = groups[Int(d[1])], !g.name.isEmpty {
            p.label = csTruncated("\(g.name) \(CsPageLabel.nounLabel(Int(d[0])))", bytes: CS_PAGE_LABEL_MAX)
        }
        return wrap(p, noun: d[0], target: d[1], grouped: grouped)
    }
}
