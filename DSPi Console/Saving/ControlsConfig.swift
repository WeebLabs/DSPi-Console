import Foundation

/// Everything the Controls pages edit, as one value: what Undo goes back to and
/// what a backup restore writes.
struct ControlsConfig: Equatable {
    var bindings: [CsBinding] = []
    var names: [String] = []
    var irCommands: [IrCommand] = []
    var macros: [CsMacro] = []
    /// One per macro, or empty when the firmware has no automations.
    var triggers: [CsAutoTrigger] = []
    /// Nil leaves the switch alone.
    var armed: Bool?
    var displayConfig: CsDisplayCfg?
    /// Nil leaves it alone: an older backup, or firmware without it.
    var displayPower: CsDisplayPower?
    var displayPages: [CsDisplayPage] = []
}

extension DSPViewModel {
    /// The pages the firmware fills in when a display is attached and none is active.
    private static let seededDisplayPages = 4

    /// The controls as the device holds them.  Main thread.
    var controlsConfig: ControlsConfig {
        ControlsConfig(bindings: csBindings, names: csNames, irCommands: csIrCommands,
                       macros: csMacros,
                       triggers: csAutomationsSupported ? csAutoTriggers : [],
                       armed: csAutomationsSupported ? csAutoStatus.isArmed : nil,
                       displayConfig: csDisplaySupported ? csDisplayCfg : nil,
                       displayPower: csDisplayPowerSupported ? csDisplayPower : nil,
                       displayPages: csDisplayPages)
    }

    /// Writes what differs from `live`.  Containers (IR receiver, display,
    /// auxiliary outputs) go first and automations next, since the other records
    /// refer to them.  Stops when `generation` is no longer the connected device:
    /// the next one would store the rest.  Blocks; call off the main thread.
    func writeControls(_ target: ControlsConfig, over live: ControlsConfig, on generation: UInt64,
                       check: (UInt8, String) -> Void, skip: (String) -> Void) {
        let isCurrent = { self.transport.generation == generation }
        func write(_ what: String, _ set: () -> UInt8) {
            guard isCurrent() else { return }
            check(set(), what)
        }
        guard isCurrent() else { return }
        // Nothing may start by itself while its steps and events are replaced.
        let pauses = live.armed == true && (target.macros != live.macros || target.triggers != live.triggers
                                            || target.bindings != live.bindings)
        if pauses { _ = setCsAutoArm(CS_AUTO_ARM_OFF) }

        var held = live.bindings
        // A slot gives up its pins before another one asks for them.  An edit
        // that keeps both keeps an auxiliary output's state, so it is not cleared.
        for (slot, old) in held.enumerated() where old.isConfigured && slot < target.bindings.count {
            let new = target.bindings[slot]
            guard !new.isConfigured || new.type != old.type || new.gpio0 != old.gpio0 || new.gpio1 != old.gpio1 else { continue }
            write("Clearing control surface slot \(slot + 1)") { setCsBinding(slot: slot, binding: CsBinding()) }
            held[slot] = CsBinding()
        }
        func differs<T: Equatable>(_ new: T, _ old: [T], _ i: Int) -> Bool { i >= old.count || old[i] != new }

        let containers: Set<Int> = [CS_TYPE_IR, CS_TYPE_DISPLAY, CS_TYPE_AUX_OUT, CS_TYPE_AUX_PWM]
        func writeBindings(containers wanted: Bool) {
            for (slot, b) in target.bindings.enumerated()
            where b.isConfigured && containers.contains(Int(b.type)) == wanted && differs(b, held, slot) {
                write("Control surface slot \(slot + 1)") { setCsBinding(slot: slot, binding: b) }
            }
        }
        // A display attached to a device without any pages gets the firmware's own
        // first pages and settings, which `live` does not show.
        let seeded = !live.displayPages.contains(where: \.isActive)
            && target.bindings.enumerated().contains { slot, b in Int(b.type) == CS_TYPE_DISPLAY && differs(b, held, slot) }
        writeBindings(containers: true)
        restoreCsAutomations(macros: target.macros, triggers: target.triggers,
                             over: live.macros, live.triggers, isCurrent: isCurrent, check: check, skip: skip)
        writeBindings(containers: false)
        for (slot, name) in target.names.enumerated() where differs(name, live.names, slot) {
            write("Name of control surface slot \(slot + 1)") { setCsName(slot: slot, name: name) }
        }
        for (sub, cmd) in target.irCommands.enumerated() where differs(cmd, live.irCommands, sub) {
            write("IR remote command \(sub + 1)") { setCsIrCommand(sub: sub, command: cmd) }
        }
        if let cfg = target.displayConfig, seeded || cfg != live.displayConfig {
            write("Display settings") { setCsDisplayCfg(cfg) }
        }
        if let power = target.displayPower, power != live.displayPower {
            write("Display dimming") { setCsDisplayPower(power) }
        }
        for (i, page) in target.displayPages.enumerated()
        where (seeded && i < Self.seededDisplayPages) || differs(page, live.displayPages, i) {
            write("Display page \(i + 1)") { setCsDisplayPage(i, page: page) }
        }
        guard isCurrent() else { return }
        let armedNow: Bool? = pauses ? false : live.armed
        if let armed = target.armed ?? live.armed, armed != armedNow,
           !setCsAutoArm(armed ? CS_AUTO_ARM_RESET : CS_AUTO_ARM_OFF) {
            skip("Automatic Runs was left \(armed ? "off" : "on") (the device refused the change)")
        }
    }
}
