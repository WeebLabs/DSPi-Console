import Foundation

// MARK: - Main output switch and count
//
// Slots 0..<count run while the switch is on (firmware output_count_spec.md).
// RP2040 has the count only.  The device accepts a change at once and makes it
// a little later, under a fade: a slot's pins are free only once it has stopped.

/// The wiring record's output block byte.
struct OutputBlock: Equatable {
    static let offBit: UInt8 = 0x80

    var on: Bool
    var count: Int

    init(on: Bool, count: Int) {
        self.on = on
        self.count = count
    }

    /// Read as the device does: a count of 0 or past `slots` means every slot,
    /// and the switch bit means nothing on a board without a switch.
    init(raw: UInt8, slots: Int, hasSwitch: Bool) {
        let n = Int(raw & 0x07)
        count = (1...slots).contains(n) ? n : slots
        on = !hasSwitch || raw & Self.offBit == 0
    }

    var raw: UInt8 { UInt8(count & 0x07) | (on ? 0 : Self.offBit) }

    /// Whether `slot` (from 0) runs and holds its pins.
    func uses(_ slot: Int) -> Bool { on && slot < count }
}

/// One reason the device would refuse to start output slots.
struct OutputStartProblem: Equatable {
    /// From 0; nil for something all the starting slots share.
    let slot: Int?
    let text: String

    /// With the output named, for a message that covers several of them.
    var named: String { slot.map { "Output \($0 + 1): \(text)" } ?? text }
}

extension DSPViewModel {

    // MARK: State

    /// OUTPUT.ENABLE exists in RP2350 builds only.
    var hasOutputSwitch: Bool {
        transport.implements(VC.OUTPUT.ENABLE, set: true) ?? (platformName == "RP2350")
    }

    /// The switch and count once an accepted change has been made.  The device
    /// judges further changes against this, not against what runs now.
    var eventualOutputBlock: OutputBlock { pendingOutputBlock ?? outputBlock }

    /// The slot runs now, or will once an accepted change has been made.  Any
    /// other slot only stores its type, pins and PWM level.
    func outputSlotInUse(_ slot: Int) -> Bool { outputBlock.uses(slot) || eventualOutputBlock.uses(slot) }

    /// The slot is set up for nothing now.  The first slot never stops: it is the
    /// device's timing reference and runs with no pin while the switch is off.
    func outputSlotStopped(_ slot: Int) -> Bool { slot > 0 && !outputBlock.uses(slot) }

    // MARK: Commands

    /// The switch and count that are live on the device.  Blocking.
    private func readOutputBlock() -> OutputBlock? {
        guard let count = transport.getData(VC.OUTPUT.SLOT_COUNT, length: 1)?.first else { return nil }
        var on = true
        if hasOutputSwitch {
            guard let v = transport.getData(VC.OUTPUT.ENABLE, length: 1)?.first else { return nil }
            on = v != 0
        }
        return OutputBlock(on: on, count: Int(count))
    }

    func fetchOutputBlock() {
        guard let live = readOutputBlock() else { return }
        DispatchQueue.main.async { if self.outputBlock != live { self.outputBlock = live } }
    }

    /// Switch the main outputs on or off.  Returns a `PIN_CONFIG_*` status; an
    /// accepted change is live only after `awaitOutputBlock`.
    @discardableResult
    func setOutputsEnabled(_ on: Bool) -> UInt8 {
        setOutputBlock(VC.OUTPUT.ENABLE, on ? 1 : 0) { $0.on = on }
    }

    /// Set how many slots run, 1...numOutputSlots.  As `setOutputsEnabled`.
    @discardableResult
    func setOutputSlotCount(_ count: Int) -> UInt8 {
        setOutputBlock(VC.OUTPUT.SLOT_COUNT, UInt8(clamping: count)) { $0.count = count }
    }

    private func setOutputBlock(_ command: VendorCommand, _ value: UInt8,
                                _ change: @escaping (inout OutputBlock) -> Void) -> UInt8 {
        guard let status = transport.legacyAction(command, payload: Data([value]), family: .pin)?.first else { return 0xFF }
        if status == PIN_CONFIG_SUCCESS {
            DispatchQueue.main.async {
                var block = self.eventualOutputBlock
                change(&block)
                self.pendingOutputBlock = block == self.outputBlock ? nil : block
            }
        }
        return status
    }

    /// Wait (bounded) until the device has made an accepted change, then publish
    /// what runs and re-read the pin map.  Blocking; nil leaves a value out.
    @discardableResult
    func awaitOutputBlock(on: Bool? = nil, count: Int? = nil, timeout: TimeInterval = 3) -> Bool {
        func matches(_ b: OutputBlock) -> Bool { (on == nil || b.on == on) && (count == nil || b.count == count) }
        let generation = transport.generation
        let deadline = Date().addingTimeInterval(timeout)
        var live = readOutputBlock()
        while !(live.map(matches) ?? false), Date() < deadline, transport.generation == generation {
            Thread.sleep(forTimeInterval: 0.03)
            live = readOutputBlock()
        }
        DispatchQueue.main.async {
            // A newer change has its own wait and keeps its pending value.
            if self.pendingOutputBlock.map(matches) == true { self.pendingOutputBlock = nil }
            guard self.transport.generation == generation else { return }
            if let live {
                if self.outputBlock != live { self.outputBlock = live }
            } else {
                self.scheduleDeviceResync()   // the parameter block carries it too
            }
            self.refreshPinMap(force: true)
        }
        return live.map(matches) ?? false
    }

    /// A PARAM_CHANGED of the block byte: sent when a change is accepted, with
    /// the values it will bring, so the live state is followed from here.
    func applyNotifiedOutputBlock(_ raw: UInt8) {
        let block = OutputBlock(raw: raw, slots: numOutputSlots, hasSwitch: hasOutputSwitch)
        guard block != eventualOutputBlock else { return }
        pendingOutputBlock = block == outputBlock ? nil : block
        DispatchQueue.global(qos: .userInitiated).async { self.awaitOutputBlock(on: block.on, count: block.count) }
    }

    // MARK: What stops a start

    /// Why the device would refuse `target`, from its claim list and the stored
    /// settings.  It checks the starting slots as one unit, each other included.
    /// `claims` defaults to the cached pin map.  Main thread.
    func outputStartProblems(for target: OutputBlock, claims: [PinClaim]? = nil) -> [OutputStartProblem] {
        let before = eventualOutputBlock
        let claims = (claims ?? pinMap.snapshot.claims).filter(\.active)
        let starting = (0..<numOutputSlots).filter { target.uses($0) && !before.uses($0) }
        guard !starting.isEmpty, !platformName.hasPrefix("STM32") else { return [] }

        func isPWM(_ s: Int) -> Bool { outputSlotTypes[s] == OUTPUT_TYPE_PWM }
        func pins(_ s: Int) -> [UInt8] { isPWM(s) ? [outputPins[s], outputPinsR[s]] : [outputPins[s]] }
        func holder(_ pin: UInt8, except own: (PinClaim) -> Bool) -> String? {
            let names = claims.filter { $0.gpio == pin && !own($0) }.map(ownerName)
                .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            return names.isEmpty ? nil : names.joined(separator: ", ")
        }

        var problems: [OutputStartProblem] = []
        for (n, slot) in starting.enumerated() {
            let own = pins(slot)
            for pin in own {
                if let who = holder(pin, except: { $0.isOwned(by: .output, index: slot) }) {
                    problems.append(.init(slot: slot, text: "GPIO \(pin) is held by \(who)"))
                } else if let other = starting.prefix(n).first(where: { pins($0).contains(pin) }) {
                    problems.append(.init(slot: slot, text: "GPIO \(pin) is also set on Output \(other + 1)"))
                }
            }
            guard isPWM(slot) else { continue }
            if let text = pwmStartProblem(slot, target: target, starting: Array(starting.prefix(n)), claims: claims) {
                problems.append(.init(slot: slot, text: text))
            }
        }

        // The first I2S slot brings the clock pair up, unless something runs it already.
        let runsI2S = i2sInputEnabled || (0..<numOutputSlots).contains { before.uses($0) && outputSlotTypes[$0] == OUTPUT_TYPE_I2S }
        if !runsI2S, starting.contains(where: { outputSlotTypes[$0] == OUTPUT_TYPE_I2S }) {
            for pin in activeI2SClockPins {
                if let who = holder(pin, except: { $0.function == .i2sClock }) {
                    problems.append(.init(slot: nil, text: "I2S clock pin GPIO \(pin) is held by \(who)"))
                } else if let slot = starting.first(where: { pins($0).contains(pin) }) {
                    problems.append(.init(slot: nil, text: "I2S clock pin GPIO \(pin) is also set on Output \(slot + 1)"))
                }
            }
        }
        return problems
    }

    /// The rules only a PWM slot has: a legal pair, a PWM slice of its own, and
    /// a latency PWM can run at.
    private func pwmStartProblem(_ slot: Int, target: OutputBlock, starting: [Int], claims: [PinClaim]) -> String? {
        let l = outputPins[slot], r = outputPinsR[slot]
        guard pwmPinsPair(l, r) else { return "GPIO \(l) and GPIO \(r) are not a PWM pair" }
        let slice = pwmSlice(of: l)
        // Two outputs on one slice are named only when they share no pin, which is reported already.
        let others = (0..<numOutputSlots).filter { s in
            s != slot && target.uses(s) && outputSlotTypes[s] == OUTPUT_TYPE_PWM
                && (eventualOutputBlock.uses(s) || starting.contains(s))
                && ![outputPins[s], outputPinsR[s]].contains(l) && ![outputPins[s], outputPinsR[s]].contains(r)
        }
        if let s = others.first(where: { pwmSlice(of: outputPins[$0]) == slice }) {
            return "GPIO \(l)/\(r) use the same PWM hardware as Output \(s + 1)"
        }
        let dimmers = [CS_TYPE_LED_PWM, CS_TYPE_AUX_PWM]
        if let c = claims.first(where: { c in
            c.function == .controlSurface && dimmers.contains(Int(c.csType)) && c.gpio != l && c.gpio != r
                && pwmSlice(of: c.gpio) == slice
        }) {
            return "GPIO \(l)/\(r) use the same PWM hardware as \(ownerName(c)) on GPIO \(c.gpio)"
        }
        if outputLatencyOptions.first(where: { $0.id == outputLatencyStatus.requestedId })?.notPWM == true {
            return "PWM needs an output latency of 3 ms or more"
        }
        return nil
    }

    /// `outputStartProblems` against a fresh claim list, after a refusal.
    /// Blocking; call off the main thread.
    func describeOutputRefusal(of target: OutputBlock) -> [OutputStartProblem] {
        var claims: [PinClaim]?
        if case .success(let data) = transport.get(VC.SYS.PIN_CLAIMS, length: PinClaimsReply.requestSize) {
            claims = PinClaimsReply.decode(data)?.claims
        }
        return DispatchQueue.main.sync { outputStartProblems(for: target, claims: claims) }
    }

    /// The message for a refused switch or count, naming pins and their holders.
    static func outputRefusalMessage(_ status: UInt8, target: OutputBlock, enabling: Bool,
                                     problems: [OutputStartProblem]) -> String {
        let what = enabling ? "enable the main outputs" : "use \(target.count) output\(target.count == 1 ? "" : "s")"
        switch status {
        case PIN_CONFIG_WIRED_ONLY: return "Main outputs not changed. \(DeviceLinkStatus.wiredOnlyHelp)"
        case PIN_CONFIG_INVALID_OUTPUT: return "This device doesn't support that number of outputs"
        case 0xFF: return "Main outputs not changed: the device did not answer"
        default: break
        }
        if !problems.isEmpty { return "Can't \(what). " + problems.map(\.named).joined(separator: "; ") }
        switch status {
        case PIN_CONFIG_PIN_IN_USE: return "Can't \(what): a pin it needs is in use"
        case PIN_CONFIG_INVALID_PIN: return "Can't \(what): the pins of an output are invalid"
        case PIN_CONFIG_OUTPUT_ACTIVE:
            return "Can't \(what): a PWM output needs an output latency of 3 ms or more, at a sample rate PWM supports"
        default: return "Can't \(what): the device refused the change"
        }
    }

    // MARK: Nothing playing

    /// Why the device plays nothing, or will at a high rate, while the main
    /// outputs are off.  `silent` is false when it is only a limit to know about.
    func noMainOutputNotice(sampleRateHz: UInt32) -> (text: String, silent: Bool)? {
        guard !eventualOutputBlock.on else { return nil }
        guard adatSupported, adatEnabled else {
            return (adatSupported ? "The main outputs and ADAT are both off, so nothing plays."
                                  : "The main outputs are off, so nothing plays.", true)
        }
        if sampleRateHz > 48000 {
            let khz = String(format: "%g", Double(sampleRateHz) / 1000)
            return ("Only ADAT is on, and it pauses above 48 kHz, so nothing plays at \(khz) kHz.", true)
        }
        return ("Only ADAT is on. It pauses above 48 kHz, so nothing plays at 88.2 or 96 kHz.", false)
    }
}
