//
//  BluetoothControl.swift
//  DSPi Console
//
//  The app's owner of BLE control: it starts Bluetooth only once some unit is
//  known to have BLE control on (which is when macOS asks for permission),
//  hands the BLE paths to the hub, and learns each USB unit's setting on attach.
//  With no such unit, Console makes no Bluetooth call at all.
//

import Foundation
import Combine
import os

final class BluetoothControl: ObservableObject {
    static let shared = BluetoothControl()

    /// The Mac's Bluetooth, for the calm one-line states.  `.unknown` until started.
    @Published private(set) var radioState: BLERadioState = .unknown
    /// True once Console has started Bluetooth for some unit.
    @Published private(set) var isActive = false

    let records = BLEDeviceRecords()
    private var coordinator: BLELinkCoordinator?
    private var cancellables = Set<AnyCancellable>()
    private var started = false
    private let probeQueue = DispatchQueue(label: "com.weeblabs.dspi-console.ble-probe")

    /// The permission alone, which can be read without asking.
    var permissionDenied: Bool { radioState == .unauthorized || BLERadioState.authorizationDenied }

    /// Call once at launch, on main.
    func start() {
        // Never under XCTest: a test run must not ask for Bluetooth or reach a real unit.
        guard !started, !USBDevice.hardwareDisabled,
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        started = true
        NotificationCenter.default.publisher(for: .bleDeviceRecordsChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.evaluate() }
            .store(in: &cancellables)
        AppState.shared.linkHub.attachmentPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] a in if let a, a.link == .usb { self?.learnOverUSB(serial: a.serial) } }
            .store(in: &cancellables)
        evaluate()
    }

    /// Start Bluetooth when some unit has BLE control on; stop scanning when none does.
    func evaluate() {
        guard started else { return }
        guard records.anyControlOn else {
            if isActive { bleLog.notice("ble control: no unit has it on; Bluetooth idle") }
            coordinator?.deactivate()
            isActive = false
            return
        }
        let c = coordinator ?? makeCoordinator()
        c.recordsChanged()
        c.activate()
        if !isActive { bleLog.notice("ble control: \(self.records.all.filter(\.controlOn).count) unit(s) have it on; scanning") }
        isActive = true
    }

    private func makeCoordinator() -> BLELinkCoordinator {
        let c = BLELinkCoordinator(records: records, tokens: AppState.shared.wifiTokens)
        coordinator = c
        c.radioStatePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.radioState = $0 }
            .store(in: &cancellables)
        AppState.shared.linkHub.bleLinks = c
        return c
    }

    /// One CTRL_CONFIG read per USB attach, so a unit switched on elsewhere is known here.
    private func learnOverUSB(serial: String) {
        let transport = AppState.shared.localTransport
        probeQueue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, transport.implements(VC.RADIO.BLE_STATUS, set: false) == true,
                  let reply = transport.getData(VC.RADIO.CTRL_CONFIG, length: RadioReplies.ctrlConfigLength),
                  let ctrl = RadioReplies.ctrlConfig(reply) else { return }
            guard ctrl.bleStored || self.records.record(forSerial: serial) != nil else { return }
            self.records.update(serial: serial) {
                $0.controlOn = ctrl.bleStored
                $0.openMode = ctrl.openStored
            }
            DispatchQueue.main.async { self.evaluate() }
        }
    }
}
