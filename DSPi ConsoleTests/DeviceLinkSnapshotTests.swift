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
}
