import SwiftUI

struct GlobalSettingsTab: View {
    @ObservedObject private var vm = AppState.shared.viewModel
    @ObservedObject private var linkStatus = AppState.shared.linkStatus
    @ObservedObject private var history = SettingsHistory.shared
    @ObservedObject private var saving: DeviceSaving

    init(saving: DeviceSaving = AppState.shared.viewModel.saving) { self.saving = saving }

    private var muteWiredOnly: Bool { !linkStatus.isAvailable(VC.OUTPUT.DAC_MUTE_CONFIG, set: true) }

    private func slotLabel(_ slot: Int) -> String {
        let display = slot + 1
        let name: String
        if vm.isPresetOccupied(slot) {
            let trimmed = vm.presetNames[slot].trimmingCharacters(in: .whitespacesAndNewlines)
            name = trimmed.isEmpty ? "Preset \(slot + 1)" : trimmed
        } else {
            name = "Empty"
        }
        return "\(display): \(name)"
    }

    var body: some View {
        Form {
            // MARK: Device Name
            if vm.deviceNameSupported {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "tag")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Name")
                            Text(vm.selectedDevice.map { "Serial \($0.serial)" } ?? "")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        Spacer(minLength: 12)
                        CommitNameField(stored: vm.deviceName, clearHelp: "Remove the name") { name in
                            history.willEditDevice()
                            vm.setDeviceName(name)
                        }
                    }
                    .padding(.vertical, 2)
                } header: {
                    Label("Device Name", systemImage: "cpu")
                } footer: {
                    Text("Stored on the device, so it keeps this name on any computer or DSPi Link hub. Shown in the device picker and on the front panel.")
                        .font(.caption2).foregroundColor(.secondary)
                }
            }

            // MARK: Power on
            Section {
                Picker("Preset", selection: startupMode) {
                    Text("Always the Same").tag(0)
                    Text("Last Used").tag(1)
                }
                if vm.presetStartupMode == 0 {
                    Picker("Startup Preset", selection: startupSlot) {
                        ForEach(0..<10, id: \.self) { slot in
                            Text(slotLabel(slot)).tag(slot)
                        }
                    }
                }
                if let volume = saving.startupVolume {
                    Picker("Master Volume", selection: startupVolumeFixed) {
                        Text("Always the Same").tag(true)
                        Text("Last Used").tag(false)
                    }
                    if volume.fixed {
                        LabeledContent("Startup Volume") {
                            ValueField(label: "dB", value: volume.db, width: 60, scrollStep: 0.5, minValue: -127) { db in
                                editStartupVolume { $0.db = min(0, max(-127, db)) }
                            }
                        }
                    }
                }
            } header: {
                Label("Power On", systemImage: "power")
            } footer: {
                Text("What the device starts with.").font(.caption2).foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            // MARK: Saving
            if let policy = saving.policy {
                Section {
                    Picker("Save Settings", selection: savesAtSilence) {
                        Text("After a Delay").tag(false)
                        Text("When the Audio Stops").tag(true)
                    }
                    if !policy.atSilence {
                        LabeledContent("Delay") {
                            ValueField(label: "s", value: Float(policy.seconds), width: 60, scrollStep: 1, minValue: 1,
                                       maxDecimals: 0, stripTrailingZeros: true) { s in
                                let range = SavePolicy.secondsRange
                                editPolicy { $0.seconds = min(range.upperBound, max(range.lowerBound, Int(s.rounded()))) }
                            }
                        }
                    }
                } header: {
                    Label("Saving", systemImage: "square.and.arrow.down")
                } footer: {
                    Text("Changes work at once, and the device then stores them by itself. Storing mutes the audio for a moment, so volume and limiter changes always wait until the audio stops. The sound itself is stored with Save Preset.")
                        .font(.caption2).foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            // MARK: External Mute Control (DAC Hardware Mute — firmware-gated)
            if vm.dacHwMuteSupported {
                Section {
                    if muteWiredOnly { WiredOnlyCaption() }
                    // Changing the pin or polarity retargets/reasserts the mute
                    // line while the DAC is running, which can drive a loud
                    // transient straight into the amplifier.
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.orange)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Adjust only with audio stopped")
                                .font(.callout.weight(.semibold))
                            Text("Changing these settings while audio is playing can send a loud pop or full-level transient to your amplifier and speakers. Stop playback before making changes.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    // Pin and polarity come before the switch, so the right pin
                    // is chosen by the time the device starts driving it.
                    HStack {
                        rowIcon("speaker.slash")
                        Text("Mute Pin")
                        Spacer()
                        PinPopUpButton(
                            choices: vm.pinChoices(vm.pinMap.snapshot.avail[.dacMute], mode: mute.enabled ? .claim : .store,
                                                   function: .dacMute, current: mutePin),
                            selection: mutePin,
                            enabled: vm.pinEditUnavailableReason(.dacMute) == nil
                        ) { pin in editMute { $0.pin = pin } }
                        .help(vm.pinEditUnavailableReason(.dacMute) ?? "")
                        .frame(width: 92)
                    }
                    .watchesPinMap(vm)

                    HStack {
                        rowIcon("bolt.horizontal")
                        Text("Polarity")
                        Spacer()
                        Picker("", selection: muteBinding(\.activeLow)) {
                            Text("Active Low").tag(true)
                            Text("Active High").tag(false)
                        }
                        .labelsHidden()
                        .fixedSize()
                        .disabled(muteWiredOnly)
                    }

                    Toggle(isOn: Binding(get: { mute.enabled }, set: { on in
                        editMute {
                            $0.enabled = on
                            // A board that never stored a mute reads back a hold of 0, which it refuses here.
                            if on && $0.holdMs < DAC_HW_MUTE_HOLD_MIN_MS { $0.holdMs = 5 }
                        }
                    })) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Enable Automatic Mute")
                                .font(.body)
                            Text("Briefly mute an external DAC or amplifier to suppress loud pops during system state changes.")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                    .toggleStyle(.switch)
                    .disabled(muteWiredOnly || (mutePin == nil && !mute.enabled))
                    .help(mutePin == nil ? "Choose the mute pin first." : "")

                    if mute.enabled {
                        globalMsPicker(label: "Hold Time",
                                       tooltip: "Mute-attack wait before clock-stop",
                                       options: [5, 10, 20, 50, 100],
                                       binding: muteBinding(\.holdMs))
                            .disabled(muteWiredOnly)

                        globalMsPicker(label: "Release Time",
                                       tooltip: "Wait after un-mute before audio resumes",
                                       options: [0, 5, 10, 20, 50, 100],
                                       binding: muteBinding(\.releaseMs))
                            .disabled(muteWiredOnly)

                        HStack {
                            Image(systemName: "play.circle")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                                .frame(width: 16)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Test")
                                Text("Toggle automatic mute for one second to confirm hardware configuration.")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Button("Start") {
                                DispatchQueue.global(qos: .userInitiated).async {
                                    _ = vm.testDacHwMute()
                                }
                            }
                            .disabled(mutePin == nil)
                            .help("Begins one-second test.")
                        }
                    }
                } header: {
                    Label("External Mute Control", systemImage: "speaker.slash")
                }
            }

            // MARK: Output Latency (firmware-gated)
            if vm.outputLatencySupported && !vm.outputLatencyOptions.isEmpty {
                Section {
                    Picker("Target", selection: latencyBinding) {
                        ForEach(vm.outputLatencyOptions) { option in
                            Text(latencyOptionLabel(option)).tag(option.id)
                        }
                        if !vm.outputLatencyOptions.contains(where: { $0.id == latencyId }) {
                            Text("-").tag(latencyId)
                        }
                    }

                    Text(latencyCaption)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } header: {
                    Label("Latency", systemImage: "timer")
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            refreshOutputLatency()
        }
        // Which latency options run as themselves depends on the input source.
        .onChange(of: vm.inputSource) { refreshOutputLatency() }
        // So does a decoding bitstream, which floors the options at 4 ms.
        .onChange(of: vm.bitstreamStatus.isDecoding) { refreshOutputLatency() }
        // And a PWM slot, which bars the options below 3 ms.
        .onChange(of: vm.anySlotIsPWM) { refreshOutputLatency() }
    }

    // MARK: Edits

    private var mute: DacHwMuteConfig { vm.dacHwMuteConfig }
    private var mutePin: UInt8? { mute.pin == DAC_HW_MUTE_PIN_NONE ? nil : mute.pin }

    private func editMute(_ change: (inout DacHwMuteConfig) -> Void) {
        var new = mute
        change(&new)
        guard new != mute else { return }
        history.willEditDevice()
        vm.dacHwMuteConfig = new
        vm.setDacHwMuteConfig(new)
    }

    private func muteBinding<T>(_ path: WritableKeyPath<DacHwMuteConfig, T>) -> Binding<T> {
        Binding(get: { mute[keyPath: path] }, set: { v in editMute { $0[keyPath: path] = v } })
    }

    private var startupMode: Binding<Int> {
        Binding(get: { vm.presetStartupMode }, set: { setStartup(mode: $0, slot: vm.presetDefaultSlot) })
    }

    private var startupSlot: Binding<Int> {
        Binding(get: { vm.presetDefaultSlot }, set: { setStartup(mode: vm.presetStartupMode, slot: $0) })
    }

    private func setStartup(mode: Int, slot: Int) {
        guard mode != vm.presetStartupMode || slot != vm.presetDefaultSlot else { return }
        history.willEditDevice()
        vm.setPresetStartup(mode: mode, defaultSlot: slot)
    }

    private var startupVolumeFixed: Binding<Bool> {
        Binding(get: { saving.startupVolume?.fixed == true }, set: { fixed in
            editStartupVolume {
                // The level that is playing is the best first guess.
                if fixed && !$0.fixed && vm.masterVolumeDB > -128 { $0.db = vm.masterVolumeDB }
                $0.fixed = fixed
            }
        })
    }

    private func editStartupVolume(_ change: (inout StartupVolume) -> Void) {
        guard let old = saving.startupVolume else { return }
        var new = old
        change(&new)
        guard new != old else { return }
        history.willEditDevice()
        saving.setStartupVolume(new)
    }

    private var savesAtSilence: Binding<Bool> {
        Binding(get: { saving.policy?.atSilence == true }, set: { v in editPolicy { $0.atSilence = v } })
    }

    private func editPolicy(_ change: (inout SavePolicy) -> Void) {
        guard let old = saving.policy else { return }
        var new = old
        change(&new)
        guard new != old else { return }
        history.willEditDevice()
        saving.setPolicy(new)
    }

    private func rowIcon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 12))
            .foregroundColor(.secondary)
            .frame(width: 16)
    }

    // MARK: Latency

    private var latencyId: UInt8 { vm.outputLatencyStatus.requestedId }

    /// Re-read the latency table off main.
    private func refreshOutputLatency() {
        guard vm.isDeviceConnected else { return }
        let vm = self.vm
        DispatchQueue.global(qos: .userInitiated).async { vm.fetchOutputLatency() }
    }

    /// The menu Picker cannot disable single items on macOS, so a pick the device
    /// would refuse (a NOT_PWM option while a slot runs PWM) is dropped here.
    private var latencyBinding: Binding<UInt8> {
        Binding(
            get: { latencyId },
            set: { id in
                guard id != latencyId else { return }
                if vm.anySlotIsPWM, vm.outputLatencyOptions.first(where: { $0.id == id })?.notPWM == true { return }
                history.willEditDevice()
                vm.outputLatencyStatus.requestedId = id
                let vm = self.vm
                DispatchQueue.global(qos: .userInitiated).async { vm.setOutputLatency(id) }
            }
        )
    }

    private func latencyOptionLabel(_ option: OutputLatencyOption) -> String {
        let ms = formatLatencyMs(option.latencyUs)
        if option.notPWM && vm.anySlotIsPWM { return "\(ms) (unavailable with PWM)" }
        if option.id == OUTPUT_LATENCY_DEFAULT_ID { return "\(ms) (default)" }
        return ms
    }

    /// Explains the trade-off and, when the rate caps the selected option, what
    /// it actually runs as (the device reports this per option).  The USB
    /// fallback for stream-only options is covered by the closing sentence.
    private var latencyCaption: String {
        var text = "Lower values reduce the delay from input to output. Higher values may benefit sources exhibiting high jitter in the event of audio stutters."
        if let option = vm.outputLatencyOptions.first(where: { $0.id == latencyId }),
           option.available, option.effectiveUs != option.latencyUs {
            text += " At the current sample rate the output buffer is smaller than this, so it runs as \(formatLatencyMs(option.effectiveUs))."
        }
        text += " Values less than 2ms have no effect upon USB Audio."
        if vm.anySlotIsPWM {
            text += " Values below 3 ms are unavailable while an output in use is set to PWM."
            // A stored request from before the switch (a preset or boot) runs as the first allowed option.
            if let option = vm.outputLatencyOptions.first(where: { $0.id == latencyId }), option.notPWM {
                text += " The selected value is kept but runs as \(formatLatencyMs(vm.outputLatencyStatus.effectiveUs)) until no output in use is PWM."
            }
        }
        if vm.bitstreamStatus.isDecoding {
            text += " While an AC-3 or DTS stream decodes, values below 4 ms run as 4 ms."
        }
        return text
    }

    @ViewBuilder
    private func globalMsPicker(label: String,
                                tooltip: String,
                                options: [UInt16],
                                binding: Binding<UInt16>) -> some View {
        HStack {
            Image(systemName: "timer")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .frame(width: 16)
            Text(label).help(tooltip)
            Spacer()
            Picker("", selection: binding) {
                ForEach(options, id: \.self) { ms in
                    Text("\(ms) ms").tag(ms)
                }
                if !options.contains(binding.wrappedValue) {
                    Text("\(binding.wrappedValue) ms").tag(binding.wrappedValue)
                }
            }
            .labelsHidden()
            .fixedSize()
        }
    }

}
