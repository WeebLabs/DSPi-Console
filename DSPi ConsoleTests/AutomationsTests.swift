import Combine
import XCTest
@testable import DSPi_Console

/// The CS macro and trigger commands of a caps v28 device, with scripted refusals.
private final class AutomationFakeDevice: DeviceTransport {
    var session: LinkSessionID = 1
    var generation: UInt64 = 1
    var isConnected: Bool { true }
    var isConnectedPublisher: AnyPublisher<Bool, Never> { Just(true).eraseToAnyPublisher() }
    var availableDevices: [DSPiDevice] = []
    var availableDevicesPublisher: AnyPublisher<[DSPiDevice], Never> { Just([]).eraseToAnyPublisher() }
    var selectedDevice: DSPiDevice? = nil
    var selectedDevicePublisher: AnyPublisher<DSPiDevice?, Never> { Just(nil).eraseToAnyPublisher() }
    var errorMessage: String? = nil
    var errorMessagePublisher: AnyPublisher<String?, Never> { Just(nil).eraseToAnyPublisher() }
    var deviceProtocol: DeviceProtocolState { .paged(major: 1, minor: 0) }
    var deviceProtocolPublisher: AnyPublisher<DeviceProtocolState, Never> { Just(deviceProtocol).eraseToAnyPublisher() }
    func selectDevice(_ device: DSPiDevice) {}
    func reconnect() {}
    func disconnect() {}
    func markDisconnected() {}
    func addNotificationObserver(_ handler: @escaping (LinkNotification) -> Void) -> AnyCancellable { AnyCancellable {} }

    private let lock = NSLock()
    private var macro = Data(count: 132)
    private var last: (status: UInt8, slot: UInt8) = (0, 0xFF)
    private var _log: [String] = []
    private(set) var trigger = Data(count: 54)
    private(set) var armed: UInt8 = 1
    var log: [String] { lock.lock(); defer { lock.unlock() }; return _log }
    /// CS_STATUS_* for the first macro step, and for any trigger with events on.
    var stepResult = PIN_CONFIG_SUCCESS
    var enabledTriggerResult = PIN_CONFIG_SUCCESS
    /// The answer to any first step but the stored one.
    var newStepResult = PIN_CONFIG_SUCCESS
    /// Refuse a changed first step at the command itself, as off USB.
    var blocksNewSteps = false
    /// Called after a trigger is written.
    var onTrigger: (() -> Void)?
    /// A stored trigger that no longer validates: only an empty one is accepted.
    var triggerRefusal = PIN_CONFIG_SUCCESS
    /// Refuse a trigger with events on at the command itself, as off USB.
    var blocksEnabled = false
    var fireStatus: LinkStatus = .ok

    private var firstStep = Data()
    func store(_ m: CsMacro, _ t: CsAutoTrigger) {
        macro = m.fullData()
        trigger = t.toData()
        firstStep = m.steps[0].toData()
    }

    func sendControlRequest(request: UInt8, value: UInt16, index: UInt16, data: Data) {
        sendControlResult(request: request, value: value, index: index, data: data) { _ in }
    }
    func sendControlResult(request: UInt8, value: UInt16, index: UInt16, data: Data,
                           completion: @escaping (LinkStatus) -> Void) {
        lock.lock()
        var status = LinkStatus.ok
        switch VendorCommand((index & 0xFF00) | UInt16(request)) {
        case VC.CS.MACRO_STEP:
            let s = Int(value >> 8)
            if s == 0 { _log.append("steps") }
            let isNew = s == 0 && data != firstStep
            if isNew && blocksNewSteps { status = .vcBlocked; break }
            let result = s != 0 ? PIN_CONFIG_SUCCESS : isNew && newStepResult != PIN_CONFIG_SUCCESS ? newStepResult : stepResult
            if result == PIN_CONFIG_SUCCESS { macro.replaceSubrange((36 + s * 12)..<(48 + s * 12), with: data) }
            last = (result, CS_LAST_SLOT_MACRO_FLAG)
        case VC.CS.MACRO_HEADER:
            macro.replaceSubrange(0..<36, with: data)
            last = (PIN_CONFIG_SUCCESS, CS_LAST_SLOT_MACRO_FLAG)
        case VC.CS.AUTO_TRIGGER:
            let on = data[0] & CS_AUTO_FLAG_ENABLED != 0
            let empty = data == Data(count: 54)
            _log.append(empty ? "clear" : on ? "on" : "paused")
            if on && blocksEnabled { status = .vcBlocked; break }
            let result = triggerRefusal != PIN_CONFIG_SUCCESS && !empty ? triggerRefusal : on ? enabledTriggerResult : PIN_CONFIG_SUCCESS
            if result == PIN_CONFIG_SUCCESS { trigger = data }
            last = (result, CS_LAST_SLOT_AUTO_FLAG)
            onTrigger?()
        case VC.CS.AUTO_ARM: armed = data[0] == 0 ? 0 : 1
        case VC.CS.MACRO_FIRE: status = fireStatus
        default: break
        }
        lock.unlock()
        completion(status)
    }
    func getControlResult(request: UInt8, value: UInt16, index: UInt16, length: UInt16) -> Result<Data, LinkStatus> {
        lock.lock(); defer { lock.unlock() }
        switch VendorCommand((index & 0xFF00) | UInt16(request)) {
        case VC.CS.MACRO: return .success(macro)
        case VC.CS.MACRO_HEADER: return .success(macro.prefix(36))
        case VC.CS.AUTO_TRIGGER: return .success(trigger)
        case VC.CS.AUTO_STATUS: return .success(Data([3, 3, armed]) + Data(count: 21))
        case VC.CS.STATUS: return .success(Data([last.status, last.slot, 16]) + Data(count: Int(CS_STATUS_LEN) - 3))
        default: return .failure(.vcUnknown)
        }
    }
}

/// Automation triggers (caps v28): wire bytes against the firmware's structs,
/// the editing rules, and the notification.
final class AutomationsTests: XCTestCase {

    private let dts = CsAutoTerm(noun: UInt8(CS_NOUN_SPDIF_FORMAT), op: CS_AUTO_OP_EQ, value: 2)
    private let quiet = CsAutoTerm(noun: UInt8(CS_NOUN_LEVEL), op: CS_AUTO_OP_LT, flags: CS_FLAG_REQUIRE_ALL,
                                   index: 0, targets: 0x0201, value: -45 * 256)

    // MARK: Wire

    func testTermBytes() {
        XCTAssertEqual([UInt8](quiet.toData()), [UInt8(CS_NOUN_LEVEL), 4, 0x80, 0, 0x01, 0x02, 0x00, 0xD3])
        XCTAssertEqual(CsAutoTerm.fromData(quiet.toData()), quiet)
        XCTAssertEqual([UInt8](CsAutoTerm().toData()), Array(repeating: 0, count: 8))
        XCTAssertNil(CsAutoTerm.fromData(Data(count: 7)))
    }

    /// Every field at the firmware's offset, read back from a slice that does not start at 0.
    func testTriggerLayout() {
        var t = CsAutoTrigger(flags: 0x0D, holdOff: 0x0102, release: 0x0304)
        t.events[0] = dts
        t.events[2] = quiet
        t.conditions[1] = quiet
        let d = t.toData()
        XCTAssertEqual(d.count, Int(CS_AUTO_TRIGGER_LEN))
        XCTAssertEqual([UInt8](d.prefix(6)), [0x0D, 0, 0x02, 0x01, 0x04, 0x03])
        XCTAssertEqual(d[6..<14], dts.toData())
        XCTAssertEqual(d[22..<30], quiet.toData())
        XCTAssertEqual(d[38..<46], quiet.toData())
        XCTAssertEqual(CsAutoTrigger.fromData((Data([9, 9, 9]) + d).dropFirst(3)), t)
        XCTAssertNil(CsAutoTrigger.fromData(d.dropLast()))
        XCTAssertEqual(CsAutoTrigger().toData(), Data(count: 54))
    }

    func testStatusDecode() {
        var d = Data([3, 3, 0x01, 0xFF, 0x02, 0x81, 4, 1])
        d.append(contentsOf: [0, 0x27, 0, 0, 0, 0, 0, 0])
        d.append(contentsOf: [5, 0, 0, 0, 0, 0, 0, 255])
        let s = CsAutoStatusPacket.fromData(d)!
        XCTAssertTrue(s.isArmed)
        XCTAssertEqual(s.running, CS_MACRO_NONE)
        XCTAssertTrue(s.isPending(1))
        XCTAssertFalse(s.isPending(0))
        XCTAssertTrue(s.isTripped(0) && s.isTripped(7))
        XCTAssertEqual(s.status[1], CS_STATUS_INVALID_TRIGGER)
        XCTAssertEqual(s.runCount, [5, 0, 0, 0, 0, 0, 0, 255])
        d[2] = 0x02
        XCTAssertFalse(CsAutoStatusPacket.fromData(d)!.isArmed)
        XCTAssertNil(CsAutoStatusPacket.fromData(d.dropLast()))
    }

    func testNotification() {
        let e = CsAutoEvent(notification: Data([2, 0x17, 0, 9, 3, 5, 0xFF, 0]))
        XCTAssertEqual(e?.automation, 3)
        XCTAssertEqual(e?.reason, .manualRefused)
        XCTAssertNil(CsAutoEvent(notification: Data([2, 0x16, 0, 9, 3, 5, 0xFF, 0])))
        XCTAssertNil(CsAutoEvent(notification: Data([2, 0x17, 0, 9, 8, 1, 0, 0])), "no such automation")
        XCTAssertNil(CsAutoEvent(notification: Data([2, 0x17, 0, 9])))
    }

    func testNumbering() {
        XCTAssertEqual([CS_NOUN_SPDIF_FORMAT, CS_NOUN_BT_CONNECTED, CS_NOUN_PRESET_PREVIOUS, CS_NOUN_AUTOMATION_ARM],
                       [107, 108, 109, 110])
        let tags = (0..<CS_MAX_MACROS).flatMap { [CS_LAST_SLOT_AUTO_FLAG | UInt8($0), CS_LAST_SLOT_MACRO_FLAG | UInt8($0)] }
        XCTAssertEqual(Set(tags).count, 2 * CS_MAX_MACROS)
        XCTAssertFalse(tags.contains(CS_LAST_SLOT_SAVE))
    }

    // MARK: Editing

    func testFirstEventBringsItsDefaultsAndTheLastTakesThemAway() {
        var t = CsAutoTrigger()
        t.add(.events, dts)
        XCTAssertEqual(t.flags, CS_AUTO_FLAG_ENABLED | CS_AUTO_FLAG_FIRE_AT_BOOT)
        XCTAssertEqual(t.holdOff, CS_AUTO_HOLD_OFF_DEFAULT)
        t.setFlag(CS_AUTO_FLAG_FIRE_AT_BOOT, false)
        t.add(.events, quiet)
        XCTAssertEqual(t.flags, CS_AUTO_FLAG_ENABLED, "a second event leaves the settings alone")
        t.setFlag(CS_AUTO_FLAG_ALL_EVENTS, true)
        t.releaseSeconds = 5
        t.remove(.events, 0)
        XCTAssertEqual(t.events, [quiet, CsAutoTerm(), CsAutoTerm()], "the gap closes")
        XCTAssertEqual(t.flags, CS_AUTO_FLAG_ENABLED)
        t.remove(.events, 0)
        XCTAssertFalse(t.isConfigured, "an emptied trigger is the all-zero record")
    }

    func testConditionsWithNoEventsGateManualRuns() {
        var t = CsAutoTrigger()
        t.add(.conditions, dts)
        XCTAssertEqual(t.flags, CS_AUTO_FLAG_GATE_MANUAL)
        XCTAssertFalse(t.conditionsUnused)
        t.setFlag(CS_AUTO_FLAG_GATE_MANUAL, false)
        XCTAssertTrue(t.conditionsUnused)
        t.add(.events, quiet)
        XCTAssertFalse(t.conditionsUnused)
        t.remove(.conditions, 0)
        XCTAssertEqual(t.conditionCount, 0)
        XCTAssertEqual(t.flags & CS_AUTO_FLAG_GATE_MANUAL, 0)
    }

    func testOnlyThreeOfEach() {
        var t = CsAutoTrigger()
        for _ in 0..<5 { t.add(.events, dts); t.add(.conditions, dts) }
        XCTAssertEqual(t.eventCount, 3)
        XCTAssertEqual(t.conditionCount, 3)
        XCTAssertEqual(t.toData().count, 54)
    }

    /// The firmware refuses "every channel" on a term with only one.
    func testRequireAllGoesWithTheSecondChannel() {
        var one = quiet
        one.targets = 1
        var t = CsAutoTrigger()
        t.add(.events, one)
        XCTAssertEqual(t.events[0].flags, 0)
        t.setTerm(.events, 0, quiet)
        XCTAssertEqual(t.events[0].flags, CS_FLAG_REQUIRE_ALL)
    }

    func testBoolStateReadsBothComparisons() {
        func term(_ op: UInt8, _ v: Int16) -> CsAutoTerm { CsAutoTerm(noun: 1, op: op, value: v) }
        XCTAssertTrue(term(CS_AUTO_OP_EQ, 1).boolState)
        XCTAssertFalse(term(CS_AUTO_OP_EQ, 0).boolState)
        XCTAssertFalse(term(CS_AUTO_OP_NE, 1).boolState)
        XCTAssertTrue(term(CS_AUTO_OP_NE, 0).boolState)
    }

    /// Raw 0 means the default, so no other entry may land on it.
    func testReleaseDefault() {
        var t = CsAutoTrigger()
        XCTAssertEqual(t.releaseSeconds, 2)
        t.releaseSeconds = 0
        XCTAssertEqual(t.release, 1)
        t.releaseSeconds = 3.5
        XCTAssertEqual(t.release, 350)
        t.releaseSeconds = 2
        XCTAssertEqual(t.release, 0)
    }

    // MARK: Functions

    static var v28Radio: [CsNounDesc] {
        ControlSurfaceCatalogTests.v26Radio + [
            CsNounDesc(kind: CS_KIND_ENUM, enumCount: 4, actions: CS_ACT_BIT(CS_ACT_IND_EQUALS)),
            CsNounDesc(kind: CS_KIND_BOOL, actions: CS_ACT_BIT(CS_ACT_IND_EQUALS)),
            CsNounDesc(kind: CS_KIND_BOOL, actions: CS_ACT_BIT(CS_ACT_TRIGGER)),
            CsNounDesc(kind: CS_KIND_BOOL, actions: ControlSurfaceCatalogTests.storedBool),
        ]
    }

    func testEveryNewNounIsNamedAndGroupedOnce() {
        for n in 107...110 {
            XCTAssertFalse(CsCatalog.nounName(n, indicator: true).hasPrefix("Parameter"))
            XCTAssertEqual(CsCatalog.categories.filter { $0.nouns.contains(n) }.count, 1, "noun \(n)")
        }
    }

    func testTermNounsHaveAReadableValue() {
        let nouns = CsCatalog.automationNouns(Self.v28Radio)
        for n in [CS_NOUN_SPDIF_FORMAT, CS_NOUN_BT_CONNECTED, CS_NOUN_AUTOMATION_ARM, CS_NOUN_USER_MUTE,
                  CS_NOUN_LEVEL, CS_NOUN_INPUT_SOURCE, CS_NOUN_PRESET] {
            XCTAssertTrue(nouns.contains(n), "noun \(n)")
        }
        for n in [CS_NOUN_MACRO, CS_NOUN_PRESET_PREVIOUS, CS_NOUN_PRESET_RELOAD, CS_NOUN_BT_PLAY,
                  CS_NOUN_BT_TITLE, CS_NOUN_PAGE_VALUE] {
            XCTAssertFalse(nouns.contains(n), "noun \(n)")
        }
        let groups = CsCatalog.automationGroups(of: nouns)
        XCTAssertEqual(groups.first?.cat.name, "Status")
        XCTAssertEqual(groups.flatMap(\.nouns).sorted(), nouns, "every one offered, once")
    }

    // MARK: Applying

    private struct Bench {
        let device: AutomationFakeDevice
        let vm: DSPViewModel
        let macro: CsMacro
        let trigger: CsAutoTrigger
    }

    private func bench() -> Bench {
        let device = AutomationFakeDevice()
        var macro = CsMacro(name: "Movie", stepCount: 1)
        macro.steps[0] = CsMacroStep(noun: UInt8(CS_NOUN_PRESET), action: UInt8(CS_ACT_SET), value: 3)
        var trigger = CsAutoTrigger()
        trigger.add(.events, dts)
        device.store(macro, trigger)
        return Bench(device: device, vm: DSPViewModel(transport: device), macro: macro, trigger: trigger)
    }

    /// Runs off the main thread as the page does, and lets the read-backs land.
    private func apply(_ b: Bench, macro: CsMacro? = nil, trigger: CsAutoTrigger? = nil) -> UInt8 {
        var result: UInt8 = 0
        let done = expectation(description: "applied")
        DispatchQueue.global().async {
            result = b.vm.setCsAutomation(0, macro: macro ?? b.macro, trigger: trigger ?? b.trigger,
                                          liveMacro: b.macro)
            DispatchQueue.main.async { done.fulfill() }
        }
        wait(for: [done], timeout: 10)
        return result
    }

    private var editedMacro: CsMacro {
        var m = bench().macro
        m.steps[0].value = 5
        return m
    }

    func testATriggerEditAloneIsOneWrite() {
        let b = bench()
        var t = b.trigger
        t.holdOff = 100
        XCTAssertEqual(apply(b, trigger: t), PIN_CONFIG_SUCCESS)
        XCTAssertEqual(b.device.log, ["on"])
        XCTAssertEqual(b.vm.csAutoTriggers[0], t)
    }

    /// Events are off while the steps change, and back on after them even when unchanged.
    func testStepsChangeWithTheEventsOff() {
        let b = bench()
        XCTAssertEqual(apply(b, macro: editedMacro), PIN_CONFIG_SUCCESS)
        XCTAssertEqual(b.device.log, ["paused", "steps", "on"])
        XCTAssertEqual(b.vm.csMacros[0].steps[0].value, 5)
        XCTAssertEqual(b.vm.csAutoTriggers[0], b.trigger)
    }

    func testRefusedStepsLeaveTheEventsOff() {
        let b = bench()
        b.device.stepResult = CS_STATUS_INVALID_STEP
        XCTAssertEqual(apply(b, macro: editedMacro), CS_STATUS_INVALID_STEP)
        XCTAssertEqual(b.device.log, ["paused", "steps", "steps"], "the old steps were refused too")
        XCTAssertFalse(b.vm.csAutoTriggers[0].isEnabled)
        XCTAssertEqual(b.vm.csAutoTriggers[0].events, b.trigger.events)
    }

    func testARefusedEditPutsTheOldAutomationBack() {
        for blocked in [false, true] {
            let b = bench()
            b.device.newStepResult = CS_STATUS_INVALID_AUX
            b.device.blocksNewSteps = blocked
            XCTAssertEqual(apply(b, macro: editedMacro), blocked ? CS_STATUS_WIRED_ONLY : CS_STATUS_INVALID_AUX)
            XCTAssertEqual(b.device.trigger, b.trigger.toData())
            XCTAssertEqual(b.vm.csMacros[0], b.macro)
        }
    }

    /// Nothing meant for one device may reach the next.
    func testADeviceSwitchStopsTheApply() {
        let b = bench()
        b.device.onTrigger = { b.device.generation += 1 }
        XCTAssertEqual(apply(b, macro: editedMacro), 0xFF)
        XCTAssertEqual(b.device.log, ["paused"])
    }

    /// Restore: whichever half is refused, no event is left to start the other.
    func testRestoreLeavesNoEventsOnARefusedHalf() {
        for stepsRefused in [true, false] {
            let b = bench()
            if stepsRefused { b.device.stepResult = CS_STATUS_INVALID_AUX }
            else { b.device.enabledTriggerResult = CS_STATUS_INVALID_TRIGGER }
            var trigger = b.trigger
            trigger.holdOff = 100
            var refusals: [String] = []
            let done = expectation(description: "restored")
            DispatchQueue.global().async {
                b.vm.restoreCsAutomations(macros: [self.editedMacro], triggers: [trigger], over: [b.macro], [b.trigger],
                                          check: { if $0 != PIN_CONFIG_SUCCESS { refusals.append($1) } },
                                          skip: { refusals.append($0) })
                DispatchQueue.main.async { done.fulfill() }
            }
            wait(for: [done], timeout: 10)
            XCTAssertEqual(b.device.trigger, Data(count: 54))
            XCTAssertEqual(refusals.count, stepsRefused ? 2 : 1)
        }
    }

    func testRemovingClearsBothHalves() {
        let b = bench()
        XCTAssertEqual(apply(b, macro: CsMacro(), trigger: CsAutoTrigger()), PIN_CONFIG_SUCCESS)
        XCTAssertEqual(b.device.log, ["paused", "steps", "clear"])
        XCTAssertFalse(b.vm.csMacros[0].isConfigured)
        XCTAssertFalse(b.vm.csAutoTriggers[0].isConfigured)
    }

    /// One that stopped validating cannot be paused, and must still be removable.
    func testRemovingATriggerTheDeviceNoLongerAccepts() {
        for refusal in [CS_STATUS_INVALID_TRIGGER, CS_STATUS_INVALID_TARGET, CS_STATUS_INVALID_AUX, CS_STATUS_INVALID_VALUE] {
            let b = bench()
            b.device.triggerRefusal = refusal
            XCTAssertEqual(apply(b, macro: CsMacro(), trigger: CsAutoTrigger()), PIN_CONFIG_SUCCESS)
            XCTAssertFalse(b.vm.csAutoTriggers[0].isConfigured)
        }
    }

    /// The device's last result is still the pause's success, which must not be read as this one's.
    func testARefusedCommandIsNotReadAsTheLastSuccess() {
        let b = bench()
        XCTAssertEqual(apply(b, trigger: CsAutoTrigger()), PIN_CONFIG_SUCCESS)
        b.device.blocksEnabled = true
        XCTAssertEqual(apply(b), CS_STATUS_WIRED_ONLY)
    }

    func testArmAndGatedFire() {
        let b = bench()
        let done = expectation(description: "done")
        DispatchQueue.global().async {
            XCTAssertTrue(b.vm.setCsAutoArm(CS_AUTO_ARM_OFF))
            b.device.fireStatus = .vcState
            XCTAssertEqual(b.vm.csMacroFire(0), CS_STATUS_CONDITION_FALSE)
            b.device.fireStatus = .vcBlocked
            XCTAssertEqual(b.vm.csMacroFire(0), CS_STATUS_WIRED_ONLY)
            DispatchQueue.main.async { done.fulfill() }
        }
        wait(for: [done], timeout: 5)
        XCTAssertFalse(b.vm.csAutoStatus.isArmed)
    }
}
