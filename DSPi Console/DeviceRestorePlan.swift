import Foundation

// Pure planning for a backup restore: the order of the phases and the
// filtering of control-surface records against what the connected firmware
// reports.  No device access here, so both are unit-testable; the engine in
// DeviceBackupTransfer.swift runs what these decide.

// MARK: - Phase order

/// One phase of a restore, in the order the engine runs them.
enum DeviceRestoreStep: Equatable {
    /// Clear control-surface bindings, disable the UART / I2C control
    /// interfaces and the DAC mute, so the pin writes are not refused
    /// for a pin one of them still holds.  Each is re-applied later from the
    /// backup.
    case releasePinHolders
    /// Names, LG Sound Sync and when settings are saved.
    case deviceSettings
    /// The inputs before the presets, so a preset finds the one it plays from
    /// switched on.
    case wireless
    case wiring
    case masterVolume
    case preset(slot: Int)
    case startup
    case dacMute
    case controlSurfaces
    case controlInterfaces
    /// Last: options the device refuses while an output slot is PWM depend
    /// on the slot types.
    case outputLatency
}

enum DeviceRestorePlanner {

    static let presetSlotCount = 10

    /// The backed-up presets to restore, in order: valid slots only, the first
    /// entry for a repeated slot, ascending, and the originally active slot
    /// last so it is the one left loaded (a save makes its slot active).
    static func presetOrder(_ backup: DeviceBackup) -> [DeviceBackup.PresetEntry] {
        var seen = Set<Int>()
        let valid = backup.presets.filter { (0..<presetSlotCount).contains($0.slot) && seen.insert($0.slot).inserted }
        let active = backup.device.activeSlot
        return valid.sorted { a, b in
            if a.slot == active { return false }
            if b.slot == active { return true }
            return a.slot < b.slot
        }
    }

    /// Every phase the backup has something for.
    static func steps(for backup: DeviceBackup) -> [DeviceRestoreStep] {
        let d = backup.device
        var steps: [DeviceRestoreStep] = []
        if backup.controlSurfaces != nil || backup.controlInterfaces != nil || d.dacHwMute != nil {
            steps.append(.releasePinHolders)
        }
        steps.append(.deviceSettings)
        if let w = backup.wireless, !w.restoreSettings.isEmpty || w.vbanStreamName != nil { steps.append(.wireless) }
        if backup.wiring != nil { steps.append(.wiring) }
        if backup.masterVolumeDb != nil || backup.startupVolume != nil { steps.append(.masterVolume) }
        steps += presetOrder(backup).map { .preset(slot: $0.slot) }
        if d.startupMode != nil || d.defaultSlot != nil { steps.append(.startup) }
        if d.dacHwMute != nil { steps.append(.dacMute) }
        if backup.controlSurfaces != nil { steps.append(.controlSurfaces) }
        if backup.controlInterfaces != nil { steps.append(.controlInterfaces) }
        if d.outputLatencyId != nil { steps.append(.outputLatency) }
        return steps
    }
}

// MARK: - Control surfaces

/// What the connected firmware accepts, from CS.CAPS, the noun table and
/// CS.DISPLAY_CAPS.
struct CsRestoreCaps {
    var capsVersion: Int
    var maxBindings: Int
    var typeActions: [UInt16]
    var nouns: [CsNounDesc]
    var maxIrCommands: Int
    var maxMacros: Int
    var maxMacroSteps: Int
    var displayPages: Int
    var layout: CsChannelLayout

    var typeCount: Int { typeActions.count }
    var irSupported: Bool { maxIrCommands > 0 && typeCount > CS_TYPE_IR }
    var displaySupported: Bool { typeCount > CS_TYPE_DISPLAY }
    var auxSupported: Bool { typeCount > CS_TYPE_AUX_PWM }
    var automationsSupported: Bool { maxMacros > 0 && capsVersion >= Int(CS_AUTOMATION_CAPS) }
    var displayPowerSupported: Bool { displaySupported && capsVersion >= Int(CS_DISPLAY_POWER_CAPS) }

    init(caps: CsCapsHeader, nouns: [CsNounDesc], displayMaxPages: UInt8, inputCount: Int, outputCount: Int) {
        capsVersion = Int(caps.capsVersion)
        maxBindings = min(Int(caps.maxBindings), CS_MAX_BINDINGS)
        typeActions = caps.types.map(\.actions)
        self.nouns = nouns
        maxIrCommands = min(Int(caps.maxIrCommands), CS_MAX_IR_COMMANDS)
        maxMacros = min(Int(caps.maxMacros), CS_MAX_MACROS)
        maxMacroSteps = min(Int(caps.maxMacroSteps), CS_MAX_MACRO_STEPS)
        displayPages = caps.typeCount > UInt8(CS_TYPE_DISPLAY) ? min(Int(displayMaxPages), CS_MAX_DISPLAY_PAGES) : 0
        layout = CsChannelLayout(inputCount: inputCount, outputCount: outputCount)
    }
}

/// The control-surface records to write, already fitted to the device, and
/// what was left out on the way.
struct CsRestorePlan {
    /// One per device slot; a skipped binding is the cleared record.
    var bindings: [CsBinding] = []
    var names: [String] = []
    var irCommands: [IrCommand] = []
    var macros: [CsMacro] = []
    /// One per macro, or empty when the firmware has no automations.
    var triggers: [CsAutoTrigger] = []
    var displayConfig: CsDisplayCfg?
    var displayPower: CsDisplayPower?
    var displayPages: [CsDisplayPage] = []
    var skipped: [String] = []

    var configuredCount: Int {
        bindings.filter(\.isConfigured).count + irCommands.filter(\.isConfigured).count
            + macros.indices.filter { macros[$0].isConfigured || (triggers.indices.contains($0) && triggers[$0].isConfigured) }.count
            + displayPages.filter(\.isActive).count
    }

    private mutating func skip(_ reason: String) {
        if !skipped.contains(reason) { skipped.append(reason) }
    }

    /// `savedInputCount` is the input count of the device that made the backup,
    /// which its DSP channel numbers count from; nil means the same as this one.
    static func make(_ block: DeviceBackup.ControlSurfacesBlock, for caps: CsRestoreCaps,
                     savedInputCount: Int? = nil) -> CsRestorePlan {
        var plan = CsRestorePlan()
        guard block.isReadable, caps.capsVersion >= Int(CS_CHANNEL_MASK_CAPS) else {
            plan.skip("Control surfaces (not supported by this firmware)")
            return plan
        }
        let saved = block.records(nouns: caps.nouns)
        let savedInputs = savedInputCount ?? caps.layout.inputCount
        let names = block.names

        func label(_ slot: Int) -> String {
            let name = slot < names.count ? names[slot] : ""
            return name.isEmpty ? "Control surface slot \(slot + 1)" : "Control surface slot \(slot + 1) \"\(name)\""
        }

        // Why a noun + action pair cannot be written here, or nil.
        func nounProblem(_ noun: UInt8, _ action: UInt8) -> String? {
            guard Int(noun) < caps.nouns.count else { return "its function is not supported by this firmware" }
            let nd = caps.nouns[Int(noun)]
            guard nd.isBindable else { return "its function is not available on this device" }
            guard nd.actions & CS_ACT_BIT(Int(action)) != 0 else { return "its action is not supported for that function" }
            return nil
        }

        // A saved record's channels in this device's numbering, or why none fit.
        // Channels the device lacks, or that its band does not, are dropped and reported.
        func fit<R>(_ s: CsSavedRecord<R>, noun: UInt8, band: UInt8, name: String) -> (targets: UInt16, problem: String?) {
            let nd = caps.nouns[Int(noun)]
            guard nd.isTargeted else { return (0, nil) }
            guard !s.lostGroup else { return (0, "its channel group was empty or did not suit the function") }
            guard s.targets != 0 else { return (0, "it has no channels selected") }
            let allowed = caps.layout.choices(nd, noun: Int(noun), band: Int(band))
            var kept: [Int] = []
            var dropped: [String] = []
            for t in 0..<32 where s.targets & (UInt32(1) << UInt32(t)) != 0 {
                var here: Int? = t
                var text = "Aux \(t + 1)"
                switch nd.targetKind {
                case CS_TARGET_AUX: break
                case CS_TARGET_INPUT_CH:  text = "In \(t + 1)"
                case CS_TARGET_OUTPUT_CH: text = "Out \(t + 1)"
                default:
                    let isInput = t < savedInputs
                    text = isInput ? "In \(t + 1)" : "Out \(t - savedInputs + 1)"
                    here = isInput ? (t < caps.layout.inputCount ? t : nil) : t - savedInputs + caps.layout.inputCount
                }
                if let here, allowed.contains(here) { kept.append(here) } else { dropped.append(text) }
            }
            guard !kept.isEmpty else { return (0, "\(dropped.joined(separator: ", ")) not available on this device") }
            if !dropped.isEmpty { plan.skip("\(name): \(dropped.joined(separator: ", ")) (not available on this device)") }
            return (csTargetMask(kept), nil)
        }
        func fitFlags(_ flags: UInt8, _ targets: UInt16) -> UInt8 {
            targets.nonzeroBitCount > 1 ? flags : flags & ~(CS_FLAG_MATCH_ABS | CS_FLAG_REQUIRE_ALL)
        }

        // Bindings
        plan.bindings = Array(repeating: CsBinding(), count: caps.maxBindings)
        for (slot, raw) in saved.bindings.enumerated() where raw.record.isConfigured {
            guard slot < caps.maxBindings else {
                plan.skip("\(label(slot)) (this device has \(caps.maxBindings) slots)")
                continue
            }
            var b = raw.record
            if let problem = bindingProblem(b, caps: caps, nounProblem: nounProblem) {
                plan.skip("\(label(slot)) (\(problem))")
                continue
            }
            let isAux = b.type == UInt8(CS_TYPE_AUX_OUT) || b.type == UInt8(CS_TYPE_AUX_PWM)
            if !isAux { b.extras = 0 }
            if isAux || b.type == UInt8(CS_TYPE_IR) || b.type == UInt8(CS_TYPE_DISPLAY) {
                b.targets = 0
            } else {
                let fitted = fit(raw, noun: b.noun, band: b.index, name: label(slot))
                if let problem = fitted.problem { plan.skip("\(label(slot)) (\(problem))"); continue }
                b.targets = fitted.targets
                b.flags = fitFlags(b.flags, b.targets)
            }
            plan.bindings[slot] = b
        }
        plan.names = (0..<caps.maxBindings).map { $0 < names.count ? names[$0] : "" }

        // IR commands
        let irCount = caps.irSupported ? caps.maxIrCommands : 0
        plan.irCommands = Array(repeating: IrCommand(), count: irCount)
        for (sub, raw) in saved.irCommands.enumerated() where raw.record.isConfigured {
            var cmd = raw.record
            let name = "IR remote command \(sub + 1)"
            guard caps.irSupported else { plan.skip("IR remote commands (this firmware has no IR receiver support)"); break }
            guard sub < irCount else { plan.skip("\(name) (this device has \(irCount) IR commands)"); continue }
            if let p = nounProblem(cmd.noun, cmd.action) { plan.skip("\(name) (\(p))"); continue }
            let fitted = fit(raw, noun: cmd.noun, band: cmd.index, name: name)
            if let p = fitted.problem { plan.skip("\(name) (\(p))"); continue }
            cmd.targets = fitted.targets
            plan.irCommands[sub] = cmd
        }

        // Macros
        plan.macros = Array(repeating: CsMacro(), count: caps.maxMacros)
        for (i, m) in saved.macros.enumerated() where m.isConfigured {
            let name = m.name.isEmpty ? "Automation \(i + 1)" : "Automation \(i + 1) \"\(m.name)\""
            guard i < caps.maxMacros, caps.maxMacroSteps > 0 else {
                plan.skip(caps.maxMacros == 0 ? "Automations (not supported by this firmware)"
                                               : "\(name) (this device has \(caps.maxMacros) automations)")
                continue
            }
            var macro = CsMacro(name: m.name, stepCount: UInt8(min(m.stepCount, caps.maxMacroSteps)))
            if m.stepCount > caps.maxMacroSteps {
                plan.skip("\(name): actions after \(caps.maxMacroSteps) (this device allows \(caps.maxMacroSteps))")
            }
            for s in 0..<min(Int(macro.stepCount), m.steps.count) where m.steps[s].record.isConfigured {
                var step = m.steps[s].record
                var problem = Int(step.noun) == CS_NOUN_MACRO ? "an automation cannot run another automation"
                    : nounProblem(step.noun, step.action)
                if problem == nil {
                    let fitted = fit(m.steps[s], noun: step.noun, band: step.index, name: "\(name) action \(s + 1)")
                    problem = fitted.problem
                    step.targets = fitted.targets
                }
                if let problem {
                    plan.skip("\(name): action \(s + 1) was left empty (\(problem))")
                } else {
                    macro.steps[s] = step
                }
            }
            plan.macros[i] = macro
        }

        // Triggers.  One with a term that does not fit is left out whole, since the
        // rest would start at other times.  A term may lose channels; that is reported.
        if caps.automationsSupported {
            plan.triggers = Array(repeating: CsAutoTrigger(), count: caps.maxMacros)
            for (i, t) in saved.triggers.enumerated() where t.trigger.isConfigured {
                let name = "Triggers and conditions of automation \(i + 1)"
                guard i < caps.maxMacros else {
                    plan.skip("\(name) (this device has \(caps.maxMacros) automations)")
                    continue
                }
                var trigger = t.trigger
                var problem: String?
                func place(_ part: CsAutoTrigger.Part, _ terms: [CsSavedRecord<CsAutoTerm>], _ what: String) {
                    for (n, raw) in terms.enumerated() where problem == nil && raw.record.isConfigured {
                        var term = raw.record
                        problem = termProblem(term, caps: caps)
                        if problem == nil {
                            let fitted = fit(raw, noun: term.noun, band: term.index, name: "\(name), \(what) \(n + 1)")
                            problem = fitted.problem
                            term.targets = fitted.targets
                        }
                        trigger.setTerm(part, n, term)
                    }
                }
                place(.events, t.events, "trigger")
                place(.conditions, t.conditions, "condition")
                if let problem { plan.skip("\(name) (\(problem))") } else { plan.triggers[i] = trigger }
            }
        } else if saved.triggers.contains(where: \.trigger.isConfigured) {
            plan.skip("Triggers and conditions of automations (not supported by this firmware)")
        }

        // Display
        let hasDisplayContent = saved.displayPages.contains(where: \.record.isActive)
            || saved.bindings.contains { Int($0.record.type) == CS_TYPE_DISPLAY }
        if caps.displaySupported {
            plan.displayConfig = block.decodedDisplayConfig
            if caps.displayPowerSupported {
                plan.displayPower = block.decodedDisplayPower
            } else if let power = block.decodedDisplayPower, power != CsDisplayPower() {
                plan.skip("Display dimming (not supported by this firmware)")
            }
            plan.displayPages = Array(repeating: CsDisplayPage(), count: caps.displayPages)
            for (i, raw) in saved.displayPages.enumerated() where raw.record.isActive {
                guard i < caps.displayPages else {
                    plan.skip("Display page \(i + 1) (this device has \(caps.displayPages) pages)")
                    continue
                }
                var page = raw.record
                guard Int(page.noun) < caps.nouns.count, caps.nouns[Int(page.noun)].isDisplayable else {
                    plan.skip("Display page \(i + 1) (its value is not available on this device)")
                    continue
                }
                let fitted = fit(raw, noun: page.noun, band: page.index, name: "Display page \(i + 1)")
                if let p = fitted.problem { plan.skip("Display page \(i + 1) (\(p))"); continue }
                page.targets = fitted.targets
                plan.displayPages[i] = page
            }
        } else if hasDisplayContent {
            plan.skip("I2C display and its pages (not supported by this firmware)")
        }
        return plan
    }

    /// Why an event or condition cannot be written here, or nil.  Its channels are checked by `fit`.
    private static func termProblem(_ t: CsAutoTerm, caps: CsRestoreCaps) -> String? {
        guard CsCatalog.automationNouns(caps.nouns).contains(Int(t.noun)) else {
            return "a function it reads is not available on this device"
        }
        let nd = caps.nouns[Int(t.noun)]
        let value = Int(t.value)
        let fits: Bool
        switch nd.kind {
        case CS_KIND_CONTINUOUS: fits = value >= Int(nd.minQ8) && value <= Int(nd.maxQ8)
        case CS_KIND_ENUM:       fits = value >= 0 && value < Int(nd.enumCount)
        default:                 fits = value == 0 || value == 1
        }
        return fits ? nil : "a value it compares with is not available on this device"
    }

    /// Why a whole binding cannot be written here, or nil.
    private static func bindingProblem(_ b: CsBinding, caps: CsRestoreCaps,
                                       nounProblem: (UInt8, UInt8) -> String?) -> String? {
        let type = Int(b.type)
        guard type < caps.typeCount else { return "its component type is not supported by this firmware" }
        switch type {
        case CS_TYPE_IR:
            return caps.irSupported ? nil : "this firmware has no IR receiver support"
        case CS_TYPE_DISPLAY:
            return nil
        case CS_TYPE_AUX_OUT, CS_TYPE_AUX_PWM:
            return caps.auxSupported ? nil : "auxiliary outputs are not supported by this firmware"
        default:
            if caps.typeActions[type] & CS_ACT_BIT(Int(b.action)) == 0 {
                return "its action is not supported for that component"
            }
            if let p = nounProblem(b.noun, b.action) { return p }
            if Int(b.noun) == CS_NOUN_MACRO, Int(b.value) >= caps.maxMacros {
                return "the automation it runs is not available on this device"
            }
            return nil
        }
    }
}
