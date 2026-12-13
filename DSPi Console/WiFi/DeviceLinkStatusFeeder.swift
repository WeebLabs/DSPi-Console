//
//  DeviceLinkStatusFeeder.swift
//  DSPi Console
//
//  Keeps a DeviceLinkStatus current for the selected device from the
//  transports and the hub.  Main thread only.  Inputs are publishers so tests
//  can drive it without AppState.
//

import Foundation
import Combine

final class DeviceLinkStatusFeeder {
    struct Inputs {
        /// The device the UI is on; `hub` set means it is reached through one.
        var selected: AnyPublisher<DSPiDevice?, Never>
        /// The local hub's attached device and its link.
        var attachment: AnyPublisher<HubAttachment?, Never>
        var liveness: AnyPublisher<WiFiLiveness, Never>
        var accessProblem: AnyPublisher<WiFiAccessProblem?, Never>
        var wifiHost: (String) -> String?
        var conflict: AnyPublisher<WiFiControlConflict?, Never> = Just(nil).eraseToAnyPublisher()
    }

    private let status: DeviceLinkStatus
    private let wifiHost: (String) -> String?
    private let noticeDuration: TimeInterval
    private var cancellable: AnyCancellable?
    private var conflictCancellable: AnyCancellable?
    private var lastAttachment: HubAttachment?
    private var noticeClear: DispatchWorkItem?

    init(status: DeviceLinkStatus, inputs: Inputs, noticeDuration: TimeInterval = 6) {
        self.status = status
        self.wifiHost = inputs.wifiHost
        self.noticeDuration = noticeDuration
        cancellable = Publishers.CombineLatest4(inputs.selected, inputs.attachment,
                                                inputs.liveness, inputs.accessProblem)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.update(selected: $0, attachment: $1, liveness: $2, problem: $3) }
        conflictCancellable = inputs.conflict
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak status] in if status?.conflict != $0 { status?.conflict = $0 } }
    }

    /// Production wiring: the composite's selection and the local hub.
    convenience init(status: DeviceLinkStatus, transport: CompositeTransport, hub: LinkHub) {
        self.init(status: status, inputs: Inputs(
            selected: transport.selectedDevicePublisher,
            attachment: hub.attachmentPublisher,
            liveness: hub.wifiLivenessPublisher,
            accessProblem: hub.wifiAccessProblemPublisher,
            wifiHost: { [weak hub] in hub?.wifiLinks?.host(forSerial: $0) },
            conflict: hub.wifiConflictPublisher))
        status.takeControl = { [weak transport] in transport?.takeWiFiControl(serial: $0) }
    }

    private func update(selected: DSPiDevice?, attachment: HubAttachment?,
                        liveness: WiFiLiveness, problem: WiFiAccessProblem?) {
        let viaHub = selected?.hub != nil
        if viaHub {
            set(\.link, selected?.link)
            set(\.viaHub, true)
            set(\.liveness, .idle)
            set(\.accessProblem, nil)
            set(\.wifiHost, nil)
        } else {
            // The hub may still hold the last board while USB has moved on.
            let own = attachment.flatMap { a in selected == nil || a.serial == selected?.serial ? a : nil }
            let link = own?.link
            set(\.link, link)
            set(\.viaHub, false)
            set(\.liveness, link?.isWireless == true ? liveness : .idle)
            set(\.accessProblem, problem)
            set(\.wifiHost, link == .wifi ? own.flatMap { wifiHost($0.serial) } : nil)
        }
        noteLinkChange(to: attachment, local: !viaHub)
        MeterBarNSView.slowGlide = status.isSlowTelemetry
    }

    /// A change of link under the same device is a failover or a return.
    private func noteLinkChange(to attachment: HubAttachment?, local: Bool) {
        let previous = lastAttachment
        lastAttachment = attachment
        guard local, let previous, let attachment, previous.serial == attachment.serial else { return }
        switch (previous.link, attachment.link) {
        case (.usb, .wifi): show(.failedOverToWiFi)
        case (.usb, .ble): show(.usbToBluetooth)
        case (.wifi, .ble): show(.wifiToBluetooth)
        case (.ble, .wifi): show(.backOnWiFi)
        case (.wifi, .usb), (.ble, .usb): show(.backOnUSB)
        default: break
        }
    }

    private func show(_ notice: LinkChangeNotice) {
        noticeClear?.cancel()
        status.notice = notice
        let clear = DispatchWorkItem { [weak self] in
            guard let self, self.status.notice == notice else { return }
            self.status.notice = nil
        }
        noticeClear = clear
        DispatchQueue.main.asyncAfter(deadline: .now() + noticeDuration, execute: clear)
    }

    /// Writes only real changes, so views are not invalidated on every input.
    private func set<T: Equatable>(_ key: ReferenceWritableKeyPath<DeviceLinkStatus, T>, _ value: T) {
        if status[keyPath: key] != value { status[keyPath: key] = value }
    }
}
