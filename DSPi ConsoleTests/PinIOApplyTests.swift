import XCTest
@testable import DSPi_Console

/// A device that follows the 1.1.7 pin rules closely enough to show order
/// bugs: a function holds its pins only while in use, a store never conflicts,
/// a start or a move of a running function does.  Input blocks hold their pins
/// while on, selected or not, and the source switch needs no pin.  RP2350 shape: four slots,
/// each with a stored right pin that a PWM slot claims along with its data pin.  Slots past the
/// output count, or all of them while the switch is off, hold nothing and store any valid pin.
private final class FakePinDevice: PinIODevice {
    var c: PinIOConfig
    /// True: a switch to PWM is refused with VC_ERR_STATE (a sub-3 ms latency).
    var pwmBarred = false
    /// Ops answered INVALID_PIN whatever the state.
    var refuse: [PinIOOp] = []
    /// Pins reported as claimed by something outside this model.
    var foreignClaims: Set<UInt8> = []
    private(set) var log: [PinIOOp] = []
    /// Output type, input source and clock mode switches are only queued, as
    /// on the device: they land when the caller waits for them.
    private var pending: [PinIOOp] = []
    /// False: a queued switch never lands (a wedged main loop).
    var appliesQueued = true

    static let valid: Set<UInt8> = Set((0...22).map(UInt8.init) + [26, 27, 28, 29])

    init(_ c: PinIOConfig) { self.c = c }

    private func used(_ s: Int) -> Bool { c.outputsOn! && s < c.outputCount! }
    private var anyI2S: Bool { c.slotTypes!.indices.contains { used($0) && c.slotTypes![$0] == 1 } }
    private var pair: Int { (c.clockPinMode == I2S_CLOCK_PIN_MODE_SPLIT && c.clockMode == I2S_CLOCK_MODE_SLAVE) ? 1 : 0 }
    private var clocksRun: Bool { anyI2S || c.i2sEnabled == true }
    private func spdifHeld(_ i: Int) -> Bool { c.spdifEnabled == true && i < c.spdifCount! }
    private var spdifSourceIndex: Int? {
        switch c.inputSource! {
        case INPUT_SOURCE_SPDIF: return 0
        case INPUT_SOURCE_SPDIF2...INPUT_SOURCE_SPDIF4: return c.inputSource! - INPUT_SOURCE_SPDIF2 + 1
        default: return nil
        }
    }

    /// Active claims as (owner, pin).
    func active() -> [(String, UInt8)] {
        var out: [(String, UInt8)] = []
        for (i, p) in c.outputPins!.enumerated() where used(i) {
            out.append(("out\(i)", p))
            if c.slotTypes![i] == OUTPUT_TYPE_PWM { out.append(("out\(i)", c.outputPinsR![i])) }
        }
        if clocksRun { let b = c.bckPins![pair]; out += [("bck\(pair)", b), ("bck\(pair)", b + 1)] }
        if c.mckEnabled == true { out.append(("mck", c.mckPin!)) }
        for (i, p) in c.spdifPins!.enumerated() where spdifHeld(i) { out.append(("spdif\(i)", p)) }
        if c.i2sEnabled == true {
            for p in 0..<(c.i2sChannels! / 2) { out.append(("i2s\(p)", c.i2sRxPins![p])) }
        }
        if c.adatEnabled == true { out.append(("adat", c.adatPin!)) }
        if c.adatInEnabled == true { out.append(("adatIn", c.adatInPin!)) }
        return out
    }

    private func held(_ pin: UInt8, by owner: String? = nil, except me: String) -> Bool {
        foreignClaims.contains(pin) || active().contains { $0.1 == pin && $0.0 != me && (owner == nil || $0.0 == owner) }
    }

    /// A claim-mode check of `pins` for `me`.
    private func claim(_ pins: [UInt8], _ me: String) -> UInt8 {
        guard pins.allSatisfy(Self.valid.contains) else { return PIN_CONFIG_INVALID_PIN }
        return pins.contains { held($0, except: me) } ? PIN_CONFIG_PIN_IN_USE : PIN_CONFIG_SUCCESS
    }

    private func store(_ pins: [UInt8]) -> UInt8 {
        pins.allSatisfy(Self.valid.contains) ? PIN_CONFIG_SUCCESS : PIN_CONFIG_INVALID_PIN
    }

    func perform(_ op: PinIOOp) -> UInt8 {
        log.append(op)
        if refuse.contains(op) { return PIN_CONFIG_INVALID_PIN }
        // The firmware compares a queued kind with the LIVE value: a SET equal
        // to it answers OK and changes nothing, leaving any queued switch.
        switch op {
        case .slotType(let slot, let t) where t == c.slotTypes![slot]: return 0
        case .outputsEnable(let on) where on == c.outputsOn: return 0
        case .outputCount(let n) where n == c.outputCount: return 0
        case .inputSource(let src) where src == c.inputSource: return 0
        default: break
        }
        let s = verdict(op)
        guard s == PIN_CONFIG_SUCCESS else { return s }
        if PinIOApply.isDeferred(op) { pending.append(op) } else { commit(op) }
        return s
    }

    func waitForApply(_ op: PinIOOp) -> Bool {
        guard appliesQueued else { return false }
        if let i = pending.firstIndex(of: op) { commit(pending.remove(at: i)) }
        return true
    }

    private func verdict(_ op: PinIOOp) -> UInt8 {
        switch op {
        case .outputPin(let i, let p):
            guard used(i) else { return store([p]) }
            guard c.slotTypes![i] == OUTPUT_TYPE_PWM else { return claim([p], "out\(i)") }
            return claim([p, partner(p, c.outputPinsR![i])], "out\(i)")
        case .outputPinR(let i, let p):
            if p == c.outputPinsR![i] { return 0 }
            guard pwmPinsPair(c.outputPins![i], p) else { return PIN_CONFIG_INVALID_PIN }
            return used(i) && c.slotTypes![i] == OUTPUT_TYPE_PWM ? claim([p], "out\(i)") : store([p])
        case .outputsEnable(let on): return on ? startSlots(on: true, count: c.outputCount!) : 0
        case .outputCount(let n):
            guard (1...4).contains(n) else { return PIN_CONFIG_INVALID_PARAM }
            return startSlots(on: c.outputsOn!, count: n)
        case .slotType(let s, _) where !used(s): return 0
        case .pwmLevel(_, let l): return l <= PWM_LEVEL_HIGH ? 0 : PIN_CONFIG_INVALID_PARAM
        case .slotType(let s, OUTPUT_TYPE_PWM):
            if pwmBarred { return PIN_CONFIG_OUTPUT_ACTIVE }
            let l = c.outputPins![s], r = c.outputPinsR![s]
            guard pwmPinsPair(l, r) else { return PIN_CONFIG_INVALID_PIN }
            return claim([l, r], "out\(s)")
        case .bckPin(let r, let p):
            if anyI2S && r == pair { return PIN_CONFIG_OUTPUT_ACTIVE }
            return clocksRun && r == pair ? claim([p, p + 1], "bck\(r)") : store([p, p + 1])
        case .slotType(_, let t):
            guard t == 1, !clocksRun else { return PIN_CONFIG_SUCCESS }
            let b = c.bckPins![pair]
            return claim([b, b + 1], "bck\(pair)")
        case .inputSource(let s):
            // No pin check; a source whose block is off is VC_ERR_STATE.
            switch s {
            case INPUT_SOURCE_I2S: return c.i2sEnabled == true ? 0 : PIN_CONFIG_OUTPUT_ACTIVE
            case INPUT_SOURCE_ADAT: return c.adatInEnabled == true ? 0 : PIN_CONFIG_OUTPUT_ACTIVE
            case INPUT_SOURCE_SPDIF: return spdifHeld(0) ? 0 : PIN_CONFIG_OUTPUT_ACTIVE
            case INPUT_SOURCE_SPDIF2...INPUT_SOURCE_SPDIF4:
                return spdifHeld(s - INPUT_SOURCE_SPDIF2 + 1) ? 0 : PIN_CONFIG_OUTPUT_ACTIVE
            default: return 0
            }
        case .mckEnable(let on): return on ? claim([c.mckPin!], "mck") : 0
        case .mckPin(let p): return c.mckEnabled == true ? PIN_CONFIG_OUTPUT_ACTIVE : store([p])
        case .spdifPin(let i, let p): return spdifHeld(i) ? claim([p], "spdif\(i)") : store([p])
        case .spdifEnable(let on):
            if !on { return spdifSourceIndex != nil ? PIN_CONFIG_OUTPUT_ACTIVE : 0 }
            return claimSpdif(0..<c.spdifCount!)
        case .spdifCount(let n):
            guard (1...4).contains(n) else { return PIN_CONFIG_INVALID_PARAM }
            if let src = spdifSourceIndex, src >= n { return PIN_CONFIG_OUTPUT_ACTIVE }
            return c.spdifEnabled == true && n > c.spdifCount! ? claimSpdif(c.spdifCount!..<n) : 0
        case .i2sEnable(let on):
            if !on { return c.inputSource == INPUT_SOURCE_I2S ? PIN_CONFIG_OUTPUT_ACTIVE : 0 }
            for p in 0..<(c.i2sChannels! / 2) where claim([c.i2sRxPins![p]], "i2s\(p)") != 0 { return PIN_CONFIG_PIN_IN_USE }
            return clocksRun ? PIN_CONFIG_SUCCESS : claim([c.bckPins![pair], c.bckPins![pair] + 1], "bck\(pair)")
        case .i2sRxPin(let p, let g):
            let inUse = c.i2sEnabled == true && p < c.i2sChannels! / 2
            return inUse ? claim([g], "i2s\(p)") : store([g])
        case .i2sChannels(let n):
            guard c.i2sEnabled == true, n > c.i2sChannels! else { return 0 }
            for p in (c.i2sChannels! / 2)..<(n / 2) where claim([c.i2sRxPins![p]], "i2s\(p)") != 0 { return PIN_CONFIG_PIN_IN_USE }
            return 0
        case .adatPin(let p): return c.adatEnabled == true ? claim([p], "adat") : store([p])
        case .adatEnable(let on): return on ? claim([c.adatPin!], "adat") : 0
        case .adatInPin(let p): return c.adatInEnabled == true ? claim([p], "adatIn") : store([p])
        case .adatInEnable(let on):
            if !on { return c.inputSource == INPUT_SOURCE_ADAT ? PIN_CONFIG_OUTPUT_ACTIVE : 0 }
            return claim([c.adatInPin!], "adatIn")
        case .clockPinMode, .clockMode, .mckMultiplier, .i2sRate, .adatInClockMode: return 0
        }
    }

    /// Every slot that would start, claimed as one unit with the clock pair it brings up.
    private func startSlots(on: Bool, count: Int) -> UInt8 {
        let starting = (0..<4).filter { on && $0 < count && !used($0) }
        var pins: [UInt8] = []
        for s in starting {
            pins.append(c.outputPins![s])
            guard c.slotTypes![s] == OUTPUT_TYPE_PWM else { continue }
            if pwmBarred { return PIN_CONFIG_OUTPUT_ACTIVE }
            guard pwmPinsPair(c.outputPins![s], c.outputPinsR![s]) else { return PIN_CONFIG_INVALID_PIN }
            pins.append(c.outputPinsR![s])
        }
        if !clocksRun, starting.contains(where: { c.slotTypes![$0] == 1 }) { pins += [c.bckPins![pair], c.bckPins![pair] + 1] }
        return Set(pins).count == pins.count ? claim(pins, "starting") : PIN_CONFIG_PIN_IN_USE
    }

    /// Inputs in `range` claimed as one unit: all or nothing.
    private func claimSpdif(_ range: Range<Int>) -> UInt8 {
        for i in range {
            let s = claim([c.spdifPins![i]], "spdif\(i)")
            if s != 0 { return s }
        }
        return 0
    }

    private func commit(_ op: PinIOOp) {
        switch op {
        case .slotType(let s, let t): c.slotTypes![s] = t
        case .outputPin(let i, let p):
            c.outputPins![i] = p
            c.outputPinsR![i] = partner(p, c.outputPinsR![i])
        case .outputPinR(let i, let p): c.outputPinsR![i] = p
        case .pwmLevel(let i, let l): c.pwmLevels![i] = l
        case .outputsEnable(let on): c.outputsOn = on
        case .outputCount(let n): c.outputCount = n
        case .bckPin(let r, let p): c.bckPins![r] = p
        case .clockPinMode(let m): c.clockPinMode = m
        case .clockMode(let m): c.clockMode = m
        case .mckEnable(let e): c.mckEnabled = e
        case .mckPin(let p): c.mckPin = p
        case .mckMultiplier(let m): c.mckMultiplier = m
        case .spdifPin(let i, let p): c.spdifPins![i] = p
        case .spdifEnable(let e): c.spdifEnabled = e
        case .spdifCount(let n): c.spdifCount = n
        case .i2sEnable(let e): c.i2sEnabled = e
        case .i2sChannels(let n): c.i2sChannels = n
        case .i2sRxPin(let i, let p): c.i2sRxPins![i] = p
        case .i2sRate(let r): c.i2sRate = r
        case .inputSource(let s): c.inputSource = s
        case .adatPin(let p): c.adatPin = p
        case .adatEnable(let e): c.adatEnabled = e
        case .adatInPin(let p): c.adatInPin = p
        case .adatInClockMode(let m): c.adatInClockMode = m
        case .adatInEnable(let e): c.adatInEnabled = e
        }
    }

    /// Firmware `pin_pwm_partner`: keep a right pin that still pairs, else the other channel.
    private func partner(_ l: UInt8, _ r: UInt8) -> UInt8 { pwmPinsPair(l, r) ? r : l ^ 1 }

    private func freeMask(_ me: String) -> UInt64 {
        Self.valid.filter { !held($0, except: me) }.reduce(0) { $0 | (1 << UInt64($1)) }
    }
    func freeMask(outputIndex: Int) -> UInt64? { freeMask("out\(outputIndex)") }
    func freeMask(spdifInput: Int) -> UInt64? { freeMask("spdif\(spdifInput)") }
    func freeMask(i2sPair: Int) -> UInt64? { freeMask("i2s\(i2sPair)") }

    /// Active claims plus every stored pin of a function that is off.
    func claimedPins() -> Set<UInt8>? {
        var s = Set(active().map(\.1)).union(foreignClaims)
        s.formUnion(c.outputPins!)
        s.formUnion(c.outputPinsR!)
        s.formUnion(c.bckPins!.flatMap { [$0, $0 + 1] })
        s.insert(c.mckPin!)
        s.formUnion(c.spdifPins!)
        s.formUnion(c.i2sRxPins!)
        s.insert(c.adatPin!)
        if c.adatInPin! != ADAT_INPUT_PIN_UNSET { s.insert(c.adatInPin!) }
        return s
    }

    private(set) var conflictPins: [UInt8] = []
    func conflictText(_ op: PinIOOp, pins: [UInt8]) -> String? { conflictPins = pins; return "held" }
}

final class PinIOApplyTests: XCTestCase {

    /// A refusal names who holds the pins, never the function being changed itself.
    func testARefusedOpKnowsItsOwnPins() {
        XCTAssertEqual(PinIOOp.slotType(1, OUTPUT_TYPE_PWM).pinOwner?.function, .output)
        XCTAssertEqual(PinIOOp.slotType(1, OUTPUT_TYPE_PWM).pinOwner?.index, 1)
        XCTAssertEqual(PinIOOp.bckPin(role: 1, 26).pinOwner?.index, 1)
        XCTAssertEqual(PinIOOp.adatInEnable(true).pinOwner?.function, .adatRx)
        XCTAssertNil(PinIOOp.outputsEnable(true).pinOwner)
        // A slot's data pin and its PWM pair are one owner.
        let pair = PinClaim(gpio: 6, functionID: PinFunction.pwmOut.rawValue, index: 1, active: true, role: 0, csType: 0)
        XCTAssertTrue(pair.isOwned(by: .output, index: 1))
        XCTAssertFalse(pair.isOwned(by: .output, index: 0))
    }

    /// A quiet RP2350: four S/PDIF slots on 6-9 with the default right pins, clocks idle.
    private func base() -> PinIOConfig {
        PinIOConfig(slotTypes: [0, 0, 0, 0], outputPins: [6, 7, 8, 9], outputPinsR: [7, 6, 9, 8],
                    pwmLevels: [2, 2, 2, 2], outputsOn: true, outputCount: 4,
                    bckPins: [14, 26], clockPinMode: I2S_CLOCK_PIN_MODE_UNIFIED, clockMode: I2S_CLOCK_MODE_MASTER,
                    mckEnabled: false, mckPin: 13, mckMultiplier: 0,
                    spdifPins: [5, 20, 21, 22], spdifEnabled: true, spdifCount: 1, i2sEnabled: false,
                    i2sChannels: 2, i2sRxPins: [1, 2, 3, 4], i2sRate: 48000, inputSource: INPUT_SOURCE_USB,
                    adatPin: 12, adatEnabled: false, adatInPin: ADAT_INPUT_PIN_UNSET, adatInClockMode: 0, adatInEnabled: false)
    }

    @discardableResult
    private func apply(_ dev: FakePinDevice, _ target: PinIOConfig) -> PinIOApply {
        let r = PinIOApply(device: dev, current: dev.c, target: target)
        r.run()
        return r
    }

    /// The old order set the slot type first, which start-checks the OLD
    /// clock pair; here the pair is stored before the slot goes to I2S.
    func testClockPinsBeforeSlotType() {
        var cur = base()
        cur.spdifCount = 2
        cur.spdifPins = [5, 14, 21, 22]           // S/PDIF 2 holds GPIO 14
        let dev = FakePinDevice(cur)
        var tgt = cur
        tgt.slotTypes = [1, 0, 0, 0]
        tgt.bckPins = [16, 26]
        let r = apply(dev, tgt)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(dev.c.bckPins, [16, 26])
        XCTAssertEqual(dev.c.slotTypes, [1, 0, 0, 0])
        XCTAssertLessThan(dev.log.firstIndex(of: .bckPin(role: 0, 16))!, dev.log.firstIndex(of: .slotType(0, 1))!)
    }

    /// Moving the clock pair the I2S outputs run on parks them on S/PDIF.
    func testClockPinChangeWhileSlotsStayI2S() {
        var cur = base()
        cur.slotTypes = [1, 1, 0, 0]
        let dev = FakePinDevice(cur)
        var tgt = cur
        tgt.bckPins = [16, 26]
        let r = apply(dev, tgt)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(dev.c.bckPins, [16, 26])
        XCTAssertEqual(dev.c.slotTypes, [1, 1, 0, 0])
    }

    /// The I2S block switches on once its data pins are in place, then the
    /// source follows.
    func testSourceAfterRxPins() {
        let cur = base()
        let dev = FakePinDevice(cur)
        var tgt = cur
        tgt.spdifPins = [19, 20, 21, 22]           // S/PDIF 1 leaves GPIO 5
        tgt.i2sRxPins = [5, 2, 3, 4]               // I2S data takes it
        tgt.i2sEnabled = true
        tgt.inputSource = INPUT_SOURCE_I2S
        let r = apply(dev, tgt)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(dev.c.i2sEnabled, true)
        XCTAssertEqual(dev.c.inputSource, INPUT_SOURCE_I2S)
        XCTAssertLessThan(dev.log.firstIndex(of: .i2sEnable(true))!, dev.log.firstIndex(of: .inputSource(INPUT_SOURCE_I2S))!)
        XCTAssertEqual(dev.c.i2sRxPins?[0], 5)
        XCTAssertEqual(dev.c.spdifPins?[0], 19)
    }

    /// Two running outputs swapping pins go through an unclaimed temp pin.
    func testOutputSwapRoutesThroughUnclaimedPin() {
        let cur = base()
        let dev = FakePinDevice(cur)
        var tgt = cur
        tgt.outputPins = [7, 6, 8, 9]
        let r = apply(dev, tgt)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(dev.c.outputPins, [7, 6, 8, 9])
        XCTAssertEqual(r.notes.count, 1)
        // The temp pin had no claim of any kind, stored ones included.
        let temps = dev.log.compactMap { op -> UInt8? in
            if case .outputPin(_, let p) = op, ![6, 7].contains(p) { return p }
            return nil
        }
        XCTAssertEqual(temps.count, 1)
        XCTAssertFalse(FakePinDevice(cur).claimedPins()!.contains(temps[0]))
    }

    /// An input in the swap takes the temp pin, since it drives nothing.
    func testSwapWithInputMovesTheInput() {
        let cur = base()
        let dev = FakePinDevice(cur)
        var tgt = cur
        tgt.outputPins = [5, 7, 8, 9]
        tgt.spdifPins = [6, 20, 21, 22]
        let r = apply(dev, tgt)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(dev.c.outputPins?[0], 5)
        XCTAssertEqual(dev.c.spdifPins?[0], 6)
        // Only the input visited a pin outside the two being swapped.
        let detours = dev.log.filter { op in
            switch op {
            case .spdifPin(0, let p), .outputPin(0, let p): return ![5, 6].contains(p)
            default: return false
            }
        }
        XCTAssertEqual(detours.count, 1, "one visit to the temp pin")
        XCTAssertTrue(detours.allSatisfy { if case .spdifPin = $0 { return true } else { return false } })
    }

    /// No unclaimed pin for an output-only swap: nothing moves, the user is told.
    func testSwapWithNoEligiblePinStops() {
        let cur = base()
        let dev = FakePinDevice(cur)
        dev.foreignClaims = FakePinDevice.valid.subtracting([6, 7])
        var tgt = cur
        tgt.outputPins = [7, 6, 8, 9]
        let r = apply(dev, tgt)
        XCTAssertEqual(dev.c.outputPins, [6, 7, 8, 9])
        XCTAssertFalse(r.problems.isEmpty)
        XCTAssertTrue(r.notes.contains { $0.contains("by hand") })
    }

    /// The second move of a swap is refused: the first goes back.
    func testSwapRollsBackWhenTheSecondMoveFails() {
        let cur = base()
        let dev = FakePinDevice(cur)
        dev.refuse = [.outputPin(1, 6)]
        var tgt = cur
        tgt.outputPins = [7, 6, 8, 9]
        let r = apply(dev, tgt)
        XCTAssertEqual(dev.c.outputPins, [6, 7, 8, 9])
        XCTAssertFalse(r.problems.isEmpty)
    }

    /// Slot 1 PWM output on PWM slice 5 (GPIO 10/11), the rest S/PDIF.
    private func pwmBase() -> PinIOConfig {
        var c = base()
        c.slotTypes = [OUTPUT_TYPE_PWM, 0, 0, 0]
        c.outputPins = [10, 7, 8, 9]
        c.outputPinsR = [11, 6, 9, 8]
        return c
    }

    /// The data pin moves first (dragging the right pin), then the switch claims the pair.
    func testPwmSwitchMovesPinsThenClaimsPair() {
        let dev = FakePinDevice(base())
        var tgt = base()
        tgt.slotTypes = [OUTPUT_TYPE_PWM, 0, 0, 0]
        tgt.outputPins = [10, 7, 8, 9]
        tgt.outputPinsR = [11, 6, 9, 8]
        let r = apply(dev, tgt)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(dev.c.slotTypes, [OUTPUT_TYPE_PWM, 0, 0, 0])
        XCTAssertEqual(dev.c.outputPins, [10, 7, 8, 9])
        XCTAssertEqual(dev.c.outputPinsR, [11, 6, 9, 8])
        XCTAssertLessThan(dev.log.firstIndex(of: .outputPin(0, 10))!, dev.log.firstIndex(of: .slotType(0, OUTPUT_TYPE_PWM))!)
    }

    /// The default right pin of slot 1 is slot 2's live data pin: the switch is refused.
    func testPwmSwitchRefusedOnHeldRightPin() {
        let dev = FakePinDevice(base())
        var tgt = base()
        tgt.slotTypes = [OUTPUT_TYPE_PWM, 0, 0, 0]
        let r = apply(dev, tgt)
        XCTAssertEqual(dev.c.slotTypes, [0, 0, 0, 0])
        XCTAssertTrue(r.problems.contains { $0.hasPrefix("Output 1 switch to PWM rejected by the device (pin already in use)") }, "\(r.problems)")
    }

    /// A latency below 3 ms bars PWM (VC_ERR_STATE); the reason names the latency.
    func testPwmSwitchRefusedByLatency() {
        let dev = FakePinDevice(base())
        dev.pwmBarred = true
        var tgt = base()
        tgt.slotTypes = [OUTPUT_TYPE_PWM, 0, 0, 0]
        tgt.outputPins = [10, 7, 8, 9]
        tgt.outputPinsR = [11, 6, 9, 8]
        let r = apply(dev, tgt)
        XCTAssertEqual(dev.c.slotTypes, [0, 0, 0, 0])
        XCTAssertTrue(r.problems.contains { $0.contains("output latency of 3 ms") })
    }

    /// Moving a running PWM pair parks the slot on S/PDIF and switches it back after.
    func testPwmPairMoveParksAndRestores() {
        let dev = FakePinDevice(pwmBase())
        var tgt = pwmBase()
        tgt.outputPins = [18, 7, 8, 9]
        tgt.outputPinsR = [19, 6, 9, 8]
        let r = apply(dev, tgt)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(dev.c.slotTypes, [OUTPUT_TYPE_PWM, 0, 0, 0])
        XCTAssertEqual(dev.c.outputPins?[0], 18)
        XCTAssertEqual(dev.c.outputPinsR?[0], 19)
        let park = dev.log.firstIndex(of: .slotType(0, OUTPUT_TYPE_SPDIF))!
        XCTAssertLessThan(park, dev.log.firstIndex(of: .outputPin(0, 18))!)
        XCTAssertLessThan(dev.log.firstIndex(of: .outputPin(0, 18))!, dev.log.lastIndex(of: .slotType(0, OUTPUT_TYPE_PWM))!)
    }

    /// Swapping the pair's channels (right pin to the even GPIO) is a right-pin move only.
    func testPwmChannelSwap() {
        let dev = FakePinDevice(pwmBase())
        var tgt = pwmBase()
        tgt.outputPins = [11, 7, 8, 9]
        tgt.outputPinsR = [10, 6, 9, 8]
        let r = apply(dev, tgt)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(dev.c.slotTypes, [OUTPUT_TYPE_PWM, 0, 0, 0])
        XCTAssertEqual(dev.c.outputPins?[0], 11)
        XCTAssertEqual(dev.c.outputPinsR?[0], 10)
    }

    /// A right pin outside the left pin's slice is refused with its own reason.
    func testRightPinThatDoesNotPairIsReported() {
        let dev = FakePinDevice(base())
        var tgt = base()
        tgt.outputPinsR = [18, 6, 9, 8]
        let r = apply(dev, tgt)
        XCTAssertEqual(dev.c.outputPinsR?[0], 7)
        XCTAssertTrue(r.problems.contains { $0.contains("not the PWM partner of the left pin") })
    }

    /// Levels apply after the types; a level past High is refused.
    func testPwmLevels() {
        let dev = FakePinDevice(pwmBase())
        var tgt = pwmBase()
        tgt.pwmLevels = [PWM_LEVEL_LOW, 2, 3, 2]
        let r = apply(dev, tgt)
        XCTAssertEqual(dev.c.pwmLevels, [PWM_LEVEL_LOW, 2, 2, 2])
        XCTAssertEqual(r.problems.count, 1)
        XCTAssertTrue(r.problems[0].hasPrefix("Output 3 PWM level rejected by the device (invalid value)"), "\(r.problems)")
    }

    /// Cutting the count below the input that is the source: the source steps
    /// aside first.
    func testSourceStepsAsideBeforeItsInputIsCut() {
        var cur = base()
        cur.spdifCount = 2
        cur.inputSource = INPUT_SOURCE_SPDIF2
        let dev = FakePinDevice(cur)
        var tgt = cur
        tgt.spdifCount = 1
        tgt.inputSource = INPUT_SOURCE_SPDIF
        let r = apply(dev, tgt)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(dev.c.inputSource, INPUT_SOURCE_SPDIF)
        XCTAssertEqual(dev.c.spdifCount, 1)
    }

    /// Switching a whole block off under the source: it steps aside to the
    /// target source first, here I2S, whose block the target turns on - so
    /// it goes via USB and ends on I2S.
    func testSourceLeavesABlockThatGoesOff() {
        var cur = base()
        cur.inputSource = INPUT_SOURCE_SPDIF
        let dev = FakePinDevice(cur)
        var tgt = cur
        tgt.spdifEnabled = false
        tgt.i2sEnabled = true
        tgt.inputSource = INPUT_SOURCE_I2S
        let r = apply(dev, tgt)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(dev.c.spdifEnabled, false)
        XCTAssertEqual(dev.c.inputSource, INPUT_SOURCE_I2S)
        XCTAssertEqual(dev.log.first, .inputSource(INPUT_SOURCE_USB))
    }

    /// A source switch into a block that is already on needs no pin at all,
    /// even while another function sits on a pin the block does not use.
    func testSourceSwitchIntoAnOnBlockNeedsNoPins() {
        var cur = base()
        cur.i2sEnabled = true
        cur.spdifCount = 3
        let dev = FakePinDevice(cur)
        var tgt = cur
        tgt.inputSource = INPUT_SOURCE_SPDIF3
        let r = apply(dev, tgt)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(dev.log, [.inputSource(INPUT_SOURCE_SPDIF3)])
    }

    /// The I2S block claims its clock pair even with no I2S output: a held
    /// BCK pin refuses the switch and the source stays where it was.
    func testI2SBlockOnRefusedOnHeldClockPin() {
        var cur = base()
        cur.outputPins = [6, 15, 8, 9]          // Output 2 sits on LRCLK
        let dev = FakePinDevice(cur)
        var tgt = cur
        tgt.i2sEnabled = true
        tgt.inputSource = INPUT_SOURCE_I2S
        let r = apply(dev, tgt)
        XCTAssertEqual(dev.c.i2sEnabled, false)
        XCTAssertEqual(dev.c.inputSource, INPUT_SOURCE_USB)
        XCTAssertTrue(r.problems.contains { $0.hasPrefix("I2S input rejected") })
        XCTAssertTrue(r.notes.contains { $0.contains("stayed on USB") })
    }

    /// A count raise claims every new input as one unit: one held pin and the
    /// count stays where it was.
    func testSpdifCountRaiseIsAllOrNothing() {
        var cur = base()
        cur.spdifPins = [5, 20, 7, 22]             // input 3 on Output 2's pin
        let dev = FakePinDevice(cur)
        var tgt = cur
        tgt.spdifCount = 4
        let r = apply(dev, tgt)
        XCTAssertEqual(dev.c.spdifCount, 1)
        XCTAssertTrue(r.problems.contains { $0.hasPrefix("S/PDIF input count rejected") })
    }

    /// A refused I2S channel raise asks about the new pairs only, not the ones already running.
    func testI2SChannelRaiseReportsOnlyTheNewPairs() {
        var cur = base()
        cur.i2sEnabled = true
        cur.i2sRxPins = [1, 7, 3, 4]               // pair 2 on Output 2's pin
        let dev = FakePinDevice(cur)
        var tgt = cur
        tgt.i2sChannels = 4
        let r = apply(dev, tgt)
        XCTAssertEqual(dev.c.i2sChannels, 2)
        XCTAssertTrue(r.problems.contains { $0.hasPrefix("I2S input channels rejected") }, "\(r.problems)")
        XCTAssertEqual(dev.conflictPins, [7])
    }

    /// While the block is off its count and pins are plain stores; the switch
    /// then claims them all at once.
    func testSpdifCountAndPinsStoreWhileOffThenSwitchOn() {
        var cur = base()
        cur.spdifEnabled = false
        cur.spdifPins = [5, 6, 21, 22]             // input 2 stored on Output 1's pin
        let dev = FakePinDevice(cur)
        var tgt = cur
        tgt.spdifEnabled = true
        tgt.spdifCount = 2
        tgt.spdifPins = [5, 19, 21, 22]
        let r = apply(dev, tgt)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(dev.c.spdifEnabled, true)
        XCTAssertEqual(dev.c.spdifCount, 2)
        XCTAssertEqual(dev.c.spdifPins?[1], 19)
        XCTAssertLessThan(dev.log.firstIndex(of: .spdifCount(2))!, dev.log.firstIndex(of: .spdifEnable(true))!)
    }

    // MARK: Main output switch and count

    /// Lowering the count frees pins before anything wants them, here for ADAT
    /// and for a PWM pair on slot 1's factory pins.
    func testLowerCountFreesPinsFirst() {
        var cur = base()
        cur.adatEnabled = true
        let dev = FakePinDevice(cur)
        var tgt = cur
        tgt.outputCount = 1
        tgt.slotTypes = [OUTPUT_TYPE_PWM, 0, 0, 0]
        tgt.adatPin = 8
        let r = apply(dev, tgt)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(dev.log.first, .outputCount(1))
        XCTAssertEqual(dev.c.slotTypes?[0], OUTPUT_TYPE_PWM)
        XCTAssertEqual(dev.c.adatPin, 8)
    }

    /// ADAT takes output 1's pin: the outputs go off first, and nothing visits a spare pin.
    func testAdatTakesAMainOutputPin() {
        let dev = FakePinDevice(base())
        var tgt = base()
        tgt.outputsOn = false
        tgt.adatPin = 6
        tgt.adatEnabled = true
        let r = apply(dev, tgt)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(r.notes, [])
        XCTAssertEqual(dev.log, [.outputsEnable(false), .adatPin(6), .adatEnable(true)])
    }

    /// And back: ADAT leaves the pin before the outputs start on it.
    func testOutputsStartAfterAdatLeavesTheirPin() {
        var cur = base()
        cur.outputsOn = false
        cur.adatPin = 6
        cur.adatEnabled = true
        let dev = FakePinDevice(cur)
        let r = apply(dev, { var t = base(); t.adatEnabled = true; return t }())
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(dev.c.outputsOn, true)
        XCTAssertEqual(dev.c.adatPin, 12)
        XCTAssertLessThan(dev.log.firstIndex(of: .adatPin(12))!, dev.log.firstIndex(of: .outputsEnable(true))!)
    }

    /// A raise is refused until the new slots' pins have moved, so types and pins are stored first.
    func testRaiseStoresTheNewSlotsFirst() {
        var cur = base()
        cur.outputCount = 2
        cur.outputPins = [6, 7, 5, 5]              // 3 and 4 stored on S/PDIF 1's pin
        let dev = FakePinDevice(cur)
        var tgt = base()
        tgt.slotTypes = [0, 0, OUTPUT_TYPE_PWM, 1]
        tgt.outputPins = [6, 7, 18, 9]
        tgt.outputPinsR = [7, 6, 19, 8]
        let r = apply(dev, tgt)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(dev.c, tgt)
        XCTAssertFalse(dev.log.contains(.slotType(2, OUTPUT_TYPE_SPDIF)), "a stopped slot is not parked")
        XCTAssertEqual(dev.log.last, .outputCount(4))
    }

    /// While off the count is a plain store, and the switch then claims every slot at once.
    func testCountBeforeSwitchingOn() {
        var cur = base()
        cur.outputsOn = false
        cur.outputCount = 1
        let dev = FakePinDevice(cur)
        let r = apply(dev, base())
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(dev.log, [.outputCount(4), .outputsEnable(true)])
    }

    /// A target without the two settings (an older file) leaves them alone and
    /// stores the pins of the slots that are not in use, held or not.
    func testTargetWithoutTheSettingsKeepsThem() {
        var cur = base()
        cur.outputsOn = false
        cur.outputCount = 2
        cur.adatPin = 8
        cur.adatEnabled = true
        let dev = FakePinDevice(cur)
        var tgt = cur
        tgt.outputsOn = nil
        tgt.outputCount = nil
        tgt.outputPins = [8, 7, 6, 9]
        let r = apply(dev, tgt)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(dev.c.outputPins, [8, 7, 6, 9])
        XCTAssertEqual([dev.c.outputsOn], [false])
        XCTAssertEqual(dev.c.outputCount, 2)
    }

    /// The I2S clock pins are locked only while an I2S output runs.
    func testClockPinsMoveUnderAStoppedI2SOutput() {
        var cur = base()
        cur.outputCount = 2
        cur.slotTypes = [0, 0, 1, 0]
        let dev = FakePinDevice(cur)
        var tgt = cur
        tgt.bckPins = [16, 26]
        let r = apply(dev, tgt)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(dev.log, [.bckPin(role: 0, 16)])
    }

    /// Refusals: a held pin changes nothing, a barred PWM output names the latency.
    func testRefusedStartIsReported() {
        var cur = base()
        cur.outputsOn = false
        let dev = FakePinDevice(cur)
        dev.foreignClaims = [9]
        let r = apply(dev, base())
        XCTAssertEqual(dev.c.outputsOn, false)
        XCTAssertEqual(r.problems, ["Main outputs rejected by the device (pin already in use): held"])

        cur.outputsOn = true
        cur.outputCount = 1
        cur.slotTypes = [0, OUTPUT_TYPE_PWM, 0, 0]
        cur.outputPins = [6, 18, 8, 9]
        cur.outputPinsR = [7, 19, 9, 8]
        let barred = FakePinDevice(cur)
        barred.pwmBarred = true
        var tgt = cur
        tgt.outputCount = 2
        let p = apply(barred, tgt).problems
        XCTAssertEqual(barred.c.outputCount, 1)
        XCTAssertTrue(p.first?.contains("output latency of 3 ms") == true, "\(p)")
    }

    /// A queued switch that never lands is reported, and the routine does not
    /// carry on as if it had.
    func testQueuedSwitchThatNeverLandsIsReported() {
        var cur = base()
        cur.slotTypes = [1, 1, 0, 0]
        let dev = FakePinDevice(cur)
        dev.appliesQueued = false
        var tgt = cur
        tgt.bckPins = [16, 26]
        let r = apply(dev, tgt)
        XCTAssertTrue(r.problems.contains { $0.contains("did not take effect") })
        XCTAssertEqual(dev.c.bckPins?[0], 14, "the pair could not move under running clocks")
    }

    /// With the I2S block on (not selected, no I2S output) the clock pair is in
    /// use, so an output swapping onto LRCLK while the pair moves onto the
    /// output's pin is broken through a temporary pin.
    func testSwapWithClockPairWhileI2SBlockOn() {
        var cur = base()
        cur.i2sEnabled = true
        cur.outputPins = [16, 7, 8, 9]
        let dev = FakePinDevice(cur)
        var tgt = cur
        tgt.bckPins = [16, 26]
        tgt.outputPins = [15, 7, 8, 9]
        let r = apply(dev, tgt)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(dev.c.bckPins?[0], 16)
        XCTAssertEqual(dev.c.outputPins?[0], 15)
    }

    /// A target that leaves the source alone keeps the playing input's block,
    /// as the firmware's restores do: the count is not cut below it.
    func testLiveSourceKeepsItsBlock() {
        var cur = base()
        cur.spdifCount = 2
        cur.inputSource = INPUT_SOURCE_SPDIF2
        let dev = FakePinDevice(cur)
        var tgt = cur
        tgt.spdifCount = 1
        tgt.inputSource = nil                      // Settings Revert leaves the source alone
        let r = apply(dev, tgt)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(dev.c.inputSource, INPUT_SOURCE_SPDIF2)
        XCTAssertEqual(dev.c.spdifCount, 2)
        XCTAssertTrue(r.notes.contains { $0.contains("S/PDIF input 2 stayed on") })
    }

    /// The same for an I2S source whose block the target switches off.
    func testLiveI2SSourceKeepsItsBlock() {
        var cur = base()
        cur.i2sEnabled = true
        cur.inputSource = INPUT_SOURCE_I2S
        let dev = FakePinDevice(cur)
        var tgt = cur
        tgt.i2sEnabled = false
        tgt.inputSource = nil
        let r = apply(dev, tgt)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(dev.c.i2sEnabled, true)
        XCTAssertEqual(dev.c.inputSource, INPUT_SOURCE_I2S)
    }

    /// A function that is off stores a held pin; enabling it there is refused and reported.
    func testEnableOnHeldPinIsReported() {
        let cur = base()
        let dev = FakePinDevice(cur)
        var tgt = cur
        tgt.mckEnabled = true
        tgt.mckPin = 6                              // Output 1 holds it
        let r = apply(dev, tgt)
        XCTAssertEqual(dev.c.mckPin, 6, "stored")
        XCTAssertEqual(dev.c.mckEnabled, false)
        XCTAssertTrue(r.problems.contains { $0.hasPrefix("MCK enable") })
    }
}
