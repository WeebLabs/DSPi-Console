import Combine
import SwiftUI
import XCTest
@testable import DSPi_Console

/// Dark renders of what shows the device's saving: the Settings foot, the
/// Global page, the main window's reminder, the limiter popover and what a
/// preset brings back.
@MainActor
final class SavingSnapshotTests: XCTestCase {
    private let names = { (o: Int) in ["Woofer L", "Woofer R", "Tweeter L", "Tweeter R"].indices.contains(o)
        ? ["Woofer L", "Woofer R", "Tweeter L", "Tweeter R"][o] : "Out \(o + 1)" }

    /// Answers STORE and ROUTE reads as a device in the given state.
    private func saving(_ flags: DeviceSaveState.Flags, _ seconds: UInt8 = 0,
                        temporary: Data = Data(count: 4)) -> DeviceSaving {
        let device = SavingFakeTransport(flags: flags, seconds: seconds, temporary: temporary)
        let s = DeviceSaving(transport: device)
        s.fetch()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        return s
    }

    private func bar(_ s: DeviceSaving, _ name: String, height: CGFloat = 44, undo: Bool = false) {
        let history = SettingsHistory.shared
        history.forget()
        if undo { history.willEditDevice() }
        defer { history.forget() }
        DarkSnapshot.write(DeviceSaveBar(saving: s, outputName: names), name: name,
                           size: CGSize(width: 450, height: height))
    }

    func testBarStates() {
        bar(saving([]), "save_bar_saved")
        bar(saving([.devicePending], 3), "save_bar_countdown", undo: true)
        bar(saving([.valuePending, .waitsForSilence], 0xFF), "save_bar_volume", undo: true)
        bar(saving([.devicePending, .waitsForSilence], 0xFF), "save_bar_silence", undo: true)
        bar(saving([.held, .devicePending]), "save_bar_held")
        bar(saving([.devicePending, .writeFailed]), "save_bar_failed", height: 60, undo: true)
        bar(saving([.temporary], temporary: Data([0x03, 0, 0, 0])), "save_bar_temporary", height: 90)
        bar(saving([.temporary, .devicePending, .waitsForSilence], 0xFF, temporary: Data([0xFF, 0, 1, 1])),
            "save_bar_temporary_automation", height: 90, undo: true)
        DarkSnapshot.write(DeviceSaveBar(saving: DeviceSaving(transport: SavingFakeTransport(flags: [])), outputName: names),
                           name: "save_bar_old_firmware", size: CGSize(width: 450, height: 44))
    }

    func testPresetWiringOnASettingsPage() {
        for (name, flags) in [("clean", DeviceSaveState.Flags.presetWiring), ("dirty", [.presetWiring, .soundChanged])] {
            DarkSnapshot.write(DeviceSaveBar(saving: saving(flags), outputName: names, wiringPreset: "Living Room"),
                               name: "save_bar_wiring_\(name)", size: CGSize(width: 450, height: 90))
        }
    }

    func testPresetOptions() {
        for (name, recall, dirty) in [("usual", PresetRecall.usual, false), ("own_wiring", .all, true)] {
            DarkSnapshot.write(PresetOptionsView(title: "Living Room", recall: recall, hasUnsavedChanges: dirty,
                                                 set: { _ in }, save: {}),
                               name: "preset_options_\(name)", size: CGSize(width: 320, height: dirty ? 290 : 230))
        }
    }

    func testGlobalPage() {
        DarkSnapshot.write(GlobalSettingsTab(saving: saving([])), name: "settings_global",
                           size: CGSize(width: 450, height: 900))
    }

    func testReminderStates() {
        for (name, s) in [("waits", saving([.devicePending, .waitsForSilence], 0xFF)),
                          ("temporary", saving([.temporary], temporary: Data([0x02, 0, 0, 0]))),
                          ("failed", saving([.devicePending, .writeFailed]))] {
            DarkSnapshot.write(DeviceSaveReminder(saving: s, outputName: names).padding(8),
                               name: "save_reminder_\(name)", size: CGSize(width: 180, height: 36))
            DarkSnapshot.write(DeviceSaveReminder(saving: s, outputName: names).detail,
                               name: "save_reminder_\(name)_detail", size: CGSize(width: 340, height: 120))
        }
    }

    func testLimiterPopoverWithATemporaryChange() {
        let vm = AppState.shared.viewModel
        let s = saving([.temporary], temporary: Data([0x01, 0, 0, 0]))
        DarkSnapshot.write(OutputLimiterSettings(vm: vm, limiter: vm.limiter, saving: s, output: 0),
                           name: "limiter_temporary", size: CGSize(width: 340, height: 420))
    }
}

/// Answers only the reads `DeviceSaving` makes.
final class SavingFakeTransport: DeviceTransport {
    private let flags: DeviceSaveState.Flags, seconds: UInt8, temporary: Data
    /// A device that counts down and then has saved.
    var savesAt: Date?
    init(flags: DeviceSaveState.Flags, seconds: UInt8 = 0, temporary: Data = Data(count: 4)) {
        self.flags = flags; self.seconds = seconds; self.temporary = temporary
    }

    func getControlResult(request: UInt8, value: UInt16, index: UInt16, length: UInt16) -> Result<Data, LinkStatus> {
        switch VendorCommand((index & 0xFF00) | UInt16(request)) {
        case VC.STORE.SAVE_STATE:
            if let savesAt {
                let left = max(0, savesAt.timeIntervalSinceNow)
                return .success(Data([left > 0 ? UInt8(flags.rawValue & 0xFF) : 0, 0, 0, UInt8(left.rounded(.up))]) + Data(count: 12))
            }
            return .success(Data([UInt8(flags.rawValue & 0xFF), UInt8(flags.rawValue >> 8), 0, seconds]) + Data(count: 12))
        case VC.STORE.SAVE_POLICY:     return .success(Data([0, 3]))
        case VC.STORE.TEMPORARY:       return .success(temporary)
        case VC.ROUTE.STARTUP_VOLUME:  return .success(StartupVolume().payload)
        default:                       return .failure(.vcBusy)
        }
    }

    var session: LinkSessionID = 1
    var generation: UInt64 = 1
    var isConnected: Bool = true
    var isConnectedPublisher: AnyPublisher<Bool, Never> { Just(true).eraseToAnyPublisher() }
    var availableDevices: [DSPiDevice] = []
    var availableDevicesPublisher: AnyPublisher<[DSPiDevice], Never> { Just([]).eraseToAnyPublisher() }
    var selectedDevice: DSPiDevice? = nil
    var selectedDevicePublisher: AnyPublisher<DSPiDevice?, Never> { Just(nil).eraseToAnyPublisher() }
    var errorMessage: String? = nil
    var errorMessagePublisher: AnyPublisher<String?, Never> { Just(nil).eraseToAnyPublisher() }
    var deviceProtocol: DeviceProtocolState { .unknown }
    var deviceProtocolPublisher: AnyPublisher<DeviceProtocolState, Never> { Just(.unknown).eraseToAnyPublisher() }
    func sendControlRequest(request: UInt8, value: UInt16, index: UInt16, data: Data) {}
    func sendControlResult(request: UInt8, value: UInt16, index: UInt16, data: Data,
                           completion: @escaping (LinkStatus) -> Void) { completion(.ok) }
    func selectDevice(_ device: DSPiDevice) {}
    func reconnect() {}
    func disconnect() {}
    func markDisconnected() {}
    func addNotificationObserver(_ handler: @escaping (LinkNotification) -> Void) -> AnyCancellable { AnyCancellable {} }
}
