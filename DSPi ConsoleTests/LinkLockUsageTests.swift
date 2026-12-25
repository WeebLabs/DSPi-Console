//
//  LinkLockUsageTests.swift
//  DSPi ConsoleTests
//
//  The Console flows that take the DSPi Link device lock (spec 7.7), driven
//  through a view model bound to a HubTransport over a fake device: each flow
//  holds the lock while it talks to the device, releases it on every exit,
//  shuts a second session out meanwhile, and touches nothing when it cannot
//  get the lock.  Also the transport lock pair on its own.
//

import XCTest
@testable import DSPi_Console

final class LinkLockUsageTests: XCTestCase {

    private struct Rig {
        let hub: LinkHub
        let device: LinkFakeDevice
        let transport: HubTransport
        let vm: DSPViewModel
        let remote: LinkHubSession
    }

    private func makeRig() -> Rig {
        let usb = USBDevice(startMonitoring: false)
        let auth = LinkAuthStore(storeURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("lock-\(UUID().uuidString).json"))
        let hub = LinkHub(usb: usb, policy: LinkPolicy.bundled ?? .empty, auth: auth)
        let device = LinkFakeDevice()
        device.responsePayload = Data([0])
        hub.attachDevice(device)
        let transport = HubTransport(hub: hub, usb: usb)
        let vm = DSPViewModel(transport: transport)
        let remote = hub.openSession(role: .control)
        settle()
        return Rig(hub: hub, device: device, transport: transport, vm: vm, remote: remote)
    }

    private func settle(_ seconds: TimeInterval = 0.3) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func holder(_ rig: Rig) -> LinkSessionID? {
        rig.hub.registry.device(handle: rig.hub.currentHandle)?.lockedBy
    }

    /// A master-volume SET from the remote session, answered synchronously
    /// when refused.  Safe to call from inside the fake device's responder.
    /// A ROUTE.MASTER_VOLUME SET from the remote admin session; only the lock
    /// decides its answer here.
    private func probe(_ rig: Rig) -> LinkStatus {
        let req = LinkCmdRequest(tag: 1, handle: rig.hub.currentHandle, direction: .set,
                                 bRequest: VC.ROUTE.MASTER_VOLUME.number, wValue: 0, wIndex: VC.ROUTE.MASTER_VOLUME.usbIndex, payload: Data([0, 0, 0, 0]))
        let sem = DispatchSemaphore(value: 0)
        let box = StatusBox()
        rig.hub.submit(req, from: rig.remote.id) { box.set($0.status); sem.signal() }
        _ = sem.wait(timeout: .now() + 2)
        return box.get() ?? .timeout
    }

    private final class StatusBox {
        private var value: LinkStatus?
        private let lock = NSLock()
        func set(_ v: LinkStatus) { lock.lock(); value = v; lock.unlock() }
        func get() -> LinkStatus? { lock.lock(); defer { lock.unlock() }; return value }
    }

    /// Records, for each command with `code`, who held the lock and what a
    /// second session got, then answers with `answer`.
    private final class Recorder {
        private let lock = NSLock()
        private var holders: [LinkSessionID?] = []
        private var probes: [LinkStatus] = []
        func record(_ h: LinkSessionID?, _ p: LinkStatus) {
            lock.lock(); holders.append(h); probes.append(p); lock.unlock()
        }
        var seenHolders: [LinkSessionID?] { lock.lock(); defer { lock.unlock() }; return holders }
        var seenProbes: [LinkStatus] { lock.lock(); defer { lock.unlock() }; return probes }
    }

    private func instrument(_ rig: Rig, code: VendorCommand,
                            answer: @escaping (LinkCmdRequest) -> LinkCmdResponse) -> Recorder {
        let rec = Recorder()
        rig.device.responder = { [unowned self] req in
            // Writes only: ROUTE.PREAMP shares its ID with its GET, which
            // 1.1.6 kept on a separate opcode.
            if req.commandID == code.id, req.direction == .set { rec.record(self.holder(rig), self.probe(rig)) }
            return answer(req)
        }
        return rec
    }

    private func ok(_ req: LinkCmdRequest, _ payload: Data = Data([0])) -> LinkCmdResponse {
        LinkCmdResponse(tag: req.tag, status: .ok, payload: req.direction == .get ? payload : Data())
    }

    private func offMain<T>(_ body: @escaping () -> T) -> T {
        let e = expectation(description: "off main")
        var out: T?
        DispatchQueue.global().async { out = body(); e.fulfill() }
        wait(for: [e], timeout: 10)
        return out!
    }

    private func executed(_ rig: Rig, _ code: VendorCommand) -> Int {
        rig.device.executed.filter { $0.commandID == code.id && $0.direction == .set }.count
    }

    // MARK: Transport lock pair

    func testHubTransportLockShutsOutOtherSessions() {
        let rig = makeRig()
        XCTAssertTrue(rig.transport.acquireDeviceLock(reason: "test", timeout: 5))
        XCTAssertEqual(holder(rig), LinkHub.localSessionID)
        XCTAssertEqual(probe(rig), .locked)
        rig.transport.releaseDeviceLock()
        XCTAssertNil(holder(rig))
        XCTAssertEqual(probe(rig), .ok)
    }

    func testHubTransportRefusedWhileAnotherSessionHoldsTheLock() {
        let rig = makeRig()
        XCTAssertTrue(rig.hub.acquireLock(session: rig.remote.id, timeout: 5))
        XCTAssertFalse(rig.transport.acquireDeviceLock(reason: "test", timeout: 5))
        XCTAssertEqual(holder(rig), rig.remote.id, "a refused acquire leaves the holder alone")
    }

    func testWithDeviceLockReleasesWhenTheBodyThrows() {
        struct Boom: Error {}
        let rig = makeRig()
        XCTAssertThrowsError(try rig.transport.withDeviceLock(reason: "test", timeout: 5) { () throws -> Int in
            XCTAssertEqual(self.holder(rig), LinkHub.localSessionID)
            throw Boom()
        })
        XCTAssertNil(holder(rig))
    }

    func testUSBDeviceLockIsANoOp() {
        let usb = USBDevice(startMonitoring: false)
        XCTAssertTrue(usb.acquireDeviceLock(reason: "test", timeout: 5))
        usb.releaseDeviceLock()
    }

    func testLockedStatusHasTheSharedMessage() {
        XCTAssertEqual(LinkStatus.locked.userMessage, "Another console is applying changes")
        XCTAssertNil(LinkStatus.error.userMessage)
    }

    // MARK: Preset save and copy

    func testSavePresetHoldsTheLockAndReleasesIt() {
        let rig = makeRig()
        let rec = instrument(rig, code: VC.STORE.PRESET_SAVE) { self.ok($0) }
        let status = offMain { rig.vm.savePreset(slot: 2) }
        XCTAssertEqual(status, PRESET_OK)
        XCTAssertEqual(rec.seenHolders, [LinkHub.localSessionID])
        XCTAssertEqual(rec.seenProbes, [.locked])
        XCTAssertNil(holder(rig))
    }

    func testSavePresetReleasesWhenTheDeviceFails() {
        let rig = makeRig()
        let rec = instrument(rig, code: VC.STORE.PRESET_SAVE) {
            LinkCmdResponse(tag: $0.tag, status: .error)
        }
        let status = offMain { rig.vm.savePreset(slot: 2) }
        XCTAssertEqual(status, 0xFF)
        XCTAssertEqual(rec.seenHolders, [LinkHub.localSessionID])
        XCTAssertNil(holder(rig))
    }

    func testSavePresetDoesNotTouchTheDeviceWhenLocked() {
        let rig = makeRig()
        XCTAssertTrue(rig.hub.acquireLock(session: rig.remote.id, timeout: 5))
        let status = offMain { rig.vm.savePreset(slot: 2) }
        XCTAssertEqual(status, PRESET_STATUS_LOCKED)
        XCTAssertEqual(executed(rig, VC.STORE.PRESET_SAVE), 0)
        XCTAssertEqual(presetFailureText(status), DeviceLock.lockedMessage)
        XCTAssertEqual(holder(rig), rig.remote.id)
    }

    /// A device whose presets each bring back their own input and volumes, all
    /// different from what it uses at the start.
    private final class PresetDevice {
        private let lock = NSLock()
        private var active: UInt8, input: UInt8 = 1, saves: UInt8 = 7, muted: UInt8 = 0
        private var user = Data([0, 0, 0xF0, 0xC1]), master = Data([0, 0, 0xA0, 0xC0])
        /// The state-changing commands in the order they arrived.
        private var log: [String] = []
        private let occupied: UInt8
        /// Automations may start by themselves.
        private var armed: UInt8

        init(active: UInt8, occupied: UInt8 = 0, armed: Bool = false) {
            self.active = active; self.occupied = occupied; self.armed = armed ? 1 : 0
        }

        var writes: [String] { lock.lock(); defer { lock.unlock() }; return log }
        /// Active preset, input, volumes and mute in use.
        var state: String {
            lock.lock(); defer { lock.unlock() }
            return "\(active) \(input) \([UInt8](user)) \([UInt8](master)) \(muted)"
        }

        func answer(_ req: LinkCmdRequest) -> LinkCmdResponse {
            lock.lock(); defer { lock.unlock() }
            let set = req.direction == .set
            var reply = Data([0])
            switch req.commandID {
            case VC.STORE.PRESET_SAVE.id:
                active = UInt8(req.wValue); saves += 1; log.append("save \(req.wValue)")
            case VC.STORE.PRESET_LOAD.id:
                active = UInt8(req.wValue); input = 2; user = Data(count: 4); master = Data(count: 4)
                log.append("load \(req.wValue)")
            case VC.STORE.PRESET_NAME.id where set:
                log.append("name \(req.wValue) \(DSPViewModel.decodeStoredName(req.payload))")
            case VC.STORE.SAVE_HOLD.id:
                if req.payload.first != 1 { log.append("hold \(req.payload.first ?? 9)") }
            case VC.STORE.PRESET_ACTIVE.id: reply = Data([active])
            case VC.STORE.DIRECTORY.id:     reply = Data([occupied, 0, 0, 0, active])
            case VC.STORE.SAVE_STATE.id:
                reply = Data(count: Int(DeviceSaveState.replyLength)); reply[4] = saves
            case VC.INPUT.SOURCE.id:
                if set { input = req.payload.first ?? 0; log.append("input") }
                reply = Data([input])
            case VC.ROUTE.USER_VOLUME.id:
                if set { user = req.payload; log.append("volume") }
                reply = user
            case VC.ROUTE.MASTER_VOLUME.id:
                if set { master = req.payload; log.append("master") }
                reply = master
            case VC.ROUTE.USER_MUTE.id:
                if set { muted = req.payload.first ?? 0; log.append(muted == 1 ? "mute" : "unmute") }
                reply = Data([muted])
            case VC.CS.AUTO_ARM.id:
                if set { armed = req.payload.first == 0 ? 0 : 1; log.append(armed == 1 ? "arm" : "disarm") }
                reply = Data([armed])
            default: break
            }
            return LinkCmdResponse(tag: req.tag, status: .ok, payload: set ? Data() : reply)
        }
    }

    func testCopyPresetSavesOnlyTheDestinationAndPutsEverythingElseBack() {
        let rig = makeRig()
        let device = PresetDevice(active: 1)
        let before = device.state
        let rec = instrument(rig, code: VC.STORE.PRESET_SAVE, answer: device.answer)
        XCTAssertEqual(offMain { rig.vm.copyPreset(from: 1, to: 4) }, PRESET_OK)
        XCTAssertEqual(rec.seenHolders, [LinkHub.localSessionID])
        XCTAssertEqual(rec.seenProbes, [.locked])
        // The probe is another session's refused write, so it is not in the log.
        XCTAssertEqual(device.writes, ["save 4", "mute", "load 1", "volume", "master", "input", "unmute"])
        XCTAssertEqual(device.state, before)
        settle(0.1)
        XCTAssertEqual(rig.vm.activePresetSlot, 1)
        XCTAssertNil(holder(rig))
    }

    /// "When Mute goes on, switch the amplifier off" must not run because a
    /// copy or a backup mutes the outputs.
    func testAutomationsArePausedAroundTheMute() {
        let rig = makeRig()
        let device = PresetDevice(active: 1, armed: true)
        _ = instrument(rig, code: VC.STORE.PRESET_SAVE, answer: device.answer)
        XCTAssertEqual(offMain { rig.vm.copyPreset(from: 1, to: 4) }, PRESET_OK)
        XCTAssertEqual(device.writes,
                       ["save 4", "disarm", "mute", "load 1", "volume", "master", "input", "unmute", "arm"])
    }

    func testBackupPutsTheInputAndVolumesBackBeforeTheDeviceSaves() {
        let rig = makeRig()
        let device = PresetDevice(active: 1, occupied: 0b0110)
        let before = device.state
        rig.device.responder = device.answer
        let done = expectation(description: "backup")
        DeviceBackupCapture.run(vm: rig.vm, progress: { _, _ in }) {
            if case .success(let backup) = $0 { XCTAssertEqual(backup.presets.map(\.slot), [1, 2]) } else { XCTFail("\($0)") }
            done.fulfill()
        }
        wait(for: [done], timeout: 60)
        XCTAssertEqual(device.writes, ["mute", "load 2", "load 1", "volume", "master", "input", "unmute", "hold 0"])
        XCTAssertEqual(device.state, before)
        XCTAssertNil(holder(rig))
    }

    func testRestoreNamesAPresetBeforeSavingIt() {
        let rig = makeRig()
        let device = PresetDevice(active: 1)
        rig.device.responder = device.answer
        var backup = DeviceBackup()
        backup.presets = [.init(slot: 3, name: "Café", document: PresetDocument())]
        let done = expectation(description: "restore")
        let engine = DeviceRestoreEngine(backup: backup, vm: rig.vm) { _, _ in }
        engine.run { XCTAssertEqual($0.presetsRestored.count, 1); done.fulfill() }
        wait(for: [done], timeout: 60)
        let order = device.writes.filter { $0.hasPrefix("name") || $0.hasPrefix("save") || $0.hasPrefix("hold") }
        XCTAssertEqual(order, ["name 3 Café", "save 3", "hold 0"])
        XCTAssertNil(holder(rig))
    }

    func testStoredNamesAreUTF8() {
        for name in ["", "Living Room", "Café Müller", String(repeating: "é", count: 16)] {
            var data = Data(name.utf8)
            data.append(Data(count: 32 - data.count))
            XCTAssertEqual(DSPViewModel.decodeStoredName(data), name)
            XCTAssertEqual(DSPViewModel.decodeStoredName((Data([1, 2]) + data).dropFirst(2)), name, "a slice")
        }
        XCTAssertTrue(DSPViewModel.decodeStoredName(Data([0x43, 0x61, 0xC3])).hasPrefix("Ca"))
    }

    func testCopyPresetReleasesWhenTheFirstSaveFails() {
        let rig = makeRig()
        // A refused save: the result code maps back to the old status byte
        // (VC_ERR_ADDRESS is PRESET_ERR_INVALID_SLOT).
        let rec = instrument(rig, code: VC.STORE.PRESET_SAVE) { LinkCmdResponse(tag: $0.tag, status: .vcAddress) }
        let status = offMain { rig.vm.copyPreset(from: 1, to: 4) }
        XCTAssertEqual(status, PRESET_ERR_INVALID_SLOT)
        XCTAssertEqual(rec.seenHolders.count, 1)
        XCTAssertNil(holder(rig))
    }

    /// Accepts a save, runs it two readings later, and ends it with `result`.
    private func savingDevice(result: UInt8 = 0) -> (LinkCmdRequest) -> LinkCmdResponse {
        let lock = NSLock()
        var saves: UInt8 = 7, pending = false, readings = 0, last: UInt8 = 0
        return { [unowned self] req in
            lock.lock(); defer { lock.unlock() }
            if req.commandID == VC.STORE.PRESET_SAVE.id { pending = true; readings = 0 }
            guard req.commandID == VC.STORE.SAVE_STATE.id else { return self.ok(req) }
            readings += 1
            // The list is stored first, so the count moves even when the sound then fails.
            if pending, readings > 2 { pending = false; saves += 1; last = result }
            var reply = Data(count: Int(DeviceSaveState.replyLength))
            reply[2] = last; reply[4] = saves; reply[8] = pending ? 0x02 : 0
            return self.ok(req, reply)
        }
    }

    func testSavePresetWaitsForTheDeviceAndReportsItsResult() {
        for result in [PRESET_OK, PRESET_ERR_FLASH_WRITE] {
            let rig = makeRig()
            rig.device.responder = savingDevice(result: result)
            XCTAssertEqual(offMain { rig.vm.savePreset(slot: 2) }, result)
            settle(0.1)
            XCTAssertEqual(rig.vm.isPresetOccupied(2), result == PRESET_OK)
            XCTAssertNil(holder(rig))
        }
    }

    // MARK: Preset undo

    func testUndoRunsOnlyWhileTheDeviceStillOffersTheSameOne() {
        let asked = PresetUndo(kind: .save, slot: 3)
        for (offered, expected) in [(asked, DSPViewModel.PresetUndoResult.done), (PresetUndo(kind: .clear, slot: 5), .superseded)] {
            let rig = makeRig()
            let undone = StatusBox()
            let rec = instrument(rig, code: VC.STORE.PRESET_UNDO) { [unowned self] req in
                guard req.commandID == VC.STORE.PRESET_UNDO.id else { return self.ok(req) }
                if req.direction == .set { undone.set(.ok) }
                return self.ok(req, undone.get() == nil ? Data([offered.kind.rawValue, UInt8(offered.slot)]) : Data([0, 0]))
            }
            XCTAssertEqual(offMain { rig.vm.undoPreset(asked) }, expected)
            XCTAssertEqual(rec.seenHolders, expected == .done ? [LinkHub.localSessionID] : [])
            XCTAssertNil(holder(rig))
        }
    }

    // MARK: Save hold

    /// The device answers each hold with "nothing pending", as after a save.
    func testSaveHoldTakesSavesAndReportsStored() {
        let rig = makeRig()
        rig.device.responsePayload = Data(count: Int(DeviceSaveState.replyLength))
        let stored = offMain { () -> Bool in
            guard let hold = try? DeviceSaveHold(rig.transport) else { return false }
            return hold.save()
        }
        XCTAssertTrue(stored)
        XCTAssertEqual(executed(rig, VC.STORE.SAVE_HOLD), 2)
    }

    func testSaveHoldRefusedByTheDeviceIsNoHold() {
        let rig = makeRig()
        _ = instrument(rig, code: VC.STORE.SAVE_HOLD) { LinkCmdResponse(tag: $0.tag, status: .error) }
        XCTAssertNil(offMain { try? DeviceSaveHold(rig.transport) })
    }

    // MARK: IR learn

    private static let irLearnCommands: Set<UInt16> =
        [VC.CS.IR_LEARN_ARM.id, VC.CS.IR_LEARN_CANCEL.id, VC.CS.IR_LEARN_STATUS.id]

    private func learnAnswer(state: UInt8) -> (LinkCmdRequest) -> LinkCmdResponse {
        { req in
            if req.commandID == VC.CS.IR_LEARN_STATUS.id {
                return self.ok(req, Data([state, 1, 0, 0, 0x78, 0x56, 0x34, 0x12]))
            }
            return self.ok(req)
        }
    }

    private func executedIrLearn(_ rig: Rig) -> Int {
        rig.device.executedCodes.filter { Self.irLearnCommands.contains($0) }.count
    }

    func testIrLearnHoldsTheLockFromArmUntilTheResult() {
        let rig = makeRig()
        rig.device.responder = learnAnswer(state: CS_IR_LEARN_STATE_ARMED)
        XCTAssertEqual(offMain { rig.vm.csIrLearnArm() }, .armed)
        XCTAssertEqual(holder(rig), LinkHub.localSessionID)
        XCTAssertEqual(probe(rig), .locked, "another session is shut out for the learn window")

        _ = offMain { rig.vm.csIrLearnRead() }
        XCTAssertEqual(holder(rig), LinkHub.localSessionID, "still armed, still held")

        rig.device.responder = learnAnswer(state: CS_IR_LEARN_STATE_DONE)
        let result = offMain { rig.vm.csIrLearnRead() }
        XCTAssertEqual(result?.state, CS_IR_LEARN_STATE_DONE)
        XCTAssertNil(holder(rig), "the result ends the learn")
    }

    func testIrLearnReleasesOnTimeoutResult() {
        let rig = makeRig()
        rig.device.responder = learnAnswer(state: CS_IR_LEARN_STATE_TIMEOUT)
        XCTAssertEqual(offMain { rig.vm.csIrLearnArm() }, .armed)
        _ = offMain { rig.vm.csIrLearnRead() }
        XCTAssertNil(holder(rig))
    }

    func testIrLearnReleasesOnCancel() {
        let rig = makeRig()
        rig.device.responder = learnAnswer(state: CS_IR_LEARN_STATE_ARMED)
        XCTAssertEqual(offMain { rig.vm.csIrLearnArm() }, .armed)
        offMain { rig.vm.csIrLearnCancel() }
        XCTAssertNil(holder(rig))
    }

    func testIrLearnArmStallReleasesAndReportsNoReceiver() {
        let rig = makeRig()
        rig.device.responder = { req in
            req.commandID == VC.CS.IR_LEARN_ARM.id ? LinkCmdResponse(tag: req.tag, status: .error) : self.ok(req)
        }
        XCTAssertEqual(offMain { rig.vm.csIrLearnArm() }, .noReceiver)
        XCTAssertNil(holder(rig))
    }

    func testIrLearnEndIsIdempotent() {
        let rig = makeRig()
        rig.device.responder = learnAnswer(state: CS_IR_LEARN_STATE_ARMED)
        XCTAssertEqual(offMain { rig.vm.csIrLearnArm() }, .armed)
        rig.vm.csIrLearnEnd()
        XCTAssertNil(holder(rig))
        // A later flow's lock must survive a stray second end.
        XCTAssertTrue(rig.transport.acquireDeviceLock(reason: "later", timeout: 5))
        rig.vm.csIrLearnEnd()
        XCTAssertEqual(holder(rig), LinkHub.localSessionID)
        rig.transport.releaseDeviceLock()
    }

    func testIrLearnArmRefusedWhenLocked() {
        let rig = makeRig()
        XCTAssertTrue(rig.hub.acquireLock(session: rig.remote.id, timeout: 5))
        XCTAssertEqual(offMain { rig.vm.csIrLearnArm() }, .locked)
        XCTAssertEqual(executedIrLearn(rig), 0)
    }

    // MARK: Firmware install

    func testFirmwareInstallLocksBeforeTheRebootAndReleases() {
        let rig = makeRig()
        let rec = instrument(rig, code: VC.SYS.ENTER_BOOTLOADER) { self.ok($0) }
        let e = expectation(description: "rebooted")
        rig.vm.enterBootloaderForInstall { sent in XCTAssertTrue(sent); e.fulfill() }
        wait(for: [e], timeout: 5)
        XCTAssertEqual(rec.seenHolders, [LinkHub.localSessionID])
        XCTAssertEqual(rec.seenProbes, [.locked])
        XCTAssertEqual(holder(rig), LinkHub.localSessionID, "held until the install ends")
        rig.vm.releaseFirmwareInstallLock()
        XCTAssertNil(holder(rig))
    }

    func testFirmwareInstallRefusedWhenLockedSendsNoReboot() {
        let rig = makeRig()
        XCTAssertTrue(rig.hub.acquireLock(session: rig.remote.id, timeout: 5))
        let e = expectation(description: "refused")
        rig.vm.enterBootloaderForInstall { sent in XCTAssertFalse(sent); e.fulfill() }
        wait(for: [e], timeout: 5)
        XCTAssertEqual(executed(rig, VC.SYS.ENTER_BOOTLOADER), 0)
        rig.vm.releaseFirmwareInstallLock()
        XCTAssertEqual(holder(rig), rig.remote.id, "releasing a lock never taken leaves the holder alone")
    }

    func testInstallerAbandonReportsDeviceLocked() {
        let installer = FirmwareInstaller(locator: NoBoardLocator(), verifier: NeverVerifier())
        installer.installWhenReady()
        installer.abandon(.deviceLocked)
        XCTAssertEqual(installer.state, .failed(.deviceLocked))
        XCTAssertFalse(installer.isArmed)
        XCTAssertTrue(FirmwareInstallError.deviceLocked.message.hasPrefix(DeviceLock.lockedMessage))
    }

    // MARK: Configuration import

    private func applyDocument(_ rig: Rig) -> PresetApplyReport {
        let doc = PresetDocument.capture(from: rig.vm)
        let e = expectation(description: "applied")
        var report: PresetApplyReport?
        PresetDocumentApply.apply(doc, to: rig.vm, options: PresetApplyOptions()) {
            report = $0
            e.fulfill()
        }
        wait(for: [e], timeout: 20)
        return report!
    }

    func testConfigurationImportHoldsTheLockForTheWholeApply() {
        let rig = makeRig()
        let rec = instrument(rig, code: VC.ROUTE.PREAMP) { self.ok($0) }
        let report = applyDocument(rig)
        XCTAssertFalse(report.lockedOut)
        XCTAssertFalse(rec.seenHolders.isEmpty, "the apply wrote preamps")
        XCTAssertTrue(rec.seenHolders.allSatisfy { $0 == LinkHub.localSessionID })
        XCTAssertTrue(rec.seenProbes.allSatisfy { $0 == .locked })
        XCTAssertNil(holder(rig))
    }

    func testConfigurationImportReleasesWhenTheDeviceRefusesWrites() {
        let rig = makeRig()
        rig.device.responder = { req in
            req.direction == .set ? LinkCmdResponse(tag: req.tag, status: .error) : self.ok(req)
        }
        _ = applyDocument(rig)
        XCTAssertNil(holder(rig))
    }

    func testConfigurationImportRefusedWhenLockedSendsNothing() {
        let rig = makeRig()
        XCTAssertTrue(rig.hub.acquireLock(session: rig.remote.id, timeout: 5))
        let before = executed(rig, VC.ROUTE.PREAMP)
        let report = applyDocument(rig)
        XCTAssertTrue(report.lockedOut)
        XCTAssertEqual(executed(rig, VC.ROUTE.PREAMP), before)
        XCTAssertEqual(holder(rig), rig.remote.id)
    }

    // MARK: Network and composite transports

    private func boundNetwork(capabilities: [String]) -> (NetworkTransport, LinkClientFake) {
        let client = LinkClientFake()
        client.capabilities = capabilities
        let t = NetworkTransport(client: client, hubID: "hub-1", hubName: "Studio",
                                 tokens: LinkTokenStore(service: "test-\(UUID().uuidString)"),
                                 clientName: "Tester")
        t.bind(serial: "AAAA")
        client.setDevices([LinkDeviceInfo(handle: 3, serial: "AAAA", name: "Den", state: .online)])
        client.setState(.ready)
        return (t, client)
    }

    func testNetworkTransportLocksTheBoundHandle() {
        let (t, client) = boundNetwork(capabilities: ["cmd", "lock"])
        XCTAssertTrue(offMain { t.acquireDeviceLock(reason: "Saving preset", timeout: 90) })
        XCTAssertEqual(client.lockAcquires.count, 1)
        XCTAssertEqual(client.lockAcquires.first?.handle, 3)
        XCTAssertEqual(client.lockAcquires.first?.reason, "Saving preset")
        XCTAssertEqual(client.lockAcquires.first?.timeoutMs, 60_000, "capped at the hub's 60 s")
        t.releaseDeviceLock()
        XCTAssertEqual(client.lockReleases, [3])
    }

    /// A save to the active slot is the flash save of spec 7.7, which other
    /// consoles see as "Saving to flash"; any other slot is a preset save.
    func testPresetSaveNamesAFlashSaveByItsOwnReason() {
        XCTAssertEqual(DSPViewModel.presetSaveLockReason(slot: 3, activeSlot: 3), "Saving to flash")
        XCTAssertEqual(DSPViewModel.presetSaveLockReason(slot: 2, activeSlot: 3), "Saving preset")
        XCTAssertEqual(DSPViewModel.presetSaveLockReason(slot: 2, activeSlot: nil), "Saving preset")

        // The active slot is the one the caller read on the main thread; the
        // background save never reads the published property itself.
        let (t, client) = boundNetwork(capabilities: ["cmd", "lock"])
        client.responder = { LinkCmdResponse(tag: $0.tag, status: .ok, payload: $0.direction == .get ? Data([0]) : Data()) }
        let vm = DSPViewModel(transport: t)
        vm.activePresetSlot = 6
        _ = offMain { vm.savePreset(slot: 1, activeSlot: 1) }
        _ = offMain { vm.savePreset(slot: 4, activeSlot: 1) }
        _ = offMain { vm.savePreset(slot: 6) }
        XCTAssertEqual(client.lockAcquires.map { $0.reason }, ["Saving to flash", "Saving preset", "Saving preset"])
    }

    func testNetworkTransportRefusedLockFailsTheFlow() {
        let (t, client) = boundNetwork(capabilities: ["cmd", "lock"])
        client.lockResult = .failure(.rejected(code: LinkErrorCode.locked, message: nil))
        XCTAssertFalse(offMain { t.acquireDeviceLock(reason: "x", timeout: 5) })
    }

    func testNetworkTransportSkipsTheLockOnAHubWithoutIt() {
        let (t, client) = boundNetwork(capabilities: ["cmd"])
        XCTAssertTrue(offMain { t.acquireDeviceLock(reason: "x", timeout: 5) })
        t.releaseDeviceLock()
        XCTAssertTrue(client.lockAcquires.isEmpty)
        XCTAssertTrue(client.lockReleases.isEmpty)
    }

    func testCompositeTransportLocksTheActiveTransport() {
        let rig = makeRig()
        let composite = CompositeTransport(local: rig.transport,
                                           tokens: LinkTokenStore(service: "t-\(UUID())"),
                                           clientName: "T") { LinkClientFake() }
        XCTAssertTrue(composite.acquireDeviceLock(reason: "x", timeout: 5))
        XCTAssertEqual(holder(rig), LinkHub.localSessionID)
        composite.releaseDeviceLock()
        XCTAssertNil(holder(rig))
    }
}

private final class NoBoardLocator: BootloaderLocating {
    func currentBoards() -> [BootloaderBoard] { [] }
    var onChange: (([BootloaderBoard]) -> Void)?
    func start() {}
    func stop() {}
}

private struct NeverVerifier: FirmwareVerifying {
    func awaitDeviceVersion(timeout: TimeInterval) -> FirmwareVersion? { nil }
}
