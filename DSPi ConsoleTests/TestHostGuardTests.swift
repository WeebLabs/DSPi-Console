import XCTest
@testable import DSPi_Console

/// The test host must never open the bench board or reach the network unless
/// a run opts in with `defaults write -g DSPiAllowHardware -bool YES`.
final class TestHostGuardTests: XCTestCase {

    func testHardwareIsDisabledInTheTestHost() throws {
        let global = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)
        try XCTSkipIf((global?["DSPiAllowHardware"] as? Bool) == true, "this run opted in to hardware")
        XCTAssertTrue(USBDevice.hardwareDisabled)
    }

    func testTheAppsUSBDeviceNeverStartedMonitoring() throws {
        try XCTSkipUnless(USBDevice.hardwareDisabled)
        let usb = AppState.shared.usb
        XCTAssertFalse(usb.isMonitoring)
        XCTAssertTrue(usb.availableDevices.isEmpty)
        XCTAssertFalse(usb.isConnected)
    }

    @MainActor
    func testWiFiLinksDoNotStart() throws {
        try XCTSkipUnless(USBDevice.hardwareDisabled)
        AppState.shared.startWiFiLinks()
        XCTAssertFalse(AppState.shared.wifiDiscovery.isRunning)
    }
}
