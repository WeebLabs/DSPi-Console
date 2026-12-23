import AppKit

/// STORE.ERASE: empties chosen parts of the device, which then restarts.
enum EraseDevice {
    struct Parts: OptionSet {
        let rawValue: UInt8
        static let presets  = Parts(rawValue: 1)
        static let settings = Parts(rawValue: 2)
        static let wireless = Parts(rawValue: 4)

        /// The parts, then the key that guards the command.
        var payload: Data { Data([rawValue, 0x53, 0x41, 0x52, 0x45]) }
    }

    /// The checkboxes.  Erase works only with one of them on.
    private final class Choice: NSObject {
        let boxes: [(NSButton, Parts)]
        weak var erase: NSButton?

        init(hasRadio: Bool) {
            var parts: [(String, Parts)] = [("Presets", .presets), ("Device settings, with pins and controls", .settings)]
            if hasRadio { parts.append(("Wireless settings, with networks and paired devices", .wireless)) }
            boxes = parts.map { (NSButton(checkboxWithTitle: $0.0, target: nil, action: nil), $0.1) }
            super.init()
            for (box, _) in boxes { box.target = self; box.action = #selector(changed) }
        }

        var parts: Parts { boxes.reduce(into: Parts()) { if $1.0.state == .on { $0.insert($1.1) } } }

        @objc func changed() { erase?.isEnabled = !parts.isEmpty }
    }

    static func run(_ vm: DSPViewModel) {
        guard vm.isDeviceConnected else { return PresetActions.warn("Not Connected", "Connect a DSPi first.") }
        // The dialog can stay open while another device takes this one's place.
        let generation = vm.transport.generation
        let choice = Choice(hasRadio: vm.transport.implements(VC.RADIO.WL_SOURCES, set: true) == true)
        let stack = NSStackView(views: choice.boxes.map(\.0))
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.frame.size = stack.fittingSize

        let alert = NSAlert()
        alert.messageText = "Erase Device"
        alert.informativeText = "Choose what goes back to its defaults. The device restarts afterwards. This cannot be undone, so make a backup first if you may want something back (File > Back Up Device)."
        alert.alertStyle = .critical
        alert.accessoryView = stack
        let erase = alert.addButton(withTitle: "Erase")
        erase.hasDestructiveAction = true
        erase.isEnabled = false
        erase.keyEquivalent = ""
        choice.erase = erase
        alert.addButton(withTitle: "Cancel")
        let answer = withExtendedLifetime(choice) { alert.runModal() }
        guard answer == .alertFirstButtonReturn, !choice.parts.isEmpty else { return }

        let data = choice.parts.payload
        DispatchQueue.global(qos: .userInitiated).async {
            guard vm.transport.generation == generation else {
                DispatchQueue.main.async {
                    PresetActions.warn("Nothing Was Erased", "The device was disconnected or replaced while this dialog was open.")
                }
                return
            }
            let status = vm.transport.setAndWait(VC.STORE.ERASE, data: data)
            DispatchQueue.main.async {
                if status == .ok {
                    SettingsHistory.shared.forget()
                    DeviceRefusal.notice.show("Erased. The device is restarting.", seconds: 6)
                } else {
                    let reason = VendorRefusal(command: VC.STORE.ERASE, value: 0, status: status).reason
                    PresetActions.warn("Erase Failed", "Nothing was erased (\(reason)).")
                }
            }
        }
    }
}
