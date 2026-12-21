import Foundation

// Pure planning for a backup restore: the order of the phases and the
// filtering of control-surface records against what the connected firmware
// reports.  No device access here, so both are unit-testable; the engine in
// DeviceBackupTransfer.swift runs what these decide.

// MARK: - Phase order

/// One phase of a restore, in the order the engine runs them.
enum DeviceRestoreStep: Equatable {
    /// Clear control-surface bindings, disable the UART / I2C control
    /// interfaces and the DAC mute, so a preset's pin writes are not refused
    /// for a pin one of them still holds.  Each is re-applied later from the
    /// backup.
    case releasePinHolders
    /// Board name, source names, output-config and master-volume modes.
    case deviceSettings
    /// Bluetooth before the presets, so a preset whose source is Bluetooth
    /// finds the input switched on.
    case wireless
    case independentOutputConfig
    case independentMasterVolume
    case preset(slot: Int)
    case startup
    case dacMute
    case controlSurfaces
    case controlInterfaces
    /// Last: options the device refuses while an output slot is PWM depend
    /// on the slot types the final preset left behind.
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
        if d.outputConfigMode == OUTPUT_CONFIG_MODE_INDEPENDENT, d.outputConfig != nil {
            steps.append(.independentOutputConfig)
        }
        if d.masterVolumeMode == MASTER_VOLUME_MODE_INDEPENDENT, d.savedMasterVolumeDb != nil {
            steps.append(.independentMasterVolume)
        }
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
    var maxGroups: Int
    var maxMacros: Int
    var maxMacroSteps: Int
    var displayPages: Int
    /// The device's channel layout, which group masks are numbered in.
    var inputCount: Int
    var outputCount: Int

    var typeCount: Int { typeActions.count }
    var irSupported: Bool { maxIrCommands > 0 && typeCount > CS_TYPE_IR }
    var displaySupported: Bool { typeCount > CS_TYPE_DISPLAY }
    var auxSupported: Bool { capsVersion >= 18 && typeCount > CS_TYPE_AUX_PWM }
    var irGroupsSupported: Bool { displaySupported && maxGroups > 0 }

    init(caps: CsCapsHeader, nouns: [CsNounDesc], displayMaxPages: UInt8, inputCount: Int, outputCount: Int) {
        capsVersion = Int(caps.capsVersion)
        maxBindings = min(Int(caps.maxBindings), CS_MAX_BINDINGS)
        typeActions = caps.types.map(\.actions)
        self.nouns = nouns
        maxIrCommands = min(Int(caps.maxIrCommands), CS_MAX_IR_COMMANDS)
        // Groups before caps v27 use the typed record this build does not write.
        maxGroups = caps.capsVersion >= CS_GROUP_UNTYPED_CAPS ? min(Int(caps.maxGroups), CS_MAX_GROUPS) : 0
        maxMacros = min(Int(caps.maxMacros), CS_MAX_MACROS)
        maxMacroSteps = min(Int(caps.maxMacroSteps), CS_MAX_MACRO_STEPS)
        displayPages = caps.typeCount > UInt8(CS_TYPE_DISPLAY) ? min(Int(displayMaxPages), CS_MAX_DISPLAY_PAGES) : 0
        self.inputCount = inputCount
        self.outputCount = outputCount
    }
}

/// The control-surface records to write, already fitted to the device, and
/// what was left out on the way.
struct CsRestorePlan {
    /// One per device slot; a skipped binding is the cleared record.
    var bindings: [CsBinding] = []
    var names: [String] = []
    var irCommands: [IrCommand] = []
    var groups: [CsGroup] = []
    var macros: [CsMacro] = []
    var displayConfig: CsDisplayCfg?
    var displayPages: [CsDisplayPage] = []
    var skipped: [String] = []

    var configuredCount: Int {
        bindings.filter(\.isConfigured).count + irCommands.filter(\.isConfigured).count
            + groups.filter(\.isConfigured).count + macros.filter(\.isConfigured).count
            + displayPages.filter(\.isActive).count
    }

    private mutating func skip(_ reason: String) {
        if !skipped.contains(reason) { skipped.append(reason) }
    }

    static func make(_ block: DeviceBackup.ControlSurfacesBlock, for caps: CsRestoreCaps) -> CsRestorePlan {
        var plan = CsRestorePlan()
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

        func groupProblem(flags: UInt8, target: UInt8, allowed: Bool) -> String? {
            guard flags & CS_FLAG_GROUP != 0 else { return nil }
            guard allowed, caps.maxGroups > 0 else { return "it addresses a target group, which this firmware does not support" }
            return Int(target) < caps.maxGroups ? nil : "its target group is not available on this device"
        }

        // Bindings
        plan.bindings = Array(repeating: CsBinding(), count: caps.maxBindings)
        for (slot, raw) in block.decodedBindings.enumerated() where raw.isConfigured {
            guard slot < caps.maxBindings else {
                plan.skip("\(label(slot)) (this device has \(caps.maxBindings) slots)")
                continue
            }
            if let problem = bindingProblem(raw, caps: caps, nounProblem: nounProblem, groupProblem: groupProblem) {
                plan.skip("\(label(slot)) (\(problem))")
                continue
            }
            var b = raw
            let isAux = b.type == UInt8(CS_TYPE_AUX_OUT) || b.type == UInt8(CS_TYPE_AUX_PWM)
            // Fields carved from reserved bytes after a given caps version: an
            // older device rejects the whole binding unless they are zero.
            if caps.capsVersion < 8, !isAux, b.onDelay != 0 || b.offDelay != 0 {
                b.onDelay = 0; b.offDelay = 0
                plan.skip("\(label(slot)): indicator delays (not supported by this firmware) were cleared")
            }
            if caps.capsVersion < 12, b.baseBright != 0 {
                b.baseBright = 0
                plan.skip("\(label(slot)): LED brightness limit (not supported by this firmware) was cleared")
            }
            if !isAux { b.extras = 0 }
            plan.bindings[slot] = b
        }
        plan.names = (0..<caps.maxBindings).map { $0 < names.count ? names[$0] : "" }

        // IR commands
        let ir = block.decodedIrCommands
        let irCount = caps.irSupported ? caps.maxIrCommands : 0
        plan.irCommands = Array(repeating: IrCommand(), count: irCount)
        for (sub, cmd) in ir.enumerated() where cmd.isConfigured {
            let name = "IR remote command \(sub + 1)"
            guard caps.irSupported else { plan.skip("IR remote commands (this firmware has no IR receiver support)"); break }
            guard sub < irCount else { plan.skip("\(name) (this device has \(irCount) IR commands)"); continue }
            if let p = nounProblem(cmd.noun, cmd.action) ?? groupProblem(flags: cmd.flags, target: cmd.target,
                                                                         allowed: caps.irGroupsSupported) {
                plan.skip("\(name) (\(p))")
                continue
            }
            plan.irCommands[sub] = cmd
        }

        // Groups
        plan.groups = Array(repeating: CsGroup(), count: caps.maxGroups)
        let channels = caps.inputCount + caps.outputCount
        let layoutMask: UInt32 = channels >= 32 ? .max : (UInt32(1) << UInt32(channels)) - 1
        for (i, raw) in block.decodedGroups(inputCount: caps.inputCount).enumerated() where raw.isConfigured {
            guard i < caps.maxGroups else {
                plan.skip(caps.maxGroups == 0 ? "Control surface target groups (not supported by this firmware)"
                                               : "Target group \(i + 1) (this device has \(caps.maxGroups))")
                continue
            }
            // The device refuses members past its own channels.
            var g = raw
            g.memberMask &= layoutMask
            if g.memberMask != raw.memberMask {
                plan.skip(g.isConfigured ? "Target group \(i + 1): channels this device does not have were dropped"
                                         : "Target group \(i + 1) (none of its channels exist on this device)")
            }
            if g.isConfigured { plan.groups[i] = g }
        }

        // Macros
        plan.macros = Array(repeating: CsMacro(), count: caps.maxMacros)
        for (i, m) in block.decodedMacros.enumerated() where m.isConfigured {
            let name = m.name.isEmpty ? "Macro \(i + 1)" : "Macro \(i + 1) \"\(m.name)\""
            guard i < caps.maxMacros, caps.maxMacroSteps > 0 else {
                plan.skip(caps.maxMacros == 0 ? "Control surface macros (not supported by this firmware)"
                                               : "\(name) (this device has \(caps.maxMacros) macros)")
                continue
            }
            var macro = m
            if Int(macro.stepCount) > caps.maxMacroSteps {
                macro.stepCount = UInt8(caps.maxMacroSteps)
                plan.skip("\(name): steps after \(caps.maxMacroSteps) (this device allows \(caps.maxMacroSteps))")
            }
            for s in 0..<macro.steps.count {
                guard s < Int(macro.stepCount) else { macro.steps[s] = CsMacroStep(); continue }
                let step = macro.steps[s]
                guard step.isConfigured else { continue }
                let problem = Int(step.noun) == CS_NOUN_MACRO ? "a macro cannot run another macro"
                    : nounProblem(step.noun, step.action)
                        ?? groupProblem(flags: step.flags, target: step.target, allowed: true)
                if let problem {
                    macro.steps[s] = CsMacroStep()
                    plan.skip("\(name): step \(s + 1) was left empty (\(problem))")
                }
            }
            plan.macros[i] = macro
        }

        // Display
        let pages = block.decodedDisplayPages
        let hasDisplayContent = pages.contains(where: \.isActive)
            || block.decodedBindings.contains { Int($0.type) == CS_TYPE_DISPLAY }
        if caps.displaySupported {
            if var cfg = block.decodedDisplayConfig {
                if caps.capsVersion < 11, cfg.flags & (CS_DCFG_LABEL_ALIGN | CS_DCFG_VALUE_ALIGN) != 0 {
                    cfg.flags &= ~(CS_DCFG_LABEL_ALIGN | CS_DCFG_VALUE_ALIGN)
                    plan.skip("Display line alignment (not supported by this firmware) was reset")
                }
                if caps.capsVersion < 24 { cfg.scrollStep = 0 }
                plan.displayConfig = cfg
            }
            plan.displayPages = Array(repeating: CsDisplayPage(), count: caps.displayPages)
            for (i, raw) in pages.enumerated() where raw.isActive {
                guard i < caps.displayPages else {
                    plan.skip("Display page \(i + 1) (this device has \(caps.displayPages) pages)")
                    continue
                }
                guard Int(raw.noun) < caps.nouns.count, caps.nouns[Int(raw.noun)].isDisplayable else {
                    plan.skip("Display page \(i + 1) (its value is not available on this device)")
                    continue
                }
                if raw.isGrouped, Int(raw.target) >= caps.maxGroups {
                    plan.skip("Display page \(i + 1) (its target group is not available on this device)")
                    continue
                }
                var page = raw
                if caps.capsVersion < 13, page.hasBar {
                    page.flags &= ~CS_DPAGE_BAR
                    plan.skip("Display level bars (not supported by this firmware) were removed")
                }
                plan.displayPages[i] = page
            }
        } else if hasDisplayContent {
            plan.skip("I2C display and its pages (not supported by this firmware)")
        }
        return plan
    }

    /// Why a whole binding cannot be written here, or nil.
    private static func bindingProblem(_ b: CsBinding, caps: CsRestoreCaps,
                                       nounProblem: (UInt8, UInt8) -> String?,
                                       groupProblem: (UInt8, UInt8, Bool) -> String?) -> String? {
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
            if let p = groupProblem(b.flags, b.target, true) { return p }
            if Int(b.noun) == CS_NOUN_MACRO, b.flags & CS_FLAG_GROUP == 0, Int(b.target) >= caps.maxMacros {
                return "the macro it runs is not available on this device"
            }
            return nil
        }
    }
}
