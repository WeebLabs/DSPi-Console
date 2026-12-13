import SwiftUI
import XCTest
@testable import DSPi_Console

/// Dark renders of the status row and firmware panel for each link state, for
/// review by eye (see DarkSnapshot). Each fixture builds its own DeviceLinkStatus.
@MainActor
final class DeviceLinkSnapshotTests: XCTestCase {

    private static let serial = "0123456789ABCDEF"
    private static let host = "192.0.2.10"
    private static let rowSize = CGSize(width: 720, height: 44)

    private func viewModel(device: DSPiDevice, connected: Bool) -> DSPViewModel {
        let vm = DSPViewModel()
        // Let the transport's initial publishes land before the fixture overrides them.
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        vm.availableDevices = [device]
        vm.selectedDevice = device
        vm.isDeviceConnected = connected
        return vm
    }

    private var localDevice: DSPiDevice { DSPiDevice(serial: Self.serial, locationID: 0) }

    private func status(_ link: LinkDeviceLink?, viaHub: Bool = false,
                        liveness: WiFiLiveness = .idle,
                        problem: WiFiAccessProblem? = nil,
                        notice: LinkChangeNotice? = nil) -> DeviceLinkStatus {
        let s = DeviceLinkStatus()
        s.link = link
        s.viaHub = viaHub
        s.liveness = liveness
        s.accessProblem = problem
        s.notice = notice
        s.wifiHost = link == .wifi && !viaHub ? Self.host : nil
        return s
    }

    /// The main window's graph header, which is where the indicator ships.
    private func row(_ vm: DSPViewModel, _ link: DeviceLinkStatus) -> some View {
        HStack {
            Text("Filter Response").font(.headline)
            Spacer()
            ConnectionStatusIndicator(vm: vm, link: link)
        }
        .padding(.horizontal)
    }

    private func render(_ name: String, device: DSPiDevice? = nil, connected: Bool = true,
                        _ link: DeviceLinkStatus) {
        let vm = viewModel(device: device ?? localDevice, connected: connected)
        DarkSnapshot.write(row(vm, link), name: "link_\(name)", size: Self.rowSize)
    }

    func testUSBConnected() {
        render("usb", status(.usb))
    }

    func testWiFiJoined() {
        render("wifi_online", status(.wifi, liveness: .online))
    }

    func testWiFiDegraded() {
        render("wifi_degraded", status(.wifi, liveness: .degraded))
    }

    func testWiFiOffline() {
        render("wifi_offline", status(.wifi, liveness: .offline))
    }

    func testFailoverNotice() {
        render("failover_to_wifi", status(.wifi, liveness: .online, notice: .failedOverToWiFi))
    }

    func testBackOnUSBNotice() {
        render("back_on_usb", status(.usb, notice: .backOnUSB))
    }

    func testAccessTokenRejected() {
        render("token_rejected", connected: false,
               status(.wifi, liveness: .offline, problem: .tokenRejected))
    }

    func testWiFiControlOff() {
        render("control_off", connected: false,
               status(.wifi, liveness: .offline, problem: .controlDisabled))
    }

    // MARK: One network controller

    private func conflicted(_ problem: WiFiAccessProblem) -> DeviceLinkStatus {
        let s = status(nil)
        s.conflict = WiFiControlConflict(serial: Self.serial, problem: problem)
        s.takeControl = { _ in }
        return s
    }

    func testInUseByNamedHolder() {
        render("in_use", connected: false, conflicted(.inUse(holder: "Studio MacBook Pro")))
    }

    func testInUseByAnonymousHolder() {
        render("in_use_anonymous", connected: false, conflicted(.inUse(holder: nil)))
    }

    func testControlTaken() {
        render("control_taken", connected: false, conflicted(.controlTaken(by: "Studio MacBook Pro")))
    }

    func testControlTakenByAnonymousHolder() {
        render("control_taken_anonymous", connected: false, conflicted(.controlTaken(by: nil)))
    }

    /// A long holder name: 24 UTF-8 bytes is the firmware's limit.
    func testInUseLongName() {
        render("in_use_long_name", connected: false, conflicted(.inUse(holder: "Mixing Room Mac Studio 2")))
    }

    func testInUseDeviceEntry() {
        var device = localDevice
        device.link = .wifi
        device.inUseBy = WiFiHolder(clientID: Data([1, 2, 3, 4, 5, 6, 7, 8]), name: "Studio MacBook Pro")
        XCTAssertEqual(DevicePickerButton.inUseLine(device), "In use by Studio MacBook Pro")
        device.inUseBy = WiFiHolder(clientID: Data(count: 8), name: "")
        XCTAssertEqual(DevicePickerButton.inUseLine(device), "In use by another controller")
        XCTAssertNil(DevicePickerButton.inUseLine(localDevice))
    }

    func testConflictMessagesNameTheDevice() {
        let taken = WiFiControlConflict(serial: Self.serial, problem: .controlTaken(by: "Studio Mac"))
        XCTAssertEqual(taken.message(deviceName: "Living Room"), "Disconnected from Living Room because Studio Mac took control.")
        XCTAssertEqual(taken.message(deviceName: nil), "Disconnected because Studio Mac took control of this DSPi.")
        let inUse = WiFiControlConflict(serial: Self.serial, problem: .inUse(holder: nil))
        XCTAssertEqual(inUse.message(deviceName: "Living Room"), "Living Room is in use by another controller.")
        XCTAssertEqual(inUse.message(deviceName: " "), "This DSPi is in use by another controller.")
        XCTAssertEqual(inUse.takeControlHelp, "Disconnects the other controller and controls this DSPi from this Mac.")
    }

    func testHubWhoseLinkIsWiFi() {
        let device = DSPiDevice(serial: Self.serial, locationID: 0,
                                hub: RemoteHubRef(hubID: "hub-1", hubName: "Kitchen", handle: 1),
                                remoteName: "Living Room DSPi")
        render("hub_wifi", device: device, status(.wifi, viaHub: true))
    }

    func testFirmwarePanelDisabledOverWiFi() {
        let vm = viewModel(device: localDevice, connected: true)
        let installer = FirmwareInstaller(locator: FakeBootloaderLocator(boards: []),
                                          verifier: ViewModelFirmwareVerifier(vm: vm))
        let view = FirmwareUpdateView(vm: vm, installer: installer,
                                      link: status(.wifi, liveness: .online))
        DarkSnapshot.write(view, name: "link_firmware_wifi", size: CGSize(width: 460, height: 470))
    }

    // MARK: Bluetooth

    func testBluetoothOnline() {
        render("ble_online", status(.ble, liveness: .online))
    }

    func testBluetoothDegraded() {
        render("ble_degraded", status(.ble, liveness: .degraded))
    }

    func testBluetoothOffline() {
        render("ble_offline", status(.ble, liveness: .offline))
    }

    func testFailoverToBluetoothNotices() {
        render("failover_usb_to_ble", status(.ble, liveness: .online, notice: .usbToBluetooth))
        render("failover_wifi_to_ble", status(.ble, liveness: .online, notice: .wifiToBluetooth))
        render("back_on_wifi", status(.wifi, liveness: .online, notice: .backOnWiFi))
    }

    func testBluetoothIsWiredOnlyUnavailableLikeWiFi() {
        let s = status(.ble, liveness: .online)
        XCTAssertTrue(s.isWiredOnlyUnavailable)
        XCTAssertFalse(s.firmwareInstallAvailable)
        XCTAssertTrue(s.isSlowTelemetry)
        XCTAssertFalse(status(.wifi, liveness: .online).isSlowTelemetry)
    }

    func testFirmwarePanelDisabledOverBluetooth() {
        let vm = viewModel(device: localDevice, connected: true)
        let installer = FirmwareInstaller(locator: FakeBootloaderLocator(boards: []),
                                          verifier: ViewModelFirmwareVerifier(vm: vm))
        let view = FirmwareUpdateView(vm: vm, installer: installer, link: status(.ble, liveness: .online))
        DarkSnapshot.write(view, name: "link_firmware_ble", size: CGSize(width: 460, height: 470))
    }
}
