import Foundation
import Combine
import SwiftUI

extension DSPViewModel {

    // --- USB Commands ---

    /// Full parameter refresh.  Pass `afterConnect: true` on the connect path,
    /// where the device may not be ready to answer yet and the reads must be
    /// retried instead of treated as a dead link (see `waitForDeviceReady`).
    /// Blocking, so `afterConnect` callers must be off the main thread.
    func fetchAll(afterConnect: Bool = false) {
        // Scope this refresh to the device that is open right now. If a
        // device switch lands mid-fetch, later reads would return the NEW
        // device's data and publish a mix of both devices' state - bail out
        // instead; the switch itself triggers a fresh fetchAll that does the
        // full refresh.
        let generation = transport.generation

        // Fetch platform/version first so capability gates (notch filter,
        // per-band bypass, etc.) are populated before the UI reads them.
        // It doubles as the readiness probe on the connect path: it is the
        // cheapest interface-recipient read, i.e. the same path the bulk
        // transfer below uses.
        if afterConnect {
            guard waitForDeviceReady(generation: generation) else {
                // Never answered - the link really is dead.  Unless a newer
                // connection replaced this one mid-wait: marking that one dead
                // would strand it, and it runs its own fetch.
                if transport.generation == generation { self.transport.markDisconnected() }
                return
            }
            // Before anything publishes, so capability gates read the board's
            // own command set over Wi-Fi and through a hub, as over USB.
            transport.prepareCapabilities()
        } else {
            _ = fetchPlatform()
        }

        let gotParams = afterConnect
            ? fetchAllParamsRetrying(generation: generation)
            : fetchAllParams()
        guard gotParams else { return }
        guard transport.generation == generation else { return }

        // Tier 1: only what the main window renders - source, rate, volume
        // and the preset picker.  The bulk read above already carried the
        // filters and channel layout.
        fetchInputSource()
        fetchSampleRate()
        fetchUserVolume()
        guard transport.generation == generation else { return }

        // Fetch preset state
        let occupied = fetchPresetDirectory()
        for slot in 0..<10 {
            if (occupied & UInt16(1 << slot)) != 0 {
                fetchPresetName(slot: slot)
            } else {
                DispatchQueue.main.async {
                    self.presetNames[slot] = ""
                }
            }
        }
        fetchPresetActive()
        guard transport.generation == generation else { return }

        // The live UI fades in here, not on raw connection and not after the
        // whole fetch: everything the main window shows has published by now,
        // so the content arrives fully formed, and the far larger tier below
        // (control surfaces alone is ~140 transfers) no longer holds the
        // fade hostage.
        DispatchQueue.main.async {
            withAnimation(.easeInOut(duration: 0.3)) { self.isDeviceReady = true }
        }

        // Tier 2: state for Settings pages and tool windows, which are almost
        // never open at the moment of connection.  Their published values
        // simply land a beat after the console appears; the gates they feed
        // (controlSurfacesSupported, siggenSupported) materialise with them.
        fetchLgSoundSyncEnabled()
        fetchDacHwMuteConfig()
        fetchOutputLatency()
        fetchControlInterfaces()
        fetchControlSurfaces()
        guard transport.generation == generation else { return }

        fetchSiggen()
        // The analyser's caps read is its whole feature gate: it is transient
        // and absent from the bulk blob, so there is no wire-format version to
        // key off.  Firmware without it STALLs the read and every analyser view
        // shows its unsupported notice.
        rta.fetchCaps()
        fetchAdatConfig()
        fetchAdatInputConfig()
        fetchWirelessInputConfig()
        fetchDecodeConfig()
        saving.fetch(afterConnect: afterConnect)
        guard transport.generation == generation else { return }

        // Generation, GPIO set and owners; the per-function sweep waits for a
        // pin view to open.  After the fetches above so the board shape the
        // store captures is the connected device's.
        DispatchQueue.main.async { self.refreshPinMap(force: true) }
        // Boot validates the stored pins and may have replaced some.
        reportPinSubstitutions()

    }

    /// Polls a cheap vendor read until the device answers.
    ///
    /// A freshly enumerated device is not immediately usable: macOS publishes
    /// the IOKit service before the configuration is set, so interface-recipient
    /// control requests can fail for a while, and a just-flashed unit is still
    /// initialising its stored parameters on top of that.  Every read in the
    /// connect path is one-shot - `fetchAllParams` clears `isConnected` when it
    /// fails and nothing retries afterwards - so wait for the device to prove
    /// it is answering first.
    ///
    /// Returns false only if the device never responded, or if the connection
    /// changed underneath us (in which case the caller must bail out silently).
    private func waitForDeviceReady(generation: UInt64) -> Bool {
        let backoff: [TimeInterval] = [0, 0.1, 0.2, 0.4, 0.8, 1.0]
        for delay in backoff {
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            guard transport.generation == generation else { return false }
            if fetchPlatform() != nil { return true }
        }
        return false
    }

    /// `fetchAllParams` for the connect path: retries the bulk transfer a few
    /// times before letting it mark the device disconnected.  The device can
    /// answer the small readiness probe and still stall on the ~6 KB bulk read
    /// while it finishes booting.
    private func fetchAllParamsRetrying(generation: UInt64) -> Bool {
        let backoff: [TimeInterval] = [0.15, 0.3, 0.6]
        for delay in backoff {
            // A short/wrong-version payload also returns false here, but the
            // device is alive and the firmware simply incompatible; retrying
            // costs a few reads and the final call records the version.
            if fetchAllParams(markDisconnectedOnFailure: false) { return true }
            guard transport.generation == generation else { return false }
            Thread.sleep(forTimeInterval: delay)
            guard transport.generation == generation else { return false }
        }
        return fetchAllParams()
    }

    @discardableResult
    func fetchPlatform() -> String? {
        // Decoding, including the short replies from older firmware and the
        // early 1.1.6 betas, lives in FirmwareVersion.fromPlatformReply.  See
        // the firmware's firmware_versioning_spec.md for the wire layout.
        guard let data = transport.getData(VC.SYS.PLATFORM, length: 7),
              let reply = FirmwareVersion.fromPlatformReply([UInt8](data)) else { return nil }
        let platform = reply.platform
        let (major, minor, patch, beta) = (reply.version.major, reply.version.minor,
                                           reply.version.patch, reply.version.beta)
        let name: String
        switch platform {
        case 1:  name = "RP2350"
        case 2:  name = "STM32H723"
        default: name = "RP2040"
        }
        DispatchQueue.main.async {
            self.platformName = name
            self.firmwareVersion = (major: major, minor: minor, patch: patch, beta: beta)
        }
        return name
    }

    func fetchStatus() {
        let numChannels = self.numChannels
        // MEAS.LEVELS, the old combined status: peaks[numCh] u16 + cpu0 +
        // cpu1 + clip_flags (u32) + active_input_channels (u8).
        let responseSize = numChannels * 2 + 2 + 4 + 1

        // A lost poll leaves the meters on their last reading until the next one.
        guard let data = transport.pollData(VC.MEAS.LEVELS, length: UInt16(responseSize)),
              data.count >= responseSize else { return }

        var peaks = [Float](repeating: 0, count: numChannels)
        for i in 0..<numChannels {
            let raw = data.withUnsafeBytes { $0.load(fromByteOffset: i * 2, as: UInt16.self) }
            peaks[i] = Float(raw) / 32767.0
        }
        let off = numChannels * 2
        let cpu0 = Int(data[off])
        let cpu1 = Int(data[off + 1])
        let clipFlags = data.withUnsafeBytes {
            // Packed after the peaks: 4-aligned only when the channel count is odd.
            $0.loadUnaligned(fromByteOffset: off + 2, as: UInt32.self)
        }
        // Live active input count (2/4/6/8); follows the host's USB audio format.
        let activeInputs = max(BASE_MATRIX_INPUTS, Int(data[off + 6]))

        DispatchQueue.main.async {
            if self.activeInputChannels != activeInputs {
                self.activeInputChannels = activeInputs
            }
            var s = self.meters.status
            var fullPeaks = Array(repeating: Float(0), count: WIRE_MAX_CHANNELS)
            for i in 0..<min(numChannels, WIRE_MAX_CHANNELS) { fullPeaks[i] = peaks[i] }
            s.peaks = fullPeaks
            s.cpu0 = cpu0
            s.cpu1 = cpu1
            s.clipFlags = clipFlags

            // Only update timestamp when genuinely new clip bits appear
            let newClips = clipFlags & ~s.clipLatched
            s.clipLatched |= clipFlags
            if newClips != 0 {
                s.clipTimestamp = Date()
            }

            // Auto-clear after 10 seconds of no new clips
            if let ts = s.clipTimestamp,
               Date().timeIntervalSince(ts) > 10.0,
               s.clipLatched != 0 {
                s.clipLatched = 0
                s.clipTimestamp = nil
                DispatchQueue.global(qos: .utility).async { self.clearClips() }
            }
            // Silence and a stopped stream repeat the same reading; only a
            // change is worth an update.
            if s != self.meters.status { self.meters.status = s }
        }

        // Poll sample rate at a lower cadence than meter traffic to keep
        // hardware UI constraints current (e.g., MCK multiplier gating).
        struct SampleRatePollState { static var decimator = 0 }
        SampleRatePollState.decimator = (SampleRatePollState.decimator + 1) & 0x0F
        if SampleRatePollState.decimator == 0 {
            fetchSampleRate(poll: true)
        }

        // Decode state.  SPDIF_FORMAT events drive it, but a lost event would
        // leave the 2/6 input layout stuck, so re-read whenever the live input
        // count disagrees.  While decoding, also re-read at the slow cadence:
        // the firmware pushes nothing when a stream's layout or dialnorm
        // changes (a 2.0 advert inside a 5.1 programme).
        DispatchQueue.main.async {
            guard self.decodeConfigSupported, Self.isSpdifSource(self.inputSource) else { return }
            let mismatch = (activeInputs >= DECODED_INPUT_CHANNELS) != self.bitstreamStatus.isDecoding
            if (mismatch && SampleRatePollState.decimator & 3 == 0)
                || (self.bitstreamStatus.isDecoding && SampleRatePollState.decimator == 0) {
                DispatchQueue.global(qos: .utility).async { self.fetchBitstreamStatus() }
            }
        }
    }

    /// `poll`: the periodic read from the meter timer, which a lost reply only delays.
    func fetchSampleRate(poll: Bool = false) {
        // SYS.SYSTEM_STATUS: the device sample rate is the u32 at offset 4.
        let read = poll ? transport.pollData(VC.SYS.SYSTEM_STATUS, length: 16)
                        : transport.getData(VC.SYS.SYSTEM_STATUS, length: 16)
        guard let data = read, data.count >= 8 else { return }
        let rate = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) }
        DispatchQueue.main.async {
            // @Published fires on assignment, not on change; the rate repeats
            // on every poll, so only publish when it actually moves.
            if self.telemetry.sampleRateHz != rate { self.telemetry.sampleRateHz = rate }
            // Keep UI consistent with firmware/runtime policy:
            // 256x MCK is not available at 96 kHz.
            if rate >= 96000, self.mckMultiplier == 256 {
                self.mckMultiplier = 128
            }
        }
    }

    func clearClips() {
        // The flags arrive with MEAS.LEVELS, so only the clear is needed.
        transport.send(VC.MEAS.CLIP_CLEAR)
    }

    // MARK: - USB-only sends (no @Published update, for slider drag)

    func sendPreampChannelToDevice(channel: Int, db: Float) {
        var val = (db * 10).rounded() / 10
        if val == -0.0 { val = 0.0 }
        noteLinkDrag()
        let data = Data(bytes: &val, count: 4)
        transport.send(movesAlone(channel, .gain) ? VC.LINK.CHANNEL_GAIN : VC.ROUTE.PREAMP,
                       value: UInt16(channel), data: data)
    }

    func sendMasterVolumeToDevice(_ db: Float) {
        var val = Self.roundMasterVolume(db)
        let data = Data(bytes: &val, count: 4)
        transport.send(VC.ROUTE.MASTER_VOLUME, data: data)
    }

    private static func roundMasterVolume(_ db: Float) -> Float {
        if db <= -128 { return -128 }
        if db >= 0 { return 0 }
        let rounded: Float
        if db > -10 {
            rounded = (db * 10).rounded() / 10
        } else if db > -40 {
            rounded = (db * 2).rounded() / 2
        } else {
            rounded = db.rounded()
        }
        return rounded == -0.0 ? 0.0 : rounded
    }

    /// Drag-time output gain.  The device follows every 0.1 dB step, but only
    /// the response graph sees it, through `outputGainPreview`: publishing
    /// `outputGainDB` on every mouse movement re-evaluated each view observing
    /// the model and starved the main thread.  The release commits the value
    /// once through `setOutputGain`.
    func sendOutputGainToDevice(output: Int, db: Float) {
        var val = (db * 10).rounded() / 10
        if val == -0.0 { val = 0.0 }
        guard outputGainPreview.gains[output] != val else { return }
        for (ch, gain) in linkedGains(output + chOut1, val) { outputGainPreview.gains[ch - chOut1] = gain }
        noteLinkDrag()
        let data = Data(bytes: &val, count: 4)
        if movesAlone(output + chOut1, .gain) {
            transport.send(VC.LINK.CHANNEL_GAIN, value: UInt16(output + chOut1), data: data)
        } else {
            transport.send(VC.ROUTE.OUTPUT_GAIN, value: UInt16(output), data: data)
        }
    }

    func sendOutputDelayToDevice(output: Int, ms: Float) {
        var val = min(max(ms.rounded(), 0), maxOutputDelay)
        if val == -0.0 { val = 0.0 }
        noteLinkDrag()
        let data = Data(bytes: &val, count: 4)
        transport.send(movesAlone(output + chOut1, .delay) ? VC.LINK.CHANNEL_DELAY : VC.ROUTE.OUTPUT_DELAY,
                       value: UInt16(output), data: data)
    }

    func setFilter(ch: Int, band: Int, p: FilterParams) {
        var p = p
        // Gain is quantized to 0.001 dB - the precision the band row shows.  A
        // grid (rather than the raw float) keeps the value the device echoes
        // back identical to the one we sent, so preset dirty-tracking compares
        // cleanly.  For a Linkwitz Transform this field is fp in Hz, so the
        // same grid applies there.
        p.gain = (p.gain * 1000).rounded() / 1000
        if p.gain == -0.0 { p.gain = 0.0 }
        linkDragEnd = nil
        bandWriter.write(address: Self.filterBandAddress(ch: ch, band: band), record: Self.filterBandRecord(p))
        // The device gives linked channels the same band; show it at once.
        for c in csTargetList(channelLinks.members(ch, .eq, band: band)) where channelData[c]?.indices.contains(band) == true {
            channelData[c]?[band] = p
            recomputeMagnitudes(for: c)
        }
    }

    /// Drag-time band write: the device follows, the model does not publish.
    /// The graph editor draws the live curve itself and commits once through
    /// `setFilter` on release, the same split as `sendOutputGainToDevice`.
    func sendFilterToDevice(ch: Int, band: Int, p: FilterParams) {
        var p = p
        p.gain = (p.gain * 1000).rounded() / 1000
        if p.gain == -0.0 { p.gain = 0.0 }
        bandWriter.write(address: Self.filterBandAddress(ch: ch, band: band), record: Self.filterBandRecord(p))
    }

    /// FILTER.BAND address: `(channel << 8) | band`.  Bands 0-9 are PEQ,
    /// 20-23 the crossover bands of an output channel.
    static func filterBandAddress(ch: Int, band: Int) -> UInt16 {
        (UInt16(UInt8(truncatingIfNeeded: ch)) << 8) | UInt16(UInt8(truncatingIfNeeded: band))
    }

    /// FILTER.BAND record, the same 16 bytes in both directions: type u8,
    /// bypass u8 (exactly 0 or 1, band_bypass_spec 5), Qp x 512 u16, then
    /// frequency, Q and gain as f32.  1.1.7 stores the Qp it is sent, so it
    /// always goes out: the Linkwitz Transform's own, 0 (= 0.707) otherwise.
    static func filterBandRecord(_ p: FilterParams) -> Data {
        var d = Data(capacity: 16)
        d.append(UInt8(p.type.rawValue))
        d.append(p.bypass ? 1 : 0)
        let qp: UInt16 = p.type == .linkwitzTransform ? p.qpEncoded : 0
        withUnsafeBytes(of: qp.littleEndian) { d.append(contentsOf: $0) }
        for f in [p.freq, p.q, p.gain] {
            withUnsafeBytes(of: f.bitPattern.littleEndian) { d.append(contentsOf: $0) }
        }
        return d
    }

    /// Toggle a single band's bypass flag without touching freq/Q/gain.
    /// Cheaper than a FILTER.BAND write when the user just clicks the bypass
    /// checkbox, and avoids racing with an in-flight parameter edit.
    func setBandBypass(ch: Int, band: Int, bypass: Bool) {
        // Update local cache immediately so the UI is responsive; the
        // notification echo from the firmware will re-confirm.
        for c in csTargetList(channelLinks.members(ch, .eq, band: band)) {
            guard var bands = channelData[c], band < bands.count else { continue }
            bands[band].bypass = bypass
            channelData[c] = bands
            recomputeMagnitudes(for: c)
        }

        bandWriter.writeBypass(address: Self.filterBandAddress(ch: ch, band: band), bypass: bypass)
    }

    // MARK: - Crossover Bands
    //
    // Crossover uses the existing EQ-band addressing (FILTER.BAND)
    // with band indices 20..23 reserved for the four crossover bands per
    // output channel.  See crossover_filters_spec.md §3.  The wValue layout
    // for SET is unused; the recipe is in the 16-byte payload.

    /// Set a single crossover band on an output channel.  `localBand` is 0..3;
    /// the wire band index is 20+localBand.  No-op for master channels (the
    /// firmware would reject them anyway) and for invalid band indices.
    func setCrossoverBand(ch: Int, localBand: Int, p: FilterParams) {
        guard ch >= chOut1,
              localBand >= 0,
              localBand < DSPViewModel.crossoverBandsPerChannel else { return }

        let wireBand = DSPViewModel.crossoverWireBand(localBand)
        var p = p
        // Crossover types ignore Q / gain in firmware; we keep the values for
        // round-trip but normalize so saved snapshots compare cleanly.
        p.gain = 0
        if p.q <= 0 { p.q = 0.707 }
        for c in csTargetList(channelLinks.members(ch, .crossover)) {
            guard var bands = xoverData[c], localBand < bands.count else { continue }
            bands[localBand] = p
            xoverData[c] = bands
            recomputeMagnitudes(for: c)
        }

        bandWriter.write(address: Self.filterBandAddress(ch: ch, band: wireBand),
                         record: Self.filterBandRecord(p))
    }

    /// Toggle a single crossover band's bypass flag.  Uses FILTER.BAND_BYPASS
    /// (0xD8) — same opcode as PEQ.  No-op for master channels.
    func setCrossoverBandBypass(ch: Int, localBand: Int, bypass: Bool) {
        guard ch >= chOut1,
              localBand >= 0,
              localBand < DSPViewModel.crossoverBandsPerChannel else { return }
        let wireBand = DSPViewModel.crossoverWireBand(localBand)
        for c in csTargetList(channelLinks.members(ch, .crossover)) {
            guard var bands = xoverData[c], localBand < bands.count else { continue }
            bands[localBand].bypass = bypass
            xoverData[c] = bands
            recomputeMagnitudes(for: c)
        }
        bandWriter.writeBypass(address: Self.filterBandAddress(ch: ch, band: wireBand), bypass: bypass)
    }

    /// Clear all crossover bands on an output channel by writing the default
    /// (FLAT, 1000 Hz, Q=0.707, gain=0, bypass=0) recipe to each.
    func clearCrossoverBands(ch: Int) {
        guard ch >= chOut1 else { return }
        for i in 0..<DSPViewModel.crossoverBandsPerChannel {
            let defaults = FilterParams(type: .flat, freq: 1000, q: 0.707, gain: 0)
            setCrossoverBand(ch: ch, localBand: i, p: defaults)
        }
    }

    /// Clear all PEQ bands on a single channel by writing the default
    /// (FLAT, 1000 Hz, Q=0.707, gain=0) recipe to each.  Used by the Clear All
    /// button on output channel PEQ tabs.
    func clearPEQBands(ch: Int) {
        let bandCount = channelData[ch]?.count ?? 10
        let defaults = FilterParams(type: .flat, freq: 1000, q: 0.707, gain: 0)
        for b in 0..<bandCount {
            setFilter(ch: ch, band: b, p: defaults)
        }
        recomputeMagnitudes(for: ch)
    }

    func setDelay(ch: Int, ms: Float) {
        // An output has one delay, whichever command sets it.
        if ch >= chOut1 { return setOutputDelay(output: ch - chOut1, ms: ms) }
        var val = ms.rounded()
        if val == -0.0 { val = 0.0 }
        self.channelDelays[ch] = val
        let data = Data(bytes: &val, count: 4)
        transport.send(VC.ROUTE.CHANNEL_DELAY, value: UInt16(ch), data: data)
    }

    // MARK: - Per-Channel Preamp

    func setPreampChannel(channel: Int, db: Float) {
        var val = (db * 10).rounded() / 10
        if val == -0.0 { val = 0.0 }
        linkDragEnd = nil
        let alone = movesAlone(channel, .gain)
        for (ch, db) in linkedGains(channel, val) {
            preampDB[ch] = db
            heldLinkChanges[BULK_PREAMP_OFFSET + ch * 4] = nil   // from mid-drag
        }
        let data = Data(bytes: &val, count: 4)
        transport.send(alone ? VC.LINK.CHANNEL_GAIN : VC.ROUTE.PREAMP, value: UInt16(channel), data: data)
    }

    // MARK: - Master Volume

    func setMasterVolume(_ db: Float) {
        var val = Self.roundMasterVolume(db)
        self.masterVolumeDB = val
        let data = Data(bytes: &val, count: 4)
        transport.send(VC.ROUTE.MASTER_VOLUME, data: data)
    }

    // MARK: - User Volume (vendor channel for audio_state.volume)

    /// Send a user-volume value (firmware applies it to the same field
    /// the UAC1 host slider drives — works across USB / SPDIF / I2S).
    /// Used during slider drag for live updates without re-publishing.
    func sendUserVolumeToDevice(_ db: Float) {
        var val = Self.clampUserVolume(db)
        let data = Data(bytes: &val, count: 4)
        transport.send(VC.ROUTE.USER_VOLUME, data: data)
    }

    /// Set user volume — publish locally + send to device.  Range is
    /// clamped to the firmware-defined [-60, 0] dB window.
    func setUserVolume(_ db: Float) {
        var val = Self.clampUserVolume(db)
        self.userVolumeDB = val
        let data = Data(bytes: &val, count: 4)
        transport.send(VC.ROUTE.USER_VOLUME, data: data)
    }

    func fetchUserVolume() {
        if let d = transport.getData(VC.ROUTE.USER_VOLUME, length: 4) {
            let val = d.withUnsafeBytes { $0.load(as: Float.self) }
            DispatchQueue.main.async {
                if abs(self.userVolumeDB - val) > 0.01 {
                    self.userVolumeDB = val
                }
            }
        }
    }

    // MARK: - LG Sound Sync

    /// Set the user-facing enable flag, a device setting.
    /// Firmware emits a PARAM_CHANGED notification on the lg_sound_sync.enabled
    /// field at the V16 bulk offset (4728) — applyNotifiedParamChange mirrors that back
    /// for non-HOST sources, so other hosts' edits flow through automatically.
    func setLgSoundSyncEnabled(_ enabled: Bool) {
        DispatchQueue.main.async { self.lgSoundSyncEnabled = enabled }
        transport.send(VC.INPUT.LG_SOUND_SYNC_ENABLE, data: Data([enabled ? 1 : 0]))
    }

    // MARK: - DAC Hardware Mute

    /// Write the full 16-byte DAC hardware mute config to the firmware.
    /// Optimistic local publish — the firmware emits a PARAM_CHANGED on the
    /// `dac_hw_mute` section in WireBulkParams which `applyNotifiedParamChange`
    /// will pick up for non-HOST sources, keeping multi-host clients in sync.
    ///
    /// The firmware applies/validates this deferred on its main loop and can
    /// reject it silently (e.g. an invalid or already-claimed pin) without
    /// emitting a change notification. Read it back after a short settle delay
    /// so our published value reflects what the device actually accepted rather
    /// than the optimistic guess. (Firmware contract: confirm via GET 0xEB.)
    func setDacHwMuteConfig(_ config: DacHwMuteConfig) {
        DispatchQueue.main.async { self.dacHwMuteConfig = config }
        let command = VC.OUTPUT.DAC_MUTE_CONFIG
        transport.set(command, data: config.toData()) { [weak self] status in
            guard let self else { return }
            guard status == .ok else {
                // Refused outright (BLOCKED over Wi-Fi on firmware that keeps it
                // wired-only, say): say why and show what the device still holds.
                DeviceRefusal.notice.post(VendorRefusal(command: command, value: 0, status: status))
                self.fetchDacHwMuteConfig()
                DispatchQueue.main.async { self.refreshPinMap() }
                return
            }
            self.confirmDacHwMuteConfig(config)
        }
    }

    private func confirmDacHwMuteConfig(_ config: DacHwMuteConfig) {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.15) {
            // The device applies the config on its main loop and claims the
            // pin there, so an enable on a held pin is refused only now: the
            // readback comes back disabled.  Say who holds the pin.
            // A refused config leaves the old one in place, so a refused pin
            // move on an enabled mute reads back enabled on the old pin.
            if config.enabled,
               let d = self.transport.getData(VC.OUTPUT.DAC_MUTE_CONFIG, length: 16),
               let cfg = DacHwMuteConfig.fromData(d), !cfg.enabled || cfg.pin != config.pin {
                let who = self.describePinConflict(for: .dacMute, pins: [config.pin])
                DeviceRefusal.notice.show(cfg.enabled ? "DAC mute kept its old pin" : "DAC mute was not enabled",
                                          detail: who ?? "GPIO \(config.pin) could not be claimed")
            }
            self.fetchDacHwMuteConfig()
            DispatchQueue.main.async { self.refreshPinMap() }
        }
    }

    /// Read the current DAC hardware mute config.  STALLs on firmware older
    /// than V10; if the call returns nil, `dacHwMuteSupported` stays false
    /// and the Settings section hides itself.
    func fetchDacHwMuteConfig() {
        guard let d = transport.getData(VC.OUTPUT.DAC_MUTE_CONFIG, length: 16),
              let cfg = DacHwMuteConfig.fromData(d) else { return }
        DispatchQueue.main.async {
            self.dacHwMuteConfig = self.dacHwMuteConfig.updated(from: cfg)
            self.dacHwMuteSupported = true
        }
    }

    /// Pulse the DAC mute line for ~1 s so the installer can audibly verify
    /// the pin / polarity wiring.  IN-direction vendor request — returns
    /// a 1-byte status (PIN_CONFIG_SUCCESS on success, PIN_CONFIG_INVALID_OUTPUT
    /// when the feature is disabled).  The audible pulse runs deferred on
    /// the firmware's main loop after the status returns.
    @discardableResult
    func testDacHwMute() -> UInt8 {
        guard let d = transport.legacyAction(VC.OUTPUT.DAC_MUTE_TEST, family: .pin, overrides: [.vcState: 3]),
              d.count >= 1 else {
            return 0xFF
        }
        return d[0]
    }

    /// Probe the firmware for LG Sound Sync support and read the current
    /// enable flag.  STALLs on firmware older than V8.
    func fetchLgSoundSyncEnabled() {
        if let d = transport.getData(VC.INPUT.LG_SOUND_SYNC_ENABLE, length: 1),
           d.count >= 1 {
            let en = d[0] != 0
            DispatchQueue.main.async {
                self.lgSoundSyncEnabled = en
                self.lgSoundSyncSupported = true
            }
        }
    }

    private static func clampUserVolume(_ db: Float) -> Float {
        let clamped = max(USER_VOLUME_MIN_DB, min(USER_VOLUME_MAX_DB, db))
        return clamped == -0.0 ? 0.0 : clamped
    }

    // MARK: - Output Latency

    /// Read the latency status and option table (OUTPUT.LATENCY_STATUS and
    /// and 1).  A STALL on the status read means the firmware predates the
    /// setting, which hides the Settings section.
    func fetchOutputLatency() {
        guard let d = transport.getData(VC.OUTPUT.LATENCY_STATUS, length: UInt16(OUTPUT_LATENCY_STATUS_SIZE)),
              let status = OutputLatencyStatus.fromData(d) else {
            DispatchQueue.main.async { self.outputLatencySupported = false }
            return
        }
        let tableLen = UInt16(Int(status.optionCount) * OUTPUT_LATENCY_OPTION_SIZE)
        let options = transport.getData(VC.OUTPUT.LATENCY_OPTIONS, length: tableLen)
            .map(OutputLatencyOption.tableFromData)
        DispatchQueue.main.async {
            self.outputLatencyStatus = status
            if let options { self.outputLatencyOptions = options }
            self.outputLatencySupported = true
        }
    }

    /// Select a latency option.  The firmware restarts the outputs on its main loop,
    /// so the status reports `pending` until then; poll for that and
    /// re-read the table, whose effective values follow the new option.  Blocks:
    /// call off the main thread.
    func setOutputLatency(_ id: UInt8) {
        let generation = transport.generation
        transport.send(VC.OUTPUT.LATENCY, data: Data([id]))
        for _ in 0..<40 {
            Thread.sleep(forTimeInterval: 0.1)
            guard transport.generation == generation else { return }
            if let d = transport.getData(VC.OUTPUT.LATENCY_STATUS, length: UInt16(OUTPUT_LATENCY_STATUS_SIZE)),
               let st = OutputLatencyStatus.fromData(d), !st.pending { break }
        }
        fetchOutputLatency()
    }

    func setBypass(_ enabled: Bool) {
        self.bypass = enabled
        var val: UInt8 = enabled ? 1 : 0
        let data = Data(bytes: &val, count: 1)
        transport.send(VC.FILTER.EQ_BYPASS, data: data)
        recomputeMagnitudes(for: 0)
        recomputeMagnitudes(for: 1)
    }
    
    /// Reset all 10 PEQ bands of a single channel to flat.
    func clearChannelPEQ(_ ch: Int) {
        let defaultFilter = FilterParams(type: .flat, freq: 1000, q: 0.707, gain: 0)
        for b in 0..<10 {
            setFilter(ch: ch, band: b, p: defaultFilter)
        }
        recomputeMagnitudes(for: ch)
    }

    // MARK: - Loudness Compensation

    func setLoudness(_ enabled: Bool) {
        self.loudnessEnabled = enabled
        var val: UInt8 = enabled ? 1 : 0
        let data = Data(bytes: &val, count: 1)
        transport.send(VC.DYN.LOUDNESS_ENABLE, data: data)
    }

    func setLoudnessTreble(_ on: Bool) {
        self.loudness.trebleEnabled = on
        transport.send(VC.DYN.LOUDNESS_TREBLE, data: Data([on ? 1 : 0]))
    }

    func setLoudnessRef(_ spl: Float) {
        self.loudness.refSPL = spl
        var val = spl
        let data = Data(bytes: &val, count: 4)
        transport.send(VC.DYN.LOUDNESS_REF, data: data)
    }

    func setLoudnessIntensity(_ pct: Float) {
        self.loudness.intensity = pct
        var val = pct
        let data = Data(bytes: &val, count: 4)
        transport.send(VC.DYN.LOUDNESS_INTENSITY, data: data)
    }

    /// Sets the per-output loudness mask (V19+).  Bit k enables compensation on
    /// output channel k.  Sent as a 2-byte little-endian uint16; the firmware
    /// switches masks glitch-free from the next packet (no recompute or reset).
    func setLoudnessMask(_ mask: UInt16) {
        self.loudness.outputMask = mask
        let data = Data([UInt8(mask & 0xFF), UInt8(mask >> 8)])
        transport.send(VC.DYN.LOUDNESS_MASK, data: data)
    }

    /// Toggles a single output channel's bit in the loudness mask and pushes it.
    func setLoudnessOutputChannel(_ output: Int, enabled: Bool) {
        guard output >= 0, output < 16 else { return }
        var mask = loudness.outputMask
        if enabled { mask |= (UInt16(1) << output) } else { mask &= ~(UInt16(1) << output) }
        setLoudnessMask(mask)
    }

    // MARK: - Tone

    func setTone(_ enabled: Bool) {
        toneEnabled = enabled
        transport.send(VC.DYN.TONE_ENABLE, data: Data([enabled ? 1 : 0]))
    }

    /// Whose curves the knobs follow. The device keeps every knob's value.
    func setToneMode(_ mode: ToneMode) {
        tone.mode = mode
        transport.send(VC.DYN.TONE_MODE, data: Data([UInt8(mode.rawValue)]))
    }

    func setToneBass(_ db: Float) {
        let v = db.clamped(to: TONE_RANGE_DB); tone.bassDB = v
        sendFloatParamToDevice(VC.DYN.TONE_BASS, v)
    }

    func setToneTreble(_ db: Float) {
        let v = db.clamped(to: TONE_RANGE_DB); tone.trebleDB = v
        sendFloatParamToDevice(VC.DYN.TONE_TREBLE, v)
    }

    func setToneTilt(_ db: Float) {
        let v = db.clamped(to: TONE_RANGE_DB); tone.tiltDB = v
        sendFloatParamToDevice(VC.DYN.TONE_TILT, v)
    }

    /// Bit k runs the tone filters on output channel k.
    func setToneMask(_ mask: UInt16) {
        tone.outputMask = mask
        transport.send(VC.DYN.TONE_MASK, data: Data([UInt8(mask & 0xFF), UInt8(mask >> 8)]))
    }

    func setToneOutputChannel(_ output: Int, enabled: Bool) {
        guard output >= 0, output < 16 else { return }
        let bit = UInt16(1) << output
        setToneMask(enabled ? tone.outputMask | bit : tone.outputMask & ~bit)
    }

    // MARK: - Headphone Crossfeed

    func setCrossfeed(_ enabled: Bool) {
        self.crossfeedEnabled = enabled
        var val: UInt8 = enabled ? 1 : 0
        let data = Data(bytes: &val, count: 1)
        transport.send(VC.FX.CROSSFEED_ENABLE, data: data)
    }

    /// A preset has its own cutoff and level on the device, which keeps the
    /// custom ones (`crossfeed.freq`, `crossfeed.feed`) for when Custom is chosen.
    func setCrossfeedPreset(_ preset: Int) {
        self.crossfeed.preset = preset
        var val = UInt8(preset)
        let data = Data(bytes: &val, count: 1)
        transport.send(VC.FX.CROSSFEED_PRESET, data: data)
    }

    func setCrossfeedFreq(_ freq: Float) {
        self.crossfeed.freq = freq
        var val = freq
        let data = Data(bytes: &val, count: 4)
        transport.send(VC.FX.CROSSFEED_FREQ, data: data)
    }

    func setCrossfeedFeed(_ feed: Float) {
        self.crossfeed.feed = feed
        var val = feed
        let data = Data(bytes: &val, count: 4)
        transport.send(VC.FX.CROSSFEED_FEED, data: data)
    }

    func setCrossfeedITD(_ enabled: Bool) {
        self.crossfeed.itd = enabled
        var val: UInt8 = enabled ? 1 : 0
        let data = Data(bytes: &val, count: 1)
        transport.send(VC.FX.CROSSFEED_ITD, data: data)
    }

    /// Sets the crossfeed output-pair mask (V20+).  Bit p runs crossfeed on output
    /// pair p (outputs 2p / 2p+1).  Sent as a single byte; the firmware clamps it to
    /// the platform's valid pair bits and switches masks glitch-free (no recompute).
    func setCrossfeedMask(_ mask: UInt8) {
        self.crossfeed.outputMask = mask
        var val = mask
        let data = Data(bytes: &val, count: 1)
        transport.send(VC.FX.CROSSFEED_OUTPUTS, data: data)
    }

    /// Toggles a single output pair's bit in the crossfeed mask and pushes it.
    func setCrossfeedOutputPair(_ pair: Int, enabled: Bool) {
        guard pair >= 0, pair < 8 else { return }
        var mask = crossfeed.outputMask
        if enabled { mask |= (UInt8(1) << pair) } else { mask &= ~(UInt8(1) << pair) }
        setCrossfeedMask(mask)
    }

    // MARK: - Psychoacoustic Bass

    /// Device-only live send for a drag on any plain float parameter, the
    /// counterpart to `sendOutputGainToDevice` for the tool modules.  It
    /// transmits without publishing, so the gesture re-renders nothing; the
    /// matching `set*` commits once on release.  Clamping is the caller's, and
    /// the firmware clamps again regardless.
    func sendFloatParamToDevice(_ command: VendorCommand, _ value: Float, wValue: UInt16 = 0) {
        var v = value
        transport.send(command, value: wValue, data: Data(bytes: &v, count: 4))
    }

    func setPsybass(_ enabled: Bool) {
        self.psybassEnabled = enabled
        var val: UInt8 = enabled ? 1 : 0
        let data = Data(bytes: &val, count: 1)
        transport.send(VC.FX.PSYBASS_ENABLE, data: data)
    }

    func setPsybassCutoff(_ hz: Float) {
        self.psybass.cutoffHz = hz
        var val = hz
        let data = Data(bytes: &val, count: 4)
        transport.send(VC.FX.PSYBASS_CUTOFF, data: data)
    }

    func setPsybassHarmonics(_ db: Float) {
        self.psybass.harmonicsDB = db
        var val = db
        let data = Data(bytes: &val, count: 4)
        transport.send(VC.FX.PSYBASS_HARMONICS, data: data)
    }

    func setPsybassDrive(_ db: Float) {
        self.psybass.driveDB = db
        var val = db
        let data = Data(bytes: &val, count: 4)
        transport.send(VC.FX.PSYBASS_DRIVE, data: data)
    }

    func setPsybassCharacter(_ pct: Float) {
        self.psybass.characterPct = pct
        var val = pct
        let data = Data(bytes: &val, count: 4)
        transport.send(VC.FX.PSYBASS_CHARACTER, data: data)
    }

    func setPsybassOriginal(_ db: Float) {
        self.psybass.originalDB = db
        var val = db
        let data = Data(bytes: &val, count: 4)
        transport.send(VC.FX.PSYBASS_ORIGINAL, data: data)
    }

    /// Sets the per-output psybass mask.  Bit k processes output channel k; sent
    /// as a 2-byte little-endian uint16.  The firmware switches masks glitch-free
    /// from the next packet (no recompute) and clears skipped outputs' state.
    func setPsybassMask(_ mask: UInt16) {
        self.psybass.outputMask = mask
        let data = Data([UInt8(mask & 0xFF), UInt8(mask >> 8)])
        transport.send(VC.FX.PSYBASS_MASK, data: data)
    }

    /// Toggles a single output channel's bit in the psybass mask and pushes it.
    func setPsybassOutputChannel(_ output: Int, enabled: Bool) {
        guard output >= 0, output < 16 else { return }
        var mask = psybass.outputMask
        if enabled { mask |= (UInt16(1) << output) } else { mask &= ~(UInt16(1) << output) }
        setPsybassMask(mask)
    }

    // MARK: - Subharmonic Synthesizer

    // Every SET is fire-and-forget and updates app state first, exactly like
    // psybass.  What differs is the headroom: the effect can add gain, and the
    // firmware recomputes an exact worst-case figure on every 0x1A GET, so each
    // SET is followed by a re-read rather than an app-side estimate.

    func setSubharm(_ enabled: Bool) {
        self.subharmEnabled = enabled
        var val: UInt8 = enabled ? 1 : 0
        let data = Data(bytes: &val, count: 1)
        transport.send(VC.FX.SUBHARM_ENABLE, data: data)
        fetchSubharmHeadroomAsync()
    }

    func setSubharmLow(_ db: Float) {
        self.subharm.lowDB = db
        var val = db
        let data = Data(bytes: &val, count: 4)
        transport.send(VC.FX.SUBHARM_LOW, data: data)
        fetchSubharmHeadroomAsync()
    }

    func setSubharmHigh(_ db: Float) {
        self.subharm.highDB = db
        var val = db
        let data = Data(bytes: &val, count: 4)
        transport.send(VC.FX.SUBHARM_HIGH, data: data)
        fetchSubharmHeadroomAsync()
    }

    func setSubharmTop(_ db: Float) {
        self.subharm.topDB = db
        var val = db
        let data = Data(bytes: &val, count: 4)
        transport.send(VC.FX.SUBHARM_TOP, data: data)
        fetchSubharmHeadroomAsync()
    }

    func setSubharmBoost(_ db: Float) {
        self.subharm.boostDB = db
        var val = db
        let data = Data(bytes: &val, count: 4)
        transport.send(VC.FX.SUBHARM_BOOST, data: data)
        fetchSubharmHeadroomAsync()
    }

    /// Sets the per-output subharm mask.  Bit k processes output channel k, sent
    /// as a 2-byte little-endian uint16.  The firmware switches masks from the
    /// next audio packet with no coefficient recompute, clearing skipped
    /// outputs' state so re-enabling one is transient-free.  The headroom figure
    /// does not depend on the mask, so this SET needs no re-read.
    func setSubharmMask(_ mask: UInt16) {
        self.subharm.outputMask = mask
        let data = Data([UInt8(mask & 0xFF), UInt8(mask >> 8)])
        transport.send(VC.FX.SUBHARM_MASK, data: data)
    }

    /// Toggles a single output channel's bit in the subharm mask and pushes it.
    func setSubharmOutputChannel(_ output: Int, enabled: Bool) {
        guard output >= 0, output < 16 else { return }
        var mask = subharm.outputMask
        if enabled { mask |= (UInt16(1) << output) } else { mask &= ~(UInt16(1) << output) }
        setSubharmMask(mask)
    }

    /// Reads the worst-case gain of the live configuration (0 dB while disabled).
    /// Computed by the firmware on each GET, so it can never lag a coefficient
    /// recompute that a SET just triggered.
    func fetchSubharmHeadroom() {
        if let d = transport.getData(VC.FX.SUBHARM_HEADROOM, length: 4), d.count >= 4 {
            let val = d.withUnsafeBytes { $0.load(as: Float.self) }
            DispatchQueue.main.async {
                if abs(self.subharm.headroomDB - val) > 0.001 { self.subharm.headroomDB = val }
            }
        }
    }

    /// Re-reads the headroom off the main thread.  Called after every SET that
    /// can change it; the USB serial queue orders the GET behind the SET, so the
    /// figure always reflects the value just written.
    private func fetchSubharmHeadroomAsync() {
        guard firmwareSupportsSubharm else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.fetchSubharmHeadroom()
        }
    }

    // MARK: Selectivity, ceiling, pair link, solo and meter (V30)

    /// Selectivity mode (0 all, 1 percussive, 2 sustained).  The firmware clamps
    /// anything above 2, so the app clamps to the same range rather than relying
    /// on a read-back.
    func setSubharmSelectMode(_ mode: Int) {
        let clamped = min(max(mode, SUBHARM_SELECT_ALL), SUBHARM_SELECT_SUSTAINED)
        self.subharm.selectMode = clamped
        var val = UInt8(clamped)
        let data = Data(bytes: &val, count: 1)
        transport.send(VC.FX.SUBHARM_SELECT, data: data)
        fetchSubharmHeadroomAsync()
    }

    func setSubharmSelectDepth(_ pct: Float) {
        self.subharm.selectDepthPct = pct
        var val = pct
        let data = Data(bytes: &val, count: 4)
        transport.send(VC.FX.SUBHARM_DEPTH, data: data)
        fetchSubharmHeadroomAsync()
    }

    func setSubharmSelectHold(_ ms: Float) {
        self.subharm.selectHoldMs = ms
        var val = ms
        let data = Data(bytes: &val, count: 4)
        transport.send(VC.FX.SUBHARM_HOLD, data: data)
        fetchSubharmHeadroomAsync()
    }

    /// Sub ceiling in dBFS; 0 turns the limiter off.  It bounds the sub before it
    /// is mixed in, so the firmware's headroom figure drops to whatever the
    /// ceiling allows - which is why this SET re-reads it like a level does.
    func setSubharmCeiling(_ dbfs: Float) {
        self.subharm.ceilingDB = dbfs
        var val = dbfs
        let data = Data(bytes: &val, count: 4)
        transport.send(VC.FX.SUBHARM_CEILING, data: data)
        fetchSubharmHeadroomAsync()
    }

    /// Link each output pair to its mono sum.  Read live each packet by the
    /// firmware, so there is no recompute and the headroom cannot change: a
    /// mono sum is never larger than the louder of the two channels.
    func setSubharmLinkPairs(_ linked: Bool) {
        self.subharm.linkPairs = linked
        var val: UInt8 = linked ? 1 : 0
        let data = Data(bytes: &val, count: 1)
        transport.send(VC.FX.SUBHARM_LINK, data: data)
    }

    /// Solo the synthesized sub on the masked outputs.  Runtime only: it is not
    /// on the wire and not in any preset, so the app has to read it back with
    /// 0x2D rather than expecting it from `fetchAllParams`, and clears it when
    /// the window closes so a device is never left playing without program.
    func setSubharmSolo(_ solo: Bool) {
        self.subharm.solo = solo
        var val: UInt8 = solo ? 1 : 0
        let data = Data(bytes: &val, count: 1)
        transport.send(VC.FX.SUBHARM_SOLO, data: data)
    }

    func fetchSubharmSolo() {
        if let d = transport.getData(VC.FX.SUBHARM_SOLO, length: 1), !d.isEmpty {
            let val = d[0] != 0
            DispatchQueue.main.async { self.subharm.solo = val }
        }
    }

    /// Reads the per-output sub meter: one uint16 LE per output channel on the
    /// same 0..32767 scale as the status peaks, normalized here so it drives the
    /// same meter widget.  A short read is kept rather than discarded, since the
    /// entries that did arrive are still valid.
    func fetchSubharmMeter() {
        let want = numOutputChannels
        guard want > 0 else { return }
        guard let d = transport.pollData(VC.FX.SUBHARM_METER, length: UInt16(want * 2)), d.count >= 2 else { return }
        var levels: [Float] = []
        levels.reserveCapacity(min(want, d.count / 2))
        for i in 0..<min(want, d.count / 2) {
            let raw = UInt16(d[i * 2]) | (UInt16(d[i * 2 + 1]) << 8)
            levels.append(Float(raw) / SUBHARM_METER_FULL_SCALE)
        }
        DispatchQueue.main.async { self.subharm.meter.levels = levels }
    }

    /// Reads back the two subharm values the bulk image does not carry: solo,
    /// which is runtime-only, and the headroom, which the firmware derives.
    /// Called when the subharm window opens.
    func fetchSubharmRuntimeState() {
        guard firmwareSupportsSubharm else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            self.fetchSubharmHeadroom()
            if self.firmwareSupportsSubharmExtended { self.fetchSubharmSolo() }
        }
    }

    // MARK: - Tube Modeller (V31, cmds 0x3E/0x3F)

    // One indexed SET/GET pair carries all fourteen parameters as float32, the
    // bools, mask and enums included.  Every SET is fire-and-forget and updates
    // app state first; the app clamps exactly as the firmware does, and mirrors
    // the two cross-field rules (a type loads its row, a character edit drops the
    // type to Custom) because the firmware's notifications for our own writes are
    // filtered out as HOST-sourced and would never correct us.

    private func sendTubeParam(_ index: UInt16, _ value: Float) {
        guard Int(index) < Self.tubeCommands.count else { return }
        var val = value
        transport.send(Self.tubeCommands[Int(index)], data: Data(bytes: &val, count: 4))
    }

    /// One command per tube parameter, indexed by TUBE_PARAM_*.  1.1.6 picked
    /// the parameter with wValue; 1.1.7 gives each its own command.
    static let tubeCommands: [VendorCommand] = [
        VC.FX.TUBE_ENABLE, VC.FX.TUBE_OUTPUT_MASK, VC.FX.TUBE_TYPE, VC.FX.TUBE_DRIVE,
        VC.FX.TUBE_BIAS, VC.FX.TUBE_ASYM, VC.FX.TUBE_HARDNESS, VC.FX.TUBE_SAG,
        VC.FX.TUBE_RECTIFIER, VC.FX.TUBE_XFMR_ENABLE, VC.FX.TUBE_XFMR_DAMPING,
        VC.FX.TUBE_XFMR_RES, VC.FX.TUBE_MIX, VC.FX.TUBE_TRIM,
    ]

    private static func clampTube(_ v: Float, _ lo: Float, _ hi: Float) -> Float {
        min(max(v, lo), hi)
    }

    /// Device-only live send for a drag, mirroring `sendOutputGainToDevice`.
    /// It clamps and transmits but publishes nothing, so a gesture never
    /// re-renders the window; `ParameterRow` commits once on release through
    /// the matching `setTube*`.
    func sendTubeParamToDevice(_ index: UInt16, _ value: Float, _ lo: Float, _ hi: Float) {
        sendTubeParam(index, Self.clampTube(value, lo, hi))
    }

    func setTube(_ enabled: Bool) {
        self.tubeEnabled = enabled
        sendTubeParam(TUBE_PARAM_ENABLED, enabled ? 1 : 0)
    }

    /// Sets the per-output mask.  The firmware reads it live each packet with no
    /// recompute, and resets a masked-off output's state so it re-enters cleanly.
    func setTubeMask(_ mask: UInt16) {
        self.tube.outputMask = mask
        sendTubeParam(TUBE_PARAM_OUTPUT_MASK, Float(mask))
    }

    func setTubeOutputChannel(_ output: Int, enabled: Bool) {
        guard output >= 0, output < 16 else { return }
        var mask = tube.outputMask
        if enabled { mask |= (UInt16(1) << output) } else { mask &= ~(UInt16(1) << output) }
        setTubeMask(mask)
    }

    /// Selects a tube style.  1..16 copies that row into the four character
    /// knobs; 0 (Custom) leaves them where they are.
    func setTubeType(_ type: Int) {
        let t = min(max(type, TUBE_TYPE_CUSTOM), TUBE_TYPE_MAX)
        self.tube.type = t
        if t < TUBE_TYPE_ROWS.count, let row = TUBE_TYPE_ROWS[t] {
            self.tube.biasPct = row.biasPct
            self.tube.asymDB = row.asymDB
            self.tube.hardnessPct = row.hardnessPct
            self.tube.sagPct = row.sagPct
        }
        sendTubeParam(TUBE_PARAM_TUBE_TYPE, Float(t))
    }

    func setTubeDrive(_ db: Float) {
        let v = Self.clampTube(db, TUBE_DRIVE_MIN, TUBE_DRIVE_MAX)
        self.tube.driveDB = v
        sendTubeParam(TUBE_PARAM_DRIVE_DB, v)
    }

    /// Shared by the four character knobs.  Only a real change drops the type
    /// to Custom, matching the firmware: re-sending the stored value keeps it.
    private func setTubeCharacter(_ index: UInt16, _ value: Float,
                                  _ lo: Float, _ hi: Float,
                                  _ field: ReferenceWritableKeyPath<TubeParameters, Float>) {
        let v = Self.clampTube(value, lo, hi)
        if tube[keyPath: field] != v {
            tube[keyPath: field] = v
            self.tube.type = TUBE_TYPE_CUSTOM
        }
        sendTubeParam(index, v)
    }

    func setTubeBias(_ pct: Float) {
        setTubeCharacter(TUBE_PARAM_BIAS_PCT, pct, TUBE_BIAS_MIN, TUBE_BIAS_MAX, \.biasPct)
    }

    func setTubeAsym(_ db: Float) {
        setTubeCharacter(TUBE_PARAM_ASYM_DB, db, TUBE_ASYM_MIN, TUBE_ASYM_MAX, \.asymDB)
    }

    func setTubeHardness(_ pct: Float) {
        setTubeCharacter(TUBE_PARAM_HARDNESS_PCT, pct, TUBE_HARDNESS_MIN, TUBE_HARDNESS_MAX, \.hardnessPct)
    }

    func setTubeSag(_ pct: Float) {
        setTubeCharacter(TUBE_PARAM_SAG_PCT, pct, TUBE_SAG_MIN, TUBE_SAG_MAX, \.sagPct)
    }

    func setTubeRectifier(_ rect: Int) {
        let r = min(max(rect, TUBE_RECT_SOLID_STATE), TUBE_RECT_MAX)
        self.tube.rectifier = r
        sendTubeParam(TUBE_PARAM_RECTIFIER, Float(r))
    }

    func setTubeXfmr(_ enabled: Bool) {
        self.tube.xfmrEnabled = enabled
        sendTubeParam(TUBE_PARAM_XFMR_ENABLED, enabled ? 1 : 0)
    }

    func setTubeXfmrDamping(_ df: Float) {
        let v = Self.clampTube(df, TUBE_XFMR_DAMPING_MIN, TUBE_XFMR_DAMPING_MAX)
        self.tube.xfmrDamping = v
        sendTubeParam(TUBE_PARAM_XFMR_DAMPING, v)
    }

    func setTubeXfmrRes(_ hz: Float) {
        let v = Self.clampTube(hz, TUBE_XFMR_RES_MIN, TUBE_XFMR_RES_MAX)
        self.tube.xfmrResHz = v
        sendTubeParam(TUBE_PARAM_XFMR_RES_HZ, v)
    }

    func setTubeMix(_ pct: Float) {
        let v = Self.clampTube(pct, TUBE_MIX_MIN, TUBE_MIX_MAX)
        self.tube.mixPct = v
        sendTubeParam(TUBE_PARAM_MIX_PCT, v)
    }

    func setTubeTrim(_ db: Float) {
        let v = Self.clampTube(db, TUBE_TRIM_MIN, TUBE_TRIM_MAX)
        self.tube.trimDB = v
        sendTubeParam(TUBE_PARAM_TRIM_DB, v)
    }

    // MARK: - Output Limiter (V32, cmd 0x81)

    // One command per parameter (DYN.LIMITER_*), wValue = output (0xFF = all
    // on a SET), float32 payload.  SETs are fire-and-forget and update app state first, clamped
    // and rounded exactly as the firmware does, because notifications for our
    // own writes are filtered out and would never correct us.
    //
    // Linked outputs are ganged by the firmware (spec §2.2): one SET reaches
    // the whole group, and a joining output adopts the group's settings.  The
    // app mirrors that through `LimiterGang` so it shows what the device holds.

    private func sendLimiterParam(output: UInt8, _ index: UInt8, _ value: Float) {
        guard Int(index) < Self.limiterCommands.count else { return }
        var val = value
        transport.send(Self.limiterCommands[Int(index)], value: UInt16(output),
                       data: Data(bytes: &val, count: 4))
    }

    /// One command per limiter parameter, indexed by LIMITER_PARAM_*, each
    /// addressed by output (0xFF = all, SET only).
    static let limiterCommands: [VendorCommand] = [
        VC.DYN.LIMITER_ENABLE, VC.DYN.LIMITER_THRESHOLD, VC.DYN.LIMITER_RELEASE, VC.DYN.LIMITER_LINK_GROUP,
    ]

    static func clampLimiterThreshold(_ db: Float) -> Float {
        min(max(db, LIMITER_THRESHOLD_MIN), LIMITER_THRESHOLD_MAX)
    }

    static func clampLimiterRelease(_ ms: Float) -> Float {
        min(max(ms, LIMITER_RELEASE_MIN), LIMITER_RELEASE_MAX)
    }

    /// The firmware rounds to the nearest group after clamping.
    static func clampLimiterLinkGroup(_ group: Int) -> Int {
        min(max(group, 0), LIMITER_LINK_GROUP_MAX)
    }

    private func isLimiterOutput(_ output: Int) -> Bool {
        output >= 0 && output < min(numOutputChannels, limiter.outputs.count)
    }

    /// Device-only live send for a threshold or release drag.  Publishes
    /// nothing; `ParameterRow` commits once on release through the setter.
    func sendLimiterParamToDevice(output: Int, _ index: UInt8, _ value: Float) {
        guard isLimiterOutput(output) else { return }
        let v = index == LIMITER_PARAM_RELEASE_MS ? Self.clampLimiterRelease(value)
                                                  : Self.clampLimiterThreshold(value)
        sendLimiterParam(output: UInt8(output), index, v)
    }

    /// Mirrors an enable, threshold or release SET: it reaches the whole
    /// group of a linked output.  Published once, as a single array write.
    private func editLimiterGanged(_ output: Int, _ change: (inout LimiterOutputSettings) -> Void) {
        var outs = limiter.outputs
        LimiterGang.edit(output, in: &outs, count: numOutputChannels, change)
        limiter.outputs = outs
    }

    func setLimiterEnabled(output: Int, _ enabled: Bool) {
        guard isLimiterOutput(output) else { return }
        editLimiterGanged(output) { $0.enabled = enabled }
        sendLimiterParam(output: UInt8(output), LIMITER_PARAM_ENABLED, enabled ? 1 : 0)
    }

    func setLimiterThreshold(output: Int, _ db: Float) {
        guard isLimiterOutput(output), !db.isNaN else { return }
        let v = Self.clampLimiterThreshold(db)
        editLimiterGanged(output) { $0.thresholdDB = v }
        sendLimiterParam(output: UInt8(output), LIMITER_PARAM_THRESHOLD_DB, v)
    }

    func setLimiterRelease(output: Int, _ ms: Float) {
        guard isLimiterOutput(output), !ms.isNaN else { return }
        let v = Self.clampLimiterRelease(ms)
        editLimiterGanged(output) { $0.releaseMs = v }
        sendLimiterParam(output: UInt8(output), LIMITER_PARAM_RELEASE_MS, v)
    }

    /// Joining a group adopts the settings of its lowest-numbered existing
    /// member; the first member keeps its own, and leaving keeps the current
    /// ones.
    func setLimiterLinkGroup(output: Int, _ group: Int) {
        guard isLimiterOutput(output) else { return }
        let g = Self.clampLimiterLinkGroup(group)
        var outs = limiter.outputs
        LimiterGang.setGroup(output, g, in: &outs, count: numOutputChannels)
        limiter.outputs = outs
        sendLimiterParam(output: UInt8(output), LIMITER_PARAM_LINK_GROUP, Float(g))
    }

    /// Puts outputs back to exact per-output settings, for a preset-file
    /// import.  Ganging would otherwise scramble a plain
    /// write-each-field pass: a threshold written to an output still in its old
    /// group would spread to that group.  So the targets leave their groups
    /// first, take their own values unlinked, then rejoin in ascending order,
    /// which makes the lowest member of each group its leader, as the firmware
    /// does.  Enable is written last so a limiter engages on its new threshold.
    func applyLimiterSettings(_ targets: [Int: LimiterOutputSettings]) {
        let outs = targets.keys.filter(isLimiterOutput).sorted()
        for k in outs where limiter.outputs[k].linkGroup != 0 {
            setLimiterLinkGroup(output: k, 0)
        }
        for k in outs {
            let t = targets[k]!
            setLimiterThreshold(output: k, t.thresholdDB)
            setLimiterRelease(output: k, t.releaseMs)
            setLimiterEnabled(output: k, t.enabled)
        }
        for k in outs where targets[k]!.linkGroup != 0 {
            setLimiterLinkGroup(output: k, targets[k]!.linkGroup)
        }
    }

    /// Writes one output's settings to every output with a single SET per
    /// parameter (output 0xFF), which is what the firmware's all-outputs form
    /// is for.  The link group is left alone: copying it would link every
    /// output into one group.  Every output gets the same values, so groups
    /// stay ganged without any mirroring.
    func copyLimiterToAllOutputs(from output: Int) {
        guard isLimiterOutput(output) else { return }
        let src = limiter.outputs[output]
        var outs = limiter.outputs
        for k in 0..<min(numOutputChannels, outs.count) {
            outs[k].enabled = src.enabled
            outs[k].thresholdDB = src.thresholdDB
            outs[k].releaseMs = src.releaseMs
        }
        limiter.outputs = outs
        sendLimiterParam(output: LIMITER_ALL_OUTPUTS, LIMITER_PARAM_THRESHOLD_DB, src.thresholdDB)
        sendLimiterParam(output: LIMITER_ALL_OUTPUTS, LIMITER_PARAM_RELEASE_MS, src.releaseMs)
        sendLimiterParam(output: LIMITER_ALL_OUTPUTS, LIMITER_PARAM_ENABLED, src.enabled ? 1 : 0)
    }

    /// Switches every output's limiter on or off with one all-outputs SET.
    func setLimiterEnabledOnAll(_ enabled: Bool) {
        guard firmwareSupportsLimiter else { return }
        var outs = limiter.outputs
        for k in 0..<min(numOutputChannels, outs.count) { outs[k].enabled = enabled }
        limiter.outputs = outs
        sendLimiterParam(output: LIMITER_ALL_OUTPUTS, LIMITER_PARAM_ENABLED, enabled ? 1 : 0)
    }

    /// Sets the link group of every output at once, one SET each, in ascending
    /// order, so each group's lowest output keeps its settings and the rest
    /// adopt them.  `groups` shorter than the output count leaves the rest
    /// unlinked.
    func setLimiterLinkGroups(_ groups: [Int]) {
        for k in 0..<min(numOutputChannels, limiter.outputs.count) {
            setLimiterLinkGroup(output: k, k < groups.count ? groups[k] : 0)
        }
    }

    /// Polls the gain-reduction meter (0x80) when `meter` is set, and clears
    /// it once otherwise.  Called from the shared poll timer, off the main
    /// thread.  Publishes only what changed.
    func pollLimiter(meter: Bool) {
        guard firmwareSupportsLimiter else { return }
        let want = numOutputChannels
        guard want > 0 else { return }
        guard meter else {
            // Nothing can be limiting; clear the bars once rather than polling.
            DispatchQueue.main.async {
                if self.limiter.meter.reductionDB.contains(where: { $0 != 0 }) {
                    self.limiter.meter.reductionDB = []
                }
            }
            return
        }
        guard let d = transport.pollData(VC.DYN.LIMITER_METERS, length: UInt16(want * 2)), d.count >= 2 else { return }
        var gr: [Float] = []
        gr.reserveCapacity(min(want, d.count / 2))
        for i in 0..<min(want, d.count / 2) {
            let raw = UInt16(d[i * 2]) | (UInt16(d[i * 2 + 1]) << 8)
            gr.append(Float(raw) / 100)
        }
        DispatchQueue.main.async {
            if self.limiter.meter.reductionDB != gr { self.limiter.meter.reductionDB = gr }
        }
    }

    // MARK: - Stereo Upmixer v2 (wire V35, FX 0x80-0x83 / 0x90-0xA1)

    /// One command per upmixer parameter, indexed by UPMIX_PARAM_* (RP2350 only).
    /// Every one is addressed by profile (wValue 0 or 1).
    static let upmixCommands: [VendorCommand] = [
        VC.FX.UPMIX_ENABLE, VC.FX.UPMIX_CENTER_MODE, VC.FX.UPMIX_SURROUND_MODE, VC.FX.UPMIX_STRENGTH,
        VC.FX.UPMIX_CENTER_WIDTH, VC.FX.UPMIX_THRESHOLD, VC.FX.UPMIX_ATTACK, VC.FX.UPMIX_RELEASE,
        VC.FX.UPMIX_DET_HPF, VC.FX.UPMIX_SUR_DELAY, VC.FX.UPMIX_SUR_HPF, VC.FX.UPMIX_SUR_LPF,
        VC.FX.UPMIX_DECORR, VC.FX.UPMIX_PRESENCE, VC.FX.UPMIX_SOURCE_A, VC.FX.UPMIX_SOURCE_B,
        VC.FX.UPMIX_ACTIVE_COUNTS, VC.FX.UPMIX_BACK_OFFSET,
    ]

    /// Sends one upmix parameter of `profile` as a 4-byte LE float. Preferred
    /// for live sliders: no read-modify-write race with other controllers.
    private func sendUpmixParam(_ profile: Int, _ paramId: UInt16, _ value: Float) {
        guard Int(paramId) < Self.upmixCommands.count, (0..<UPMIX_NUM_PROFILES).contains(profile) else { return }
        var v = value
        transport.send(Self.upmixCommands[Int(paramId)], value: UInt16(profile), data: Data(bytes: &v, count: 4))
    }

    /// Device-only send for a slider drag; the model is written on release.
    func sendUpmixParamToDevice(_ index: UInt16, _ value: Float, profile: Int = 0) {
        sendUpmixParam(profile, index, value)
    }

    /// Edits the local copy of a profile, then sends one parameter.
    private func setUpmix(_ profile: Int, _ paramId: UInt16, _ value: Float,
                          _ change: (inout UpmixProfile) -> Void) {
        guard upmix.profiles.indices.contains(profile) else { return }
        change(&upmix.profiles[profile])
        sendUpmixParam(profile, paramId, value)
    }

    func setUpmixEnabled(_ enabled: Bool, profile: Int = 0) {
        setUpmix(profile, UPMIX_PARAM_ENABLED, enabled ? 1 : 0) { $0.enabled = enabled }
    }
    func setUpmixCenterMode(_ mode: Int, profile: Int = 0) {
        setUpmix(profile, UPMIX_PARAM_CENTER_MODE, Float(mode)) { $0.centerMode = mode }
    }
    func setUpmixSurroundMode(_ mode: Int, profile: Int = 0) {
        setUpmix(profile, UPMIX_PARAM_SURROUND_MODE, Float(mode)) { $0.surroundMode = mode }
    }
    func setUpmixStrength(_ pct: Float, profile: Int = 0) {
        setUpmix(profile, UPMIX_PARAM_STRENGTH, pct) { $0.strengthPct = pct }
    }
    func setUpmixCenterWidth(_ pct: Float, profile: Int = 0) {
        setUpmix(profile, UPMIX_PARAM_CENTER_WIDTH, pct) { $0.centerWidthPct = pct }
    }
    func setUpmixThreshold(_ pct: Float, profile: Int = 0) {
        setUpmix(profile, UPMIX_PARAM_THRESHOLD, pct) { $0.thresholdPct = pct }
    }
    func setUpmixAttack(_ ms: Float, profile: Int = 0) {
        setUpmix(profile, UPMIX_PARAM_ATTACK, ms) { $0.attackMs = ms }
    }
    func setUpmixRelease(_ ms: Float, profile: Int = 0) {
        setUpmix(profile, UPMIX_PARAM_RELEASE, ms) { $0.releaseMs = ms }
    }
    func setUpmixDetectorHpf(_ hz: Float, profile: Int = 0) {
        setUpmix(profile, UPMIX_PARAM_DET_HPF, hz) { $0.detectorHpfHz = hz }
    }
    func setUpmixSurroundDelay(_ ms: Float, profile: Int = 0) {
        setUpmix(profile, UPMIX_PARAM_SUR_DELAY, ms) { $0.surroundDelayMs = ms }
    }
    func setUpmixSurroundHpf(_ hz: Float, profile: Int = 0) {
        setUpmix(profile, UPMIX_PARAM_SUR_HPF, hz) { $0.surroundHpfHz = hz }
    }
    func setUpmixSurroundLpf(_ hz: Float, profile: Int = 0) {
        setUpmix(profile, UPMIX_PARAM_SUR_LPF, hz) { $0.surroundLpfHz = hz }
    }
    func setUpmixDecorr(_ pct: Float, profile: Int = 0) {
        setUpmix(profile, UPMIX_PARAM_DECORR, pct) { $0.decorrPct = pct }
    }
    /// The device stores presence in 0.5 dB steps; the local copy keeps the
    /// rounded value so it matches what a read-back would return.
    func setUpmixPresence(_ db: Float, profile: Int = 0) {
        let q = (db * 2).rounded() / 2
        setUpmix(profile, UPMIX_PARAM_PRESENCE, q) { $0.presenceDB = q }
    }
    func setUpmixSourceA(_ ch: Int, profile: Int = 0) {
        setUpmix(profile, UPMIX_PARAM_SRC_A, Float(ch)) { $0.srcA = ch }
    }
    func setUpmixSourceB(_ ch: Int, profile: Int = 0) {
        setUpmix(profile, UPMIX_PARAM_SRC_B, Float(ch)) { $0.srcB = ch }
    }
    func setUpmixActiveCounts(_ mask: UInt8, profile: Int = 0) {
        let m = mask & UPMIX_COUNTS_MASK
        setUpmix(profile, UPMIX_PARAM_ACTIVE_COUNTS, Float(m)) { $0.activeCounts = m }
    }
    func setUpmixBackOffset(_ ms: Float, profile: Int = 0) {
        let c = min(max(ms, UPMIX_BACK_OFFSET_MIN), UPMIX_BACK_OFFSET_MAX)
        setUpmix(profile, UPMIX_PARAM_BACK_OFFSET, c) { $0.backOffsetMs = c }
    }

    /// Routes generated channel `g` of `profile` (FX.UPMIX_ROUTE). Bits above
    /// the device's output count are dropped: the firmware refuses them.
    func setUpmixRoute(_ g: Int, _ route: UpmixRoute, profile: Int = 0) {
        guard upmix.profiles.indices.contains(profile), (0..<UPMIX_NUM_GEN).contains(g) else { return }
        var r = route
        r.outMask &= UInt16((1 << numOutputChannels) - 1)
        r.trimQ1 = min(max(r.trimQ1, UPMIX_TRIM_MIN_Q1), UPMIX_TRIM_MAX_Q1)
        upmix.profiles[profile].routes[g] = r
        transport.send(VC.FX.UPMIX_ROUTE, value: UInt16(profile << 8 | g), data: UpmixProfile.routePacket(r))
    }

    /// Writes a whole profile in two transfers (template or preset apply). The
    /// extension goes first so a profile being switched on already has its
    /// sources and routes when the base packet's enable lands.
    func applyUpmixProfile(_ p: UpmixProfile, profile: Int) {
        guard upmix.profiles.indices.contains(profile) else { return }
        var q = p
        for g in q.routes.indices { q.routes[g].outMask &= UInt16((1 << numOutputChannels) - 1) }
        upmix.profiles[profile] = q
        transport.send(VC.FX.UPMIX_CONFIG_EXT, value: UInt16(profile), data: q.extPacket)
        transport.send(VC.FX.UPMIX_CONFIG, value: UInt16(profile), data: q.basePacket)
    }

    /// Reads both profiles (base and extension, four transfers) and publishes
    /// them. The bulk parse also keeps them current.
    func fetchUpmixConfig() {
        var read: [UpmixProfile] = []
        for p in 0..<UPMIX_NUM_PROFILES {
            guard let base = transport.getData(VC.FX.UPMIX_CONFIG, value: UInt16(p), length: UInt16(UPMIX_CONFIG_PACKET_SIZE)),
                  let ext = transport.getData(VC.FX.UPMIX_CONFIG_EXT, value: UInt16(p), length: UInt16(UPMIX_CONFIG_EXT_SIZE))
            else { return }
            var prof = UpmixProfile()
            prof.decodeBase(base)
            prof.decodeExt(ext)
            read.append(prof)
        }
        DispatchQueue.main.async {
            if self.upmix.profiles != read { self.upmix.profiles = read }
        }
    }

    /// Polls the 32-byte UpmixStatus telemetry (v2 spec §7.4). Called from the
    /// shared poll timer only while the upmixer window is open.
    func fetchUpmixStatus() {
        guard let d = transport.pollData(VC.FX.UPMIX_STATUS, length: UPMIX_STATUS_SIZE),
              d.count >= Int(UPMIX_STATUS_SIZE) else { return }
        func u16(_ o: Int) -> UInt16 { UInt16(d[d.startIndex + o]) | UInt16(d[d.startIndex + o + 1]) << 8 }
        let active = d[d.startIndex] != 0
        let parked = d[d.startIndex + 1]
        let corr = Int16(bitPattern: u16(2))
        let balance = Int16(bitPattern: u16(4))
        let centerGain = u16(6), lsGain = u16(8), rsGain = u16(10)
        let profRaw = d[d.startIndex + 16]
        let clip = d[d.startIndex + 17]
        let peaks = (0..<UPMIX_NUM_GEN).map { Float(u16(18 + 2 * $0)) / 32767.0 }
        DispatchQueue.main.async {
            let t = self.upmix.telemetry
            t.active = active
            t.parkedReason = parked
            t.corr = Float(corr) / 16384.0              // Q14, [-1, +1]
            t.balance = Float(balance) / 16384.0        // Q14, 0..1
            t.centerGain = Float(centerGain) / 32767.0  // Q15, 0..1
            t.lsGain = Float(lsGain) / 32767.0
            t.rsGain = Float(rsGain) / 32767.0
            let prof: Int? = profRaw == 0xFF ? nil : Int(profRaw)
            if t.activeProfile != prof { t.activeProfile = prof }
            if t.genClip != clip { t.genClip = clip }
            t.genPeak = peaks
        }
    }

    // MARK: - Stereo Spatializer (wire V36, FX 0xB0-0xBA)

    func setSpatialEnabled(_ enabled: Bool) {
        spatialEnabled = enabled
        transport.send(VC.FX.SPATIAL_ENABLE, data: Data([enabled ? 1 : 0]))
    }

    func setSpatialMode(_ mode: Int) {
        spatial.mode = mode
        transport.send(VC.FX.SPATIAL_MODE, data: Data([UInt8(clamping: mode)]))
    }

    /// The firmware masks the pair mask to its own pair count.
    func setSpatialPairMask(_ mask: UInt8) {
        let m = mask & UInt8((1 << numOutputSlots) - 1)
        spatial.pairMask = m
        transport.send(VC.FX.SPATIAL_PAIRS, data: Data([m]))
    }

    func setSpatialPair(_ pair: Int, enabled: Bool) {
        guard pair >= 0, pair < 8 else { return }
        var m = spatial.pairMask
        if enabled { m |= UInt8(1) << pair } else { m &= ~(UInt8(1) << pair) }
        setSpatialPairMask(m)
    }

    /// Float parameter commands, clamped here as the firmware clamps them, so
    /// the local copy matches a read-back.
    func setSpatialWidth(_ v: Float) {
        let c = v.clamped(to: SPATIAL_WIDTH_RANGE); spatial.widthPct = c
        sendFloatParamToDevice(VC.FX.SPATIAL_WIDTH, c)
    }
    func setSpatialBassWidth(_ v: Float) {
        let c = v.clamped(to: SPATIAL_WIDTH_RANGE); spatial.bassWidthPct = c
        sendFloatParamToDevice(VC.FX.SPATIAL_BASS_WIDTH, c)
    }
    func setSpatialShelf(_ v: Float) {
        let c = v.clamped(to: SPATIAL_SHELF_RANGE); spatial.shelfHz = c
        sendFloatParamToDevice(VC.FX.SPATIAL_SHELF, c)
    }
    func setSpatialSpan(_ v: Float) {
        let c = v.clamped(to: SPATIAL_SPAN_RANGE); spatial.spanDeg = c
        sendFloatParamToDevice(VC.FX.SPATIAL_SPAN, c)
    }
    func setSpatialAtten(_ v: Float) {
        let c = v.clamped(to: SPATIAL_ATTEN_RANGE); spatial.attenDB = c
        sendFloatParamToDevice(VC.FX.SPATIAL_ATTEN, c)
    }
    func setSpatialMid(_ v: Float) {
        let c = v.clamped(to: SPATIAL_MID_RANGE); spatial.midPct = c
        sendFloatParamToDevice(VC.FX.SPATIAL_MID, c)
    }
    func setSpatialTrim(_ v: Float) {
        let c = v.clamped(to: SPATIAL_TRIM_RANGE); spatial.trimDB = c
        sendFloatParamToDevice(VC.FX.SPATIAL_TRIM, c)
    }

    /// Writes the whole section in one transfer (templates and preset apply).
    func applySpatialConfig(_ c: SpatialConfig) {
        var q = c
        q.pairMask &= UInt8((1 << numOutputSlots) - 1)
        spatialEnabled = q.enabled
        spatial.load(q)
        transport.send(VC.FX.SPATIAL_CONFIG, data: q.packet)
    }

    func fetchSpatialConfig() {
        guard let d = transport.getData(VC.FX.SPATIAL_CONFIG, length: UInt16(SPATIAL_CONFIG_SIZE)),
              d.count >= SPATIAL_CONFIG_SIZE else { return }
        let c = SpatialConfig(packet: d)
        DispatchQueue.main.async {
            self.spatialEnabled = c.enabled
            self.spatial.load(c)
        }
    }

    // MARK: - Volume Leveller

    func setLeveller(_ enabled: Bool) {
        self.levellerEnabled = enabled
        var val: UInt8 = enabled ? 1 : 0
        let data = Data(bytes: &val, count: 1)
        transport.send(VC.DYN.LEVELLER_ENABLE, data: data)
    }

    func setLevellerAmount(_ amount: Float) {
        self.leveller.amount = amount
        var val = amount
        let data = Data(bytes: &val, count: 4)
        transport.send(VC.DYN.LEVELLER_AMOUNT, data: data)
    }

    func setLevellerSpeed(_ speed: Int) {
        self.leveller.speed = speed
        var val = UInt8(speed)
        let data = Data(bytes: &val, count: 1)
        transport.send(VC.DYN.LEVELLER_SPEED, data: data)
    }

    func setLevellerMaxGain(_ db: Float) {
        self.leveller.maxGainDB = db
        var val = db
        let data = Data(bytes: &val, count: 4)
        transport.send(VC.DYN.LEVELLER_MAX_GAIN, data: data)
    }

    func setLevellerLookahead(_ enabled: Bool) {
        self.leveller.lookahead = enabled
        var val: UInt8 = enabled ? 1 : 0
        let data = Data(bytes: &val, count: 1)
        transport.send(VC.DYN.LEVELLER_LOOKAHEAD, data: data)
    }

    func setLevellerGate(_ db: Float) {
        self.leveller.gateDB = db
        var val = db
        let data = Data(bytes: &val, count: 4)
        transport.send(VC.DYN.LEVELLER_GATE, data: data)
    }

    /// Sets both leveller channel masks (V18). `detector` selects which inputs
    /// feed the shared RMS detector; `apply` selects which inputs receive the
    /// shared gain. Bit k = input channel k. Sent as a single 2-byte payload;
    /// the firmware switches masks glitch-free without a state reset.
    func setLevellerMasks(detector: UInt8, apply: UInt8) {
        self.leveller.detectorMask = detector
        self.leveller.applyMask = apply
        let data = Data([detector, apply])
        transport.send(VC.DYN.LEVELLER_MASKS, data: data)
    }

    /// Toggles a single channel's bit in the detector mask and pushes both masks.
    func setLevellerDetectorChannel(_ channel: Int, enabled: Bool) {
        guard channel >= 0, channel < 8 else { return }
        var mask = leveller.detectorMask
        if enabled { mask |= (1 << channel) } else { mask &= ~(UInt8(1) << channel) }
        setLevellerMasks(detector: mask, apply: leveller.applyMask)
    }

    /// Toggles a single channel's bit in the apply mask and pushes both masks.
    func setLevellerApplyChannel(_ channel: Int, enabled: Bool) {
        guard channel >= 0, channel < 8 else { return }
        var mask = leveller.applyMask
        if enabled { mask |= (1 << channel) } else { mask &= ~(UInt8(1) << channel) }
        setLevellerMasks(detector: leveller.detectorMask, apply: mask)
    }

    // MARK: - Matrix Mixer

    func setMatrixRoute(input: Int, output: Int, enabled: Bool, gain: Float, invert: Bool) {
        matrixRouting[input][output] = enabled
        matrixGain[input][output] = gain
        matrixInvert[input][output] = invert

        // ROUTE.MATRIX_ROUTE: crosspoint in wValue, then enabled u8, invert u8,
        // reserved u16 (0) and gain f32.
        var packet = Data([enabled ? 1 : 0, invert ? 1 : 0, 0, 0])
        withUnsafeBytes(of: gain.bitPattern.littleEndian) { packet.append(contentsOf: $0) }
        let crosspoint = (UInt16(UInt8(truncatingIfNeeded: input)) << 8) | UInt16(UInt8(truncatingIfNeeded: output))
        transport.send(VC.ROUTE.MATRIX_ROUTE, value: crosspoint, data: packet)
    }

    /// Apply a direct 1:1 routing (recipe 11.1 of the 8-channel-usb-input spec):
    /// input i → output i at 0 dB for i in 0..<numMatrixInputs, enabling those
    /// outputs.  All other crosspoints are cleared so
    /// the result is exactly the diagonal.  Only issues async (fire-and-forget)
    /// control transfers and no blocking read-backs, so it is safe to call on
    /// the main thread.
    func applyDirectRouting() {
        let n = min(numMatrixInputs, numOutputChannels)
        // Reset every crosspoint to the i→i diagonal.
        for i in 0..<numMatrixInputs {
            for o in 0..<numOutputChannels {
                let on = (i == o && i < n)
                if matrixRouting[i][o] != on || matrixGain[i][o] != 0 || matrixInvert[i][o] {
                    setMatrixRoute(input: i, output: o, enabled: on, gain: 0, invert: false)
                }
            }
        }
        // Enable the diagonal outputs.
        for o in 0..<n {
            if !outputEnabled[o] { setOutputEnable(output: o, enabled: true) }
        }
    }

    /// Disconnect every matrix crosspoint, leaving gains/phase untouched.  Run
    /// off the main thread.
    func clearAllRoutes() {
        for i in 0..<numMatrixInputs {
            for o in 0..<numOutputChannels where matrixRouting[i][o] {
                setMatrixRoute(input: i, output: o, enabled: false,
                               gain: matrixGain[i][o], invert: matrixInvert[i][o])
            }
        }
    }

    // MARK: - Per-Output Enable

    func setOutputEnable(output: Int, enabled: Bool) {
        outputEnabled[output] = enabled
        if isOverviewMode {
            channelVisibility[eqChannel(forOutput: output)] = enabled
        }
        var val: UInt8 = enabled ? 1 : 0
        let data = Data(bytes: &val, count: 1)
        transport.send(VC.ROUTE.OUTPUT_ENABLE, value: UInt16(output), data: data)
    }

    func fetchOutputEnable(output: Int) {
        if let d = transport.getData(VC.ROUTE.OUTPUT_ENABLE, value: UInt16(output), length: 1) {
            let val = d[0] != 0
            DispatchQueue.main.async { self.outputEnabled[output] = val }
        }
    }

    // MARK: - Per-Output Gain

    func setOutputGain(output: Int, db: Float) {
        var val = (db * 10).rounded() / 10
        if val == -0.0 { val = 0.0 }
        linkDragEnd = nil
        let alone = movesAlone(output + chOut1, .gain)
        for (ch, db) in linkedGains(output + chOut1, val) {
            outputGainDB[ch - chOut1] = db
            heldLinkChanges[BULK_OUTPUTS_OFFSET + (ch - chOut1) * 12 + 4] = nil   // from mid-drag
        }
        // A drag's preview hands over to the committed values in the same pass,
        // so the curves do not flick back to the pre-drag gain.
        if !outputGainPreview.gains.isEmpty { outputGainPreview.gains.removeAll() }
        let data = Data(bytes: &val, count: 4)
        if alone {
            transport.send(VC.LINK.CHANNEL_GAIN, value: UInt16(output + chOut1), data: data)
        } else {
            transport.send(VC.ROUTE.OUTPUT_GAIN, value: UInt16(output), data: data)
        }
    }

    // MARK: - Per-Output Mute

    func setOutputMute(output: Int, muted: Bool) {
        for ch in csTargetList(channelLinks.members(output + chOut1, .mute)) { outputMuted[ch - chOut1] = muted }
        var val: UInt8 = muted ? 1 : 0
        let data = Data(bytes: &val, count: 1)
        transport.send(VC.ROUTE.OUTPUT_MUTE, value: UInt16(output), data: data)
    }

    // MARK: - Per-Output Delay

    func setOutputDelay(output: Int, ms: Float) {
        var val = min(max(ms.rounded(), 0), maxOutputDelay)
        if val == -0.0 { val = 0.0 }
        linkDragEnd = nil
        let alone = movesAlone(output + chOut1, .delay)
        for (out, ms) in linkedDelays(output, val) {
            applyLinkDelay(out, ms)
            heldLinkChanges[BULK_OUTPUTS_OFFSET + out * 12 + 8] = nil   // from mid-drag
            heldLinkChanges[BULK_DELAYS_OFFSET + (out + chOut1) * 4] = nil
        }
        let data = Data(bytes: &val, count: 4)
        transport.send(alone ? VC.LINK.CHANNEL_DELAY : VC.ROUTE.OUTPUT_DELAY, value: UInt16(output), data: data)
    }

    // MARK: - Pin Configuration

    func fetchOutputPin(output: Int) {
        if let d = transport.getData(VC.OUTPUT.PIN, value: UInt16(output), length: 1) {
            let pin = d[0]
            DispatchQueue.main.async {
                self.outputPins[output] = pin
            }
        }
    }

    /// Sets the GPIO pin for a physical output. Returns the firmware status code.
    /// OUTPUT.PIN SET: wValue = output, payload = the new pin.
    @discardableResult
    func setOutputPin(output: Int, pin: UInt8) -> UInt8 {
        if let d = transport.legacyAction(VC.OUTPUT.PIN, value: UInt16(output), payload: Data([pin]), family: .pin) {
            let status = d[0]
            if status == PIN_CONFIG_SUCCESS {
                DispatchQueue.main.async {
                    self.outputPins[output] = pin
                }
                // The device moves the right pin to the new left pin's partner when the pair breaks.
                fetchOutputPinR(slot: output)
            }
            return status
        }
        return 0xFF
    }

    func fetchOutputPinR(slot: Int) {
        if let d = transport.getData(VC.OUTPUT.PIN_R, value: UInt16(slot), length: 1) {
            let pin = d[0]
            DispatchQueue.main.async { self.outputPinsR[slot] = pin }
        }
    }

    /// Set a slot's PWM right pin; it must pair with the left pin whatever the slot type.
    /// Legacy status: 1 invalid pair, 2 pin in use.
    @discardableResult
    func setOutputPinR(slot: Int, pin: UInt8) -> UInt8 {
        if let d = transport.legacyAction(VC.OUTPUT.PIN_R, value: UInt16(slot), payload: Data([pin]), family: .pin) {
            let status = d[0]
            if status == PIN_CONFIG_SUCCESS {
                if pin == PIN_RESET_TO_DEFAULT { fetchOutputPinR(slot: slot) }
                else { DispatchQueue.main.async { self.outputPinsR[slot] = pin } }
            }
            return status
        }
        return 0xFF
    }

    func fetchPwmLevel(slot: Int) {
        if let d = transport.getData(VC.OUTPUT.PWM_LEVEL, value: UInt16(slot), length: 1) {
            let level = min(d[0], PWM_LEVEL_HIGH)
            DispatchQueue.main.async { self.pwmLevels[slot] = level }
        }
    }

    /// Set a slot's PWM correction level (stored for every slot type, applied on the main loop).
    func setPwmLevel(slot: Int, level: UInt8) {
        guard level <= PWM_LEVEL_HIGH else { return }
        DispatchQueue.main.async { self.pwmLevels[slot] = level }
        transport.send(VC.OUTPUT.PWM_LEVEL, value: UInt16(slot), data: Data([level]))
    }

    // MARK: - I2S Configuration

    /// Set an output slot's type (`OUTPUT_TYPE_*`). Returns the legacy status code.
    /// For PWM, 4 means a sub-3 ms latency (or the rate) blocks it and 2 means the pin pair is unusable.
    @discardableResult
    func setOutputSlotType(slot: Int, type: UInt8) -> UInt8 {
        if let d = transport.legacyAction(VC.OUTPUT.TYPE, value: UInt16(slot), payload: Data([type]), family: .pin,
                                         overrides: [.vcValue: 1]) {
            let status = d[0]
            if status == PIN_CONFIG_SUCCESS {
                DispatchQueue.main.async { self.outputSlotTypes[slot] = type }
            }
            return status
        }
        return 0xFF
    }

    func fetchOutputSlotType(slot: Int) {
        if let d = transport.getData(VC.OUTPUT.TYPE, value: UInt16(slot), length: 1) {
            let type = d[0]
            DispatchQueue.main.async { self.outputSlotTypes[slot] = type }
        }
    }

    /// Set a BCK GPIO pin (LRCLK = BCK + 1).  `role` selects the master/unified
    /// pair (0, the default and legacy behavior) or the slave pair (1, SPLIT
    /// clock-pin mode only; storable any time while dormant).  wValue is the
    /// role, the payload the pin.  The master pair requires all slots to be S/PDIF
    /// when it is the one clocking outputs (clock_pins_spec.md §3).
    @discardableResult
    func setI2SBckPin(_ pin: UInt8, role: UInt8 = I2S_BCK_ROLE_MASTER) -> UInt8 {
        if let d = transport.legacyAction(VC.CLOCK.I2S_BCK_PIN, value: UInt16(role), payload: Data([pin]), family: .pin) {
            let status = d[0]
            if status == PIN_CONFIG_SUCCESS {
                DispatchQueue.main.async {
                    if role == I2S_BCK_ROLE_SLAVE { self.i2sBckPinSlave = pin }
                    else { self.i2sBckPin = pin }
                }
            }
            return status
        }
        return 0xFF
    }

    func fetchI2SBckPin(role: UInt8 = I2S_BCK_ROLE_MASTER) {
        if let d = transport.getData(VC.CLOCK.I2S_BCK_PIN, value: UInt16(role), length: 1) {
            let pin = d[0]
            DispatchQueue.main.async {
                if role == I2S_BCK_ROLE_SLAVE { self.i2sBckPinSlave = pin }
                else { self.i2sBckPin = pin }
            }
        }
    }

    /// Enable or disable the master clock output.
    @discardableResult
    func setMckEnable(_ enabled: Bool) -> UInt8 {
        if let d = transport.legacyAction(VC.CLOCK.MCK_ENABLE, payload: Data([enabled ? 1 : 0]), family: .pin) {
            let status = d[0]
            if status == PIN_CONFIG_SUCCESS {
                DispatchQueue.main.async { self.mckEnabled = enabled }
            }
            return status
        }
        return 0xFF
    }

    func fetchMckEnable() {
        if let d = transport.getData(VC.CLOCK.MCK_ENABLE, length: 1) {
            let val = d[0] != 0
            DispatchQueue.main.async { self.mckEnabled = val }
        }
    }

    /// Set MCK GPIO pin. MCK must be disabled first.
    @discardableResult
    func setMckPin(_ pin: UInt8) -> UInt8 {
        if let d = transport.legacyAction(VC.CLOCK.MCK_PIN, payload: Data([pin]), family: .pin) {
            let status = d[0]
            if status == PIN_CONFIG_SUCCESS {
                DispatchQueue.main.async { self.mckPin = pin }
            }
            return status
        }
        return 0xFF
    }

    func fetchMckPin() {
        if let d = transport.getData(VC.CLOCK.MCK_PIN, length: 1) {
            DispatchQueue.main.async { self.mckPin = d[0] }
        }
    }

    /// Set MCK frequency multiplier (128 or 256).
    /// Wire encoding (V5+): wValue 0 = 128x, 1 = 256x.
    @discardableResult
    func setMckMultiplier(_ multiplier: Int) -> UInt8 {
        let wireValue: UInt16 = (multiplier == 256) ? 1 : 0
        if let d = transport.legacyAction(VC.CLOCK.MCK_MULTIPLIER, payload: Data([UInt8(wireValue)]), family: .pin,
                                         overrides: [.vcValue: 1]) {
            let status = d[0]
            if status == PIN_CONFIG_SUCCESS {
                DispatchQueue.main.async { self.mckMultiplier = multiplier }
            }
            return status
        }
        return 0xFF
    }

    func fetchMckMultiplier() {
        if let d = transport.getData(VC.CLOCK.MCK_MULTIPLIER, length: 1) {
            let raw = d[0]
            let value = raw == 1 ? 256 : 128  // V5 encoding: 0 = 128x, 1 = 256x
            DispatchQueue.main.async { self.mckMultiplier = value }
        }
    }

    // MARK: - ADAT Bulk Output Commands
    //
    // RP2350-only ADAT lightpipe of all 8 main output channels on one GPIO.
    // See adat_output_spec.md.  Both SETs carry a 1-byte payload; their result
    // maps back to a PIN_CONFIG_* status byte.  RP2040 has no ADAT commands.

    /// Probe + refresh live ADAT state via OUTPUT.ADAT_TX_STATUS.  A STALL (nil)
    /// means the firmware predates ADAT; combined with the RP2350 gate this sets
    /// `adatSupported`.  Called from `fetchAll` after the bulk fetch.
    func fetchAdatStatus() {
        guard let data = transport.getData(VC.OUTPUT.ADAT_TX_STATUS, length: 8),
              let status = AdatStatus.fromData(data) else {
            DispatchQueue.main.async { self.adatSupported = false }
            return
        }
        DispatchQueue.main.async {
            // The engine is compiled out on RP2040 (status all-zero); gate the UI
            // on platform so a zeroed RP2040 response never shows the section.
            self.adatSupported = (self.platformName == "RP2350")
            self.adatStatus = status
            self.adatEnabled = status.enabled
            if status.pin != 0 { self.adatPin = status.pin }
        }
    }

    /// Alias kept parallel to the other `fetch…Config` probes used by `fetchAll`.
    func fetchAdatConfig() { fetchAdatStatus() }

    /// Enable or disable the ADAT bulk output.  Enabling validates the
    /// configured pin first (INVALID_PIN / PIN_IN_USE on conflict); disabling
    /// always succeeds.  Returns the firmware status byte (0xFF on transfer
    /// failure).
    @discardableResult
    func setAdatEnable(_ enabled: Bool) -> UInt8 {
        if let d = transport.legacyAction(VC.OUTPUT.ADAT_TX_ENABLE, payload: Data([enabled ? 1 : 0]), family: .pin),
           d.count >= 1 {
            let status = d[0]
            if status == PIN_CONFIG_SUCCESS {
                DispatchQueue.main.async {
                    self.adatEnabled = enabled
                    self.adatStatus.enabled = enabled
                }
            }
            return status
        }
        return 0xFF
    }

    /// Set the ADAT data GPIO.  0xFF resets to the platform default
    /// (ADAT_PIN_DEFAULT); every other value, GPIO 0 included, is that pin.
    /// May be issued while enabled; the firmware re-routes under a muted
    /// restart.  Returns the firmware status byte.
    @discardableResult
    func setAdatPin(_ pin: UInt8) -> UInt8 {
        if let d = transport.legacyAction(VC.OUTPUT.ADAT_TX_PIN, payload: Data([pin]), family: .pin),
           d.count >= 1 {
            let status = d[0]
            if status == PIN_CONFIG_SUCCESS {
                let applied = pin == 0xFF ? ADAT_PIN_DEFAULT : pin
                DispatchQueue.main.async {
                    self.adatPin = applied
                    self.adatStatus.pin = applied
                }
            }
            return status
        }
        return 0xFF
    }

    // MARK: - ADAT Input Commands
    //
    // RP2350-only selectable 8-channel ADAT input (INPUT_SOURCE_ADAT = 3).  See
    // adat_input_spec.md.  Each SET carries a 1-byte payload and its result maps
    // back to a PIN_CONFIG_* status byte.  RP2040 has no ADAT input commands.

    /// Probe + refresh live ADAT input state via INPUT.ADAT_RX_STATUS.
    /// A STALL (nil) means the firmware predates ADAT input; combined with the
    /// RP2350 gate this sets `adatInputSupported`.  Called from `fetchAll`.
    func fetchAdatInputConfig() {
        guard let data = transport.getData(VC.INPUT.ADAT_RX_STATUS, length: 20),
              let status = AdatInputStatus.fromData(data) else {
            DispatchQueue.main.async { self.adatInputSupported = false }
            return
        }
        DispatchQueue.main.async {
            // The engine is compiled out on RP2040 (status all-zero); gate the UI
            // on platform so a zeroed RP2040 response never shows the section.
            self.adatInputSupported = (self.platformName == "RP2350")
            self.adatInputStatus = status
            self.adatInputEnabled = status.enabled
            self.adatInputClockMode = status.clockMode
            self.adatInputPin = status.pin
        }
    }

    /// RADIO.WL_SOURCES: a row built as an input on this platform is that
    /// source's feature gate, and its enable bit (in effect) is its block switch.
    func fetchWirelessInputConfig() {
        let generation = transport.generation
        let list = transport.getData(VC.RADIO.WL_SOURCES, length: WirelessSwitches.replyLength)
            .flatMap(WirelessSources.init(reply:))
        let bt = list?.row(WirelessSources.bluetooth), ap = list?.row(WirelessSources.airplay)
        let vban = list?.row(WirelessSources.vban)
        DispatchQueue.main.async {
            guard self.transport.generation == generation else { return }
            self.bluetoothInputSupported = bt?.isBuilt == true && bt?.caps.contains(.input) == true
            self.bluetoothInputEnabled = bt?.enabled == true
            self.airplayInputSupported = ap?.isBuilt == true && ap?.caps.contains(.input) == true
            self.airplayInputEnabled = ap?.enabled == true
            self.vbanInputSupported = vban?.isBuilt == true && vban?.caps.contains(.input) == true
            self.vbanInputEnabled = vban?.enabled == true
        }
    }

    /// Refresh only the live 20-byte AdatInputStatusPacket (lock state, counts,
    /// detected/measured rate) for the settings lock indicator.  Also re-syncs the
    /// configured enable / pin / clock mode the packet carries.
    func fetchAdatInputStatus() {
        guard let d = transport.getData(VC.INPUT.ADAT_RX_STATUS, length: 20),
              let status = AdatInputStatus.fromData(d) else { return }
        DispatchQueue.main.async {
            self.adatInputStatus = status
            self.adatInputClockMode = status.clockMode
            self.adatInputEnabled = status.enabled
            self.adatInputPin = status.pin
        }
    }

    /// Enable or disable the ADAT input.  Enabling validates the configured pin
    /// first (INVALID_PIN when unset/invalid, PIN_IN_USE on conflict); disabling
    /// is refused (PIN_IN_USE) while ADAT is the active source.  Returns the
    /// firmware PIN_CONFIG_* status byte (0xFF on transfer failure).
    @discardableResult
    func setAdatInputEnable(_ enabled: Bool) -> UInt8 {
        if let d = transport.legacyAction(VC.INPUT.ADAT_RX_ENABLE, payload: Data([enabled ? 1 : 0]), family: .pin,
                                            overrides: [.vcState: 2]),
           d.count >= 1 {
            let status = d[0]
            if status == PIN_CONFIG_SUCCESS {
                DispatchQueue.main.async {
                    self.adatInputEnabled = enabled
                    self.adatInputStatus.enabled = enabled
                }
            }
            return status
        }
        return 0xFF
    }

    /// Set the ADAT input RX GPIO (or 0xFF to clear, allowed only while disabled).
    /// The pin MAY equal the ADAT output pin (loopback self-test).  May be issued
    /// while ADAT is the live source; the firmware re-routes under a muted restart.
    /// Returns the firmware PIN_CONFIG_* status byte.
    @discardableResult
    func setAdatInputPin(_ pin: UInt8) -> UInt8 {
        if let d = transport.legacyAction(VC.INPUT.ADAT_RX_PIN, payload: Data([pin]), family: .pin,
                                            overrides: [.vcState: 2]),
           d.count >= 1 {
            let status = d[0]
            if status == PIN_CONFIG_SUCCESS {
                DispatchQueue.main.async {
                    self.adatInputPin = pin
                    self.adatInputStatus.pin = pin
                }
            }
            return status
        }
        return 0xFF
    }

    /// Select the ADAT input clock mode (0=master, 1=slave) via 0x6C.  Deferred:
    /// the firmware applies it in its main loop (instantly when ADAT is not the
    /// active source, otherwise under a muted receiver restart).  Returns the
    /// PIN_CONFIG_* status byte; the live mode is confirmed via the
    /// ADAT clock mode's PARAM_CHANGED (or the next NOTIFY 0x0B).
    @discardableResult
    func setAdatInputClockMode(_ mode: UInt8) -> UInt8 {
        let clamped: UInt8 = mode == ADAT_INPUT_CLOCK_MODE_SLAVE ? ADAT_INPUT_CLOCK_MODE_SLAVE : ADAT_INPUT_CLOCK_MODE_MASTER
        if let d = transport.legacyAction(VC.INPUT.ADAT_RX_CLOCK_MODE, payload: Data([clamped]), family: .pin),
           d.count >= 1 {
            let status = d[0]
            if status == PIN_CONFIG_SUCCESS {
                DispatchQueue.main.async {
                    self.adatInputClockMode = clamped
                    self.adatInputStatus.clockMode = clamped
                }
            }
            return status
        }
        return 0xFF
    }

    // MARK: - Input Source Commands

    /// Probes GET_INPUT_SOURCE. If the device STALLs (nil), the feature is unsupported.
    func fetchInputSource() {
        let data = transport.getData(VC.INPUT.SOURCE, length: 1)
        DispatchQueue.main.async {
            if let data = data, data.count >= 1 {
                self.inputSourceSupported = true
                self.inputSource = Int(data[0])
            } else {
                self.inputSourceSupported = false
                self.inputSource = 0
            }
        }
        if data != nil {
            fetchSpdifInputConfig()
            fetchI2SInputConfig()
        }
        // Unconditional, so a device switch never keeps the last device's masks.
        fetchInputSources()
        // Unconditional, so a device switch never keeps the last device's names.
        fetchInputSourceNames()
        fetchDeviceName()
    }

    /// Read every source name.  Older firmware answers source 0 with its 4-byte
    /// legacy gain, so only that probe decides support; a later failed read
    /// just leaves that source on its built-in label.
    func fetchInputSourceNames() {
        var names = Array(repeating: "", count: INPUT_SOURCE_NAME_SLOTS)
        var supported = false
        // Bluetooth's slot exists only on radio builds; a build without it skips the read.
        let bluetooth = transport.implements(VC.RADIO.BT_AUDIO_STATUS, set: false) != false
        for source in Array(0...INPUT_SOURCE_MAX) + (bluetooth ? [INPUT_SOURCE_BLUETOOTH] : []) {
            let d = transport.getData(VC.INPUT.SOURCE_NAME, value: UInt16(source), length: UInt16(INPUT_SOURCE_NAME_LEN))
            let ok = d?.count == INPUT_SOURCE_NAME_LEN
            if source == 0 {
                guard ok else { break }
                supported = true
            }
            if ok, let d { names[source] = DSPViewModel.decodeInputSourceName(d) }
        }
        DispatchQueue.main.async {
            self.inputSourceNamesSupported = supported
            self.inputSourceNames = supported ? names : Array(repeating: "", count: INPUT_SOURCE_NAME_SLOTS)
        }
    }

    /// Store a source name; an empty name restores the built-in label.  The
    /// device echoes it as NOTIFY_EVT_INPUT_SOURCE_NAME.
    func setInputSourceName(source: Int, name: String) {
        guard inputSourceNamesSupported,
              (0...INPUT_SOURCE_MAX).contains(source) || source == INPUT_SOURCE_BLUETOOTH else { return }
        let ascii = DSPViewModel.sanitizeInputSourceName(name)
        var payload = Data(count: INPUT_SOURCE_NAME_LEN)
        payload.replaceSubrange(0..<ascii.utf8.count, with: Data(ascii.utf8))
        transport.send(VC.INPUT.SOURCE_NAME, value: UInt16(source), data: payload)
        DispatchQueue.main.async {
            self.inputSourceNames[source] = ascii
        }
    }

    /// Read the board name.  The probe is this GET alone: a STALL or a reply
    /// shorter than 32 bytes means the firmware has no board name.
    func fetchDeviceName() {
        // A late reply from the previous device must not land on the new one.
        let generation = transport.generation
        let d = transport.getData(VC.SYS.DEVICE_NAME, length: UInt16(DEVICE_NAME_LEN))
        let supported = d?.count == DEVICE_NAME_LEN
        let name = supported ? DSPViewModel.decodeInputSourceName(d!) : ""
        DispatchQueue.main.async {
            guard self.transport.generation == generation else { return }
            self.deviceNameSupported = supported
            self.deviceName = name
        }
    }

    /// Store the board name; empty clears it.  The device echoes it as
    /// NOTIFY_EVT_DEVICE_NAME.
    func setDeviceName(_ name: String) {
        guard deviceNameSupported else { return }
        let ascii = DSPViewModel.sanitizeInputSourceName(name)
        var payload = Data(count: DEVICE_NAME_LEN)
        payload.replaceSubrange(0..<ascii.utf8.count, with: Data(ascii.utf8))
        transport.send(VC.SYS.DEVICE_NAME, data: payload)
        DispatchQueue.main.async {
            self.deviceName = ascii
        }
    }

    /// Reads the S/PDIF input block in one transfer (INPUT.SPDIF_RX_CONFIG): the
    /// build's input limit, the block switch, the block count, then one GPIO per
    /// input.  If the read fails, fall back to input 1's pin alone.
    func fetchSpdifInputConfig() {
        // 3 + limit bytes.  Sized from the limit the device reports, so a build
        // with fewer inputs answers short without confusing the parse.
        let maxLen = UInt16(3 + SPDIF_RX_NUM_INPUTS)
        guard let d = transport.getData(VC.INPUT.SPDIF_RX_CONFIG, length: maxLen),
              d.count >= 4 else {
            DispatchQueue.main.async { self.multiSpdifSupported = false }
            fetchSpdifRxPin()
            return
        }
        let limit = max(1, min(Int(d[0]), min(d.count - 3, SPDIF_RX_NUM_INPUTS)))
        let enabled = d[1] != 0
        let count = max(1, min(Int(d[2]), limit))
        let pin0 = d[3]
        // Keep the ext array at full length whatever the device reports; entries
        // past the limit stay at their defaults and are never shown.
        var pinsExt = Array(SPDIF_RX_PIN_DEFAULTS.dropFirst())
        for idx in 1..<limit { pinsExt[idx - 1] = d[3 + idx] }
        DispatchQueue.main.async {
            self.multiSpdifSupported = true
            self.spdifInputCount = limit
            self.spdifRxEnabled = enabled
            self.spdifRxCount = count
            self.spdifRxPin = pin0
            self.spdifRxPinsExt = pinsExt
        }
    }

    /// `setInputSource` that waits for the verdict: a source whose input block
    /// is off is refused.  Blocking: call off main.
    func setInputSourceAndWait(_ source: Int) -> UInt8 {
        let status = transport.setAndWait(VC.INPUT.SOURCE, data: Data([UInt8(source)]))
        if status == .ok { DispatchQueue.main.async { self.inputSource = source } }
        return LegacyStatusFamily.pin.byte(for: status) ?? 0xFF
    }

    func setInputSource(_ source: Int) {
        let byte = Data([UInt8(source)])

        DispatchQueue.main.async {
            self.inputSource = source
        }

        // An input block that is on already holds its pins, so the switch runs
        // no pin check.  It is refused (VC_ERR_STATE) only when the source's
        // block is off; the refusal notice resyncs the picker.  No follow-up
        // fetch: the firmware notifies the input source once the
        // deferred switch completes (applyNotifiedParamChange).
        guard DSPViewModel.wirelessInputSources.contains(source) else {
            transport.send(VC.INPUT.SOURCE, data: byte)
            return
        }
        transport.set(VC.INPUT.SOURCE, data: byte) { [weak self] status in
            DeviceRefusal.notice.post(VendorRefusal(command: VC.INPUT.SOURCE, value: 0, status: status))
            guard status == .vcState else { return }
            // Switched off since the picker offered it (another console, a reset).
            DeviceRefusal.notice.show(DSPViewModel.sourceOffMessage(source), lines: 2)
            DispatchQueue.global(qos: .userInitiated).async { self?.fetchWirelessInputConfig() }
        }
    }

    /// Reads a single S/PDIF input's GPIO pin (default index 0 = input 1).
    func fetchSpdifRxPin(index: Int = 0) {
        if let data = transport.getData(VC.INPUT.SPDIF_RX_PIN, value: UInt16(index), length: 1),
           data.count >= 1 {
            let pin = data[0]
            DispatchQueue.main.async {
                if index == 0 { self.spdifRxPin = pin }
                else if self.spdifRxPinsExt.indices.contains(index - 1) { self.spdifRxPinsExt[index - 1] = pin }
            }
        }
    }

    /// Set the GPIO pin used for a S/PDIF input (index 0..3, default 0 = input 1).
    /// INPUT.SPDIF_RX_PIN SET: wValue = input index, payload = pin.  Returns the firmware
    /// PIN_CONFIG_* status code.  The pin is hot-swappable while the input is
    /// active (no OUTPUT_ACTIVE rejection); a disabled optional input stores the
    /// pin as a preference validated at enable time.
    @discardableResult
    func setSpdifRxPin(index: Int = 0, _ pin: UInt8) -> UInt8 {
        if let d = transport.legacyAction(VC.INPUT.SPDIF_RX_PIN, value: UInt16(index), payload: Data([pin]), family: .pin) {
            let status = d[0]
            if status == PIN_CONFIG_SUCCESS {
                DispatchQueue.main.async {
                    if index == 0 { self.spdifRxPin = pin }
                    else if self.spdifRxPinsExt.indices.contains(index - 1) { self.spdifRxPinsExt[index - 1] = pin }
                }
            }
            return status
        }
        return 0xFF
    }

    /// Switch the S/PDIF input block on or off (INPUT.SPDIF_RX_ENABLE).  On claims
    /// the pins of inputs 1..count as one unit (PIN_IN_USE / INVALID_PIN on a
    /// clash, nothing changes); off is refused (OUTPUT_ACTIVE) while a S/PDIF
    /// input is the active or pending source.  Returns a PIN_CONFIG_* status.
    @discardableResult
    func setSpdifRxEnable(_ enable: Bool) -> UInt8 {
        guard let d = transport.legacyAction(VC.INPUT.SPDIF_RX_ENABLE, payload: Data([enable ? 1 : 0]),
                                             family: .pin), d.count >= 1 else { return 0xFF }
        if d[0] == PIN_CONFIG_SUCCESS { DispatchQueue.main.async { self.spdifRxEnabled = enable } }
        return d[0]
    }

    /// Set the S/PDIF block count, 1..spdifInputCount (INPUT.SPDIF_RX_COUNT).
    /// Settable while the block is off.  A raise while on claims every new pin
    /// as one unit; a cut below the active or pending source is refused
    /// (OUTPUT_ACTIVE).  Returns a PIN_CONFIG_* status.
    @discardableResult
    func setSpdifRxCount(_ count: Int) -> UInt8 {
        guard let d = transport.legacyAction(VC.INPUT.SPDIF_RX_COUNT, payload: Data([UInt8(clamping: count)]),
                                             family: .pin), d.count >= 1 else { return 0xFF }
        if d[0] == PIN_CONFIG_SUCCESS { DispatchQueue.main.async { self.spdifRxCount = count } }
        return d[0]
    }

    // MARK: - I2S Input Commands

    /// Probes I2S input support (firmware V12+).  INPUT.I2S_RX_PIN STALLs on
    /// older firmware; on success we read every stereo pair's data pin, the
    /// active channel count, the shared BCK pin, and the selected input rate.
    func fetchI2SInputConfig() {
        guard let data = transport.getData(VC.INPUT.I2S_RX_PIN, length: 1),
              data.count >= 1 else {
            DispatchQueue.main.async { self.i2sInputSupported = false }
            return
        }
        DispatchQueue.main.async {
            self.i2sInputSupported = true
            self.i2sRxPins[0] = data[0]
        }
        // Extra stereo pairs (RP2350).  Older/stereo firmware returns 0 for
        // pairs it doesn't have; keep the default in that case.
        for pair in 1..<I2S_RX_MAX_PAIRS_RP2350 {
            if let d = transport.getData(VC.INPUT.I2S_RX_PIN, value: UInt16(pair), length: 1),
               d.count >= 1, d[0] != 0 {
                let p = d[0]
                DispatchQueue.main.async { self.i2sRxPins[pair] = p }
            }
        }
        fetchI2SInputEnable()
        fetchI2SInputChannels()
        fetchInputRate()
        fetchI2SClockMode()
        fetchI2SClockPinMode()
    }

    /// Reads the I2S input block switch (INPUT.I2S_RX_ENABLE).
    func fetchI2SInputEnable() {
        guard let d = transport.getData(VC.INPUT.I2S_RX_ENABLE, length: 1), d.count >= 1 else { return }
        let on = d[0] != 0
        DispatchQueue.main.async { self.i2sInputEnabled = on }
    }

    /// Switch the I2S input block on or off (INPUT.I2S_RX_ENABLE).  On reserves the
    /// clock pair and the counted data pins as one unit (PIN_IN_USE on a clash);
    /// the clocks still start only when I2S is selected.  Off is refused
    /// (OUTPUT_ACTIVE) while I2S is the active or pending source.  Returns a
    /// PIN_CONFIG_* status.
    @discardableResult
    func setI2SInputEnable(_ enable: Bool) -> UInt8 {
        guard let d = transport.legacyAction(VC.INPUT.I2S_RX_ENABLE, payload: Data([enable ? 1 : 0]),
                                             family: .pin), d.count >= 1 else { return 0xFF }
        if d[0] == PIN_CONFIG_SUCCESS { DispatchQueue.main.async { self.i2sInputEnabled = enable } }
        return d[0]
    }

    /// Reads the active I2S input channel count (2/4/6/8).  STALLs on firmware
    /// that predates multichannel I2S; leaves the default (2) in that case.
    func fetchI2SInputChannels() {
        guard let d = transport.getData(VC.INPUT.I2S_RX_CHANNELS, length: 1),
              d.count >= 1, d[0] != 0 else { return }
        let count = Int(d[0])
        DispatchQueue.main.async { self.i2sInputChannels = count }
    }

    /// Selects the active I2S input channel count (2/4/6/8 → 1..4 stereo pairs).
    /// Settable while the block is off.  Answers a PIN_CONFIG_* status: while the
    /// block is on, a raise validates each newly counted pair's data pin and is
    /// rejected (without changing state) on a clash; RP2040 rejects anything but 2.  On success the device
    /// pushes NOTIFY_EVT_INPUT_FORMAT so the channel strips relayout.
    @discardableResult
    func setI2SInputChannels(_ count: Int) -> UInt8 {
        if let d = transport.legacyAction(VC.INPUT.I2S_RX_CHANNELS, payload: Data([UInt8(truncatingIfNeeded: count)]), family: .pin,
                                            overrides: [.vcValue: 1, .vcUnsupported: 3]),
           d.count >= 1 {
            let status = d[0]
            if status == PIN_CONFIG_SUCCESS {
                DispatchQueue.main.async { self.i2sInputChannels = count }
            }
            return status
        }
        return 0xFF
    }

    /// Reads the selected I2S input rate (INPUT.I2S_RX_RATE).
    /// Only the selected I2S rate drives the picker; the current rate is valid
    /// for all sources but we already track it via SYS.SYSTEM_STATUS.
    func fetchInputRate() {
        // INPUT.I2S_RX_RATE answers only the selected rate; the live rate is
        // SYS.SYSTEM_STATUS, which fetchSampleRate already polls.
        guard let data = transport.getData(VC.INPUT.I2S_RX_RATE, length: 4),
              data.count >= 4 else { return }
        let selected: UInt32 = data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        DispatchQueue.main.async { self.i2sInputRateHz = selected }
    }

    /// Selects the I2S input sample rate (44100 / 48000 / 96000 Hz).  Applied
    /// live immediately if I2S is the active source.
    /// Invalid rates are silently ignored by the firmware (no SET response).
    /// `setInputRate` that waits for the verdict.  Blocking: call off main.
    func setInputRateAndWait(_ hz: UInt32) -> UInt8 {
        guard I2S_INPUT_RATES_HZ.contains(hz) else { return PIN_CONFIG_INVALID_PARAM }
        var le = hz.littleEndian
        let status = transport.setAndWait(VC.INPUT.I2S_RX_RATE, data: withUnsafeBytes(of: &le) { Data($0) })
        if status == .ok { DispatchQueue.main.async { self.i2sInputRateHz = hz } }
        return LegacyStatusFamily.pin.byte(for: status) ?? 0xFF
    }

    func setInputRate(_ hz: UInt32) {
        guard I2S_INPUT_RATES_HZ.contains(hz) else { return }
        DispatchQueue.main.async { self.i2sInputRateHz = hz }
        var le = hz.littleEndian
        let payload = withUnsafeBytes(of: &le) { Data($0) }
        transport.send(VC.INPUT.I2S_RX_RATE, data: payload)
    }

    /// Sets the GPIO data pin for an I2S RX stereo pair (0..3).  wValue is
    /// the pair, the payload the GPIO.  Returns the firmware PIN_CONFIG_*
    /// status code.  Pair 0 hot-swaps when stereo; any higher pair (or a
    /// multichannel config) restarts the input so every pair re-syncs.
    @discardableResult
    func setI2SRxPin(pair: Int = 0, _ pin: UInt8) -> UInt8 {
        if let d = transport.legacyAction(VC.INPUT.I2S_RX_PIN, value: UInt16(pair), payload: Data([pin]), family: .pin),
           d.count >= 1 {
            let status = d[0]
            if status == PIN_CONFIG_SUCCESS {
                DispatchQueue.main.async {
                    if self.i2sRxPins.indices.contains(pair) { self.i2sRxPins[pair] = pin }
                }
            }
            return status
        }
        return 0xFF
    }
    // (The shared I2S BCK pin is set/read via setI2SBckPin/fetchI2SBckPin in the
    // I2S output section above — BCK is shared between I2S input and output.)

    // MARK: - I2S Clock-Slave Input Mode

    /// Reads the live I2S clock mode (0=master, 1=slave) via CLOCK.I2S_CLOCK_MODE
    /// (0x89).  STALLs on firmware that predates the clock-slave feature, which
    /// leaves `i2sClockModeSupported` false so the mode picker hides itself.
    /// On success it also fetches the current slave-lock status.
    func fetchI2SClockMode() {
        guard let d = transport.getData(VC.CLOCK.I2S_CLOCK_MODE, length: 1),
              d.count >= 1 else {
            DispatchQueue.main.async { self.i2sClockModeSupported = false }
            return
        }
        let mode = d[0]
        DispatchQueue.main.async {
            self.i2sClockModeSupported = true
            self.i2sClockMode = mode
        }
        fetchI2SSlaveStatus()
    }

    /// Selects the I2S clock mode (0=master, 1=slave) via CLOCK.I2S_CLOCK_MODE
    /// (0x88), OUT 1 byte.  Fire-and-forget: the firmware defers the transition
    /// to its main loop and only applies it while I2S is the input source (it is
    /// otherwise recorded and applies at the next switch into I2S).  The live
    /// mode is confirmed via its PARAM_CHANGED (or
    /// the first NOTIFY 0x09) - we optimistically mirror it here for a snappy UI.
    /// `setI2SClockMode` that waits for the verdict: moving running clocks to
    /// the other pair is pin-checked.  Blocking: call off main.
    func setI2SClockModeAndWait(_ mode: UInt8) -> UInt8 {
        let clamped: UInt8 = mode == I2S_CLOCK_MODE_SLAVE ? I2S_CLOCK_MODE_SLAVE : I2S_CLOCK_MODE_MASTER
        let status = transport.setAndWait(VC.CLOCK.I2S_CLOCK_MODE, data: Data([clamped]))
        if status == .ok { DispatchQueue.main.async { self.i2sClockMode = clamped } }
        return LegacyStatusFamily.pin.byte(for: status) ?? 0xFF
    }

    func setI2SClockMode(_ mode: UInt8) {
        let clamped: UInt8 = mode == I2S_CLOCK_MODE_SLAVE ? I2S_CLOCK_MODE_SLAVE : I2S_CLOCK_MODE_MASTER
        DispatchQueue.main.async { self.i2sClockMode = clamped }
        // Moving running clocks to the other pair is pin-checked.
        sendStart(VC.CLOCK.I2S_CLOCK_MODE, data: Data([clamped]), what: "change the I2S clock mode",
                  function: .i2sClock, index: clamped == I2S_CLOCK_MODE_SLAVE ? 1 : 0) { [weak self] in
            guard let self else { return [] }
            let slave = self.i2sClockPinMode == I2S_CLOCK_PIN_MODE_SPLIT && clamped == I2S_CLOCK_MODE_SLAVE
            let bck = slave ? self.i2sBckPinSlave : self.i2sBckPin
            return [bck, bck &+ 1]
        }
    }

    /// Reads the 16-byte I2sSlaveStatusPacket via CLOCK.I2S_SLAVE_STATUS
    /// for the clock-slave lock-state indicator (state, lock/loss counts, snapped
    /// + measured rates).  STALLs on firmware that predates the feature; the live
    /// mode byte it carries also refreshes `i2sClockMode`.
    func fetchI2SSlaveStatus() {
        guard let d = transport.getData(VC.CLOCK.I2S_SLAVE_STATUS, length: 16),
              let status = I2sSlaveStatus.fromData(d) else { return }
        DispatchQueue.main.async {
            self.i2sClockModeSupported = true
            self.i2sSlaveStatus = status
            self.i2sClockMode = status.clockMode
        }
    }

    // MARK: - I2S Clock-Pin Mode (Unified / Split)

    /// Reads the live I2S clock-pin mode (0=unified, 1=split) via
    /// CLOCK.I2S_CLOCK_PIN_MODE.  STALLs on firmware that predates the
    /// feature, leaving `i2sClockPinModeSupported` false so the picker hides
    /// itself.  On success it also reads the stored slave-pair BCK pin (role 1)
    /// so the picker and pin-conflict checks reflect it even while dormant.
    func fetchI2SClockPinMode() {
        guard let d = transport.getData(VC.CLOCK.I2S_CLOCK_PIN_MODE, length: 1),
              d.count >= 1 else {
            DispatchQueue.main.async { self.i2sClockPinModeSupported = false }
            return
        }
        let mode = d[0]
        DispatchQueue.main.async {
            self.i2sClockPinModeSupported = true
            self.i2sClockPinMode = mode
        }
        fetchI2SBckPin(role: I2S_BCK_ROLE_SLAVE)
    }

    /// Selects the I2S clock-pin mode (0=unified, 1=split) via
    /// CLOCK.I2S_CLOCK_PIN_MODE, answering a PIN_CONFIG_* status.  Unlike
    /// CLOCK.I2S_CLOCK_MODE this applies synchronously - the status is
    /// authoritative (only the hardware restart is deferred).
    @discardableResult
    func setI2SClockPinMode(_ mode: UInt8) -> UInt8 {
        if let d = transport.legacyAction(VC.CLOCK.I2S_CLOCK_PIN_MODE, payload: Data([mode]), family: .pin) {
            let status = d[0]
            if status == PIN_CONFIG_SUCCESS {
                DispatchQueue.main.async { self.i2sClockPinMode = mode }
            }
            return status
        }
        return 0xFF
    }

    // MARK: - External Control Interfaces (UART / I2C target)

    /// Probe the firmware for control-interface support and read the live UART/I2C
    /// configs plus the interface status.  XPORT.STATUS STALLs
    /// on firmware that predates this feature; if it returns nil,
    /// `controlInterfacesSupported` stays false and the Settings page hides itself.
    func fetchControlInterfaces() {
        guard let s = transport.getData(VC.XPORT.STATUS, length: 8),
              let status = CtrlIfaceStatus.fromData(s) else {
            DispatchQueue.main.async { self.controlInterfacesSupported = false }
            return
        }
        DispatchQueue.main.async {
            self.controlInterfacesSupported = true
            self.ctrlIfaceStatus = status
        }
        fetchUartCtrlConfig()
        fetchI2cCtrlConfig()
    }

    /// Read the live 8-byte UART control-interface config.
    func fetchUartCtrlConfig() {
        guard let d = transport.getData(VC.XPORT.UART_CONFIG, length: 8),
              let cfg = UartCtrlConfig.fromData(d) else { return }
        DispatchQueue.main.async { self.uartCtrlConfig = cfg }
    }

    /// Read the live 8-byte I2C control-interface config.
    func fetchI2cCtrlConfig() {
        guard let d = transport.getData(VC.XPORT.I2C_CONFIG, length: 8),
              let cfg = I2cCtrlConfig.fromData(d) else { return }
        DispatchQueue.main.async { self.i2cCtrlConfig = cfg }
    }

    /// Read just the interface status (last-apply outcome + live flags).  Cheap
    /// enough to poll after a SET to learn whether the peripheral came up.
    func fetchCtrlIfaceStatus() {
        guard let d = transport.getData(VC.XPORT.STATUS, length: 8),
              let status = CtrlIfaceStatus.fromData(d) else { return }
        DispatchQueue.main.async { self.ctrlIfaceStatus = status }
    }

    /// Apply and persist the UART control-interface config.  This is an OUT
    /// transfer carrying the full 8-byte struct; the firmware validates + applies
    /// it deferred on its main loop and (on success) writes flash, so the outcome
    /// is not available synchronously.  We give the device time to run the deferred
    /// apply, then read back the config and the PIN_CONFIG_* outcome from
    /// XPORT.STATUS and return the UART last-status byte.
    /// USB-only command; must be called off the main thread (it blocks).
    @discardableResult
    func setUartCtrlConfig(_ config: UartCtrlConfig) -> UInt8 {
        let generation = transport.generation
        // 1.1.7 refuses a bad baud or pin at once and leaves XPORT.STATUS
        // alone, so the status read below would report the previous apply.
        if let refused = Self.ctrlIfaceRefusal(transport.setAndWait(VC.XPORT.UART_CONFIG, data: config.toData())) {
            return refused
        }
        // Deferred apply + ~45 ms flash blackout on the device; wait before reading.
        Thread.sleep(forTimeInterval: 0.25)
        // A device switch during the wait means the SET was dropped (or went
        // to the old device) - don't report the new device's status as ours.
        guard transport.generation == generation else { return 0xFF }
        fetchCtrlIfaceStatus()
        fetchUartCtrlConfig()
        if let d = transport.getData(VC.XPORT.STATUS, length: 8),
           let status = CtrlIfaceStatus.fromData(d) {
            return status.uartLastStatus
        }
        return 0xFF
    }

    /// Apply and persist the I2C target control-interface config.  Same deferred
    /// OUT-then-readback flow as `setUartCtrlConfig`; returns the I2C last-status
    /// byte from XPORT.STATUS.  USB-only; call off the main thread.
    @discardableResult
    func setI2cCtrlConfig(_ config: I2cCtrlConfig) -> UInt8 {
        let generation = transport.generation
        if let refused = Self.ctrlIfaceRefusal(transport.setAndWait(VC.XPORT.I2C_CONFIG, data: config.toData())) {
            return refused
        }
        Thread.sleep(forTimeInterval: 0.25)
        // Same device-scoping as setUartCtrlConfig.
        guard transport.generation == generation else { return 0xFF }
        fetchCtrlIfaceStatus()
        fetchI2cCtrlConfig()
        if let d = transport.getData(VC.XPORT.STATUS, length: 8),
           let status = CtrlIfaceStatus.fromData(d) {
            return status.i2cLastStatus
        }
        return 0xFF
    }

    /// The PIN_CONFIG_* byte the Settings page shows for a refused control-
    /// interface SET (VC_ERR_VALUE becomes INVALID_PARAM, the pin errors their
    /// pin codes), 0xFF for no verdict, or nil when the device accepted it.
    static func ctrlIfaceRefusal(_ status: LinkStatus) -> UInt8? {
        guard status != .ok else { return nil }
        return LegacyStatusFamily.pin.byte(for: status) ?? 0xFF
    }

    // MARK: - Control Surfaces

    /// Enumerate Control Surfaces capabilities + live state at connect.  The
    /// caps header (CS.CAPS) doubles as the feature
    /// probe: older firmware STALLs it and the Settings page hides itself.  On
    /// success we cache the type table, every per-noun descriptor, all live
    /// bindings, and the status packet, so the picker UI is built entirely from
    /// device-served tables (spec §4/§8.1).
    func fetchControlSurfaces() {
        // Ask for more than the largest known header: the type table grows as
        // component types are added (40 bytes at caps v3-v9, 44 at v10 with
        // CS_TYPE_DISPLAY), and a request pinned to one version silently
        // truncates the tail that carries the IR and macro counts - so
        // those features would read as absent on newer firmware.  The parser
        // locates that tail from `type_count`, never a fixed offset.
        guard let h = transport.getData(VC.CS.CAPS, length: 64),
              let caps = CsCapsHeader.fromData(h) else {
            DispatchQueue.main.async { self.csCaps = CsCapsHeader(); self.controlSurfacesSupported = false }
            return
        }
        // Records before CS_CHANNEL_MASK_CAPS have another layout, on command
        // numbers this build does not know, so nothing here could be read or edited.
        guard caps.capsVersion >= CS_CHANNEL_MASK_CAPS else {
            DispatchQueue.main.async { self.csCaps = caps; self.controlSurfacesSupported = false }
            return
        }
        // Per-noun descriptors (kind, enum count, unit-encoded range, unit,
        // target addressing, accepted actions).  The picker indexes this array
        // by noun number, so a failed read must leave a hole rather than close
        // the gap: skipping would shift every later noun down one and silently
        // hand the UI the wrong unit, range, and action mask for the rest of
        // the table.  An all-zero descriptor reads as actions == 0, which is
        // already the "unavailable on this platform" encoding (ADAT on RP2040),
        // so the noun simply drops out of the menus.
        var nouns: [CsNounDesc] = []
        for n in 0..<Int(caps.nounCount) {
            let d = transport.getData(VC.CS.NOUN_DESC, value: UInt16(n), length: 12)
            nouns.append(d.flatMap(CsNounDesc.fromData) ?? CsNounDesc())
        }
        DispatchQueue.main.async {
            self.controlSurfacesSupported = true
            self.csCaps = caps
            self.csNounDescs = nouns
        }
        fetchCsStatus()
        for slot in 0..<CS_MAX_BINDINGS {
            fetchCsBinding(slot: slot)
            fetchCsName(slot: slot)
        }
        // IR command sub-slots (only populated when a receiver is configured,
        // but always safe to read - an empty sub-slot reads back all-zero).
        if caps.maxIrCommands > 0 {
            for sub in 0..<min(Int(caps.maxIrCommands), CS_MAX_IR_COMMANDS) {
                fetchCsIrCommand(sub: sub)
            }
        }
        // Macros: both counts sit in the caps tail.
        for m in 0..<min(Int(caps.maxMacros), CS_MAX_MACROS) { fetchCsMacro(m) }
        if caps.maxMacros > 0 { fetchCsExtStatus() }
        // Automation triggers (caps v28).  Cleared otherwise, so the last
        // device's never show against this one's macros.
        if caps.maxMacros > 0, caps.capsVersion >= CS_AUTOMATION_CAPS {
            for m in 0..<min(Int(caps.maxMacros), CS_MAX_MACROS) { fetchCsAutoTrigger(m) }
            fetchCsAutoStatus()
        } else {
            DispatchQueue.main.async {
                self.csAutoTriggers = Array(repeating: CsAutoTrigger(), count: CS_MAX_MACROS)
                self.csAutoStatus = CsAutoStatusPacket()
            }
        }
        // I2C display (caps v10).  The config GET carries the page limit, so it
        // has to land before the page loop.
        if caps.typeCount > UInt8(CS_TYPE_DISPLAY) {
            let pages = fetchCsDisplayCfg()
            if caps.capsVersion >= CS_DISPLAY_POWER_CAPS { fetchCsDisplayPower() }
            for i in 0..<min(Int(pages), CS_MAX_DISPLAY_PAGES) { fetchCsDisplayPage(i) }
            fetchCsDisplayStatus()
        }
        // Auxiliary outputs (caps v18): the component types are the gate.
        if caps.typeCount > UInt8(CS_TYPE_AUX_PWM) {
            fetchCsAuxValues()
        }
    }

    /// Read the live 24-byte binding for one slot into `csBindings[slot]`.
    func fetchCsBinding(slot: Int) {
        guard slot >= 0, slot < CS_MAX_BINDINGS,
              let d = transport.getData(VC.CS.BINDING, value: UInt16(slot), length: 24),
              let bind = CsBinding.fromData(d) else { return }
        DispatchQueue.main.async {
            if slot < self.csBindings.count { self.csBindings[slot] = bind }
        }
    }

    /// Read the device-persistent name for one slot into `csNames[slot]`
    /// (spec §3.4).  Synchronous read of the directory RAM cache; always 32
    /// bytes, NUL-terminated.  Empty when the slot is unnamed.
    func fetchCsName(slot: Int) {
        guard slot >= 0, slot < CS_MAX_BINDINGS,
              let d = transport.getData(VC.CS.SLOT_NAME, value: UInt16(slot), length: UInt16(CS_NAME_LEN)) else { return }
        let name = String(decoding: d.prefix { $0 != 0 }, as: UTF8.self)
        DispatchQueue.main.async {
            if slot < self.csNames.count { self.csNames[slot] = name }
        }
    }

    /// Read one live 16-byte IR command sub-slot into `csIrCommands[sub]`.
    func fetchCsIrCommand(sub: Int) {
        guard sub >= 0, sub < CS_MAX_IR_COMMANDS,
              let d = transport.getData(VC.CS.IR_CMD, value: UInt16(sub), length: 16),
              let cmd = IrCommand.fromData(d) else { return }
        DispatchQueue.main.async {
            if sub < self.csIrCommands.count { self.csIrCommands[sub] = cmd }
        }
    }

    /// Read the status packet (last-apply outcome, dirty flag, active mask,
    /// per-slot health, IR tail).  Cheap enough to poll after a SET.  We always
    /// ask for the v6 length; older firmware short-reads and CsStatusPacket
    /// parses whichever layout comes back.
    func fetchCsStatus() {
        guard let d = transport.getData(VC.CS.STATUS, length: CS_STATUS_LEN),
              let st = CsStatusPacket.fromData(d) else { return }
        DispatchQueue.main.async { self.csStatus = st }
    }

    /// Poll CS.STATUS until a deferred SET/save/revert resolves, i.e.
    /// `lastSlot == expectedSlot` and `lastStatus != CS_STATUS_PENDING`, or the
    /// ~500 ms budget (25 x 20 ms) runs out.  Returns the final status code
    /// (0xFF if no readback ever succeeded).  USB-only; blocks - call off-main.
    func pollCsDeferred(expectedSlot: UInt8) -> UInt8 {
        let generation = transport.generation
        var result: UInt8 = CS_STATUS_PENDING
        for _ in 0..<25 {
            Thread.sleep(forTimeInterval: 0.02)
            // Stop polling if a device switch lands mid-wait - the new
            // device's status says nothing about our deferred apply.
            guard transport.generation == generation else { return 0xFF }
            guard let d = transport.getData(VC.CS.STATUS, length: CS_STATUS_LEN),
                  let st = CsStatusPacket.fromData(d) else { continue }
            if st.lastSlot == expectedSlot && st.lastStatus != CS_STATUS_PENDING {
                result = st.lastStatus
                break
            }
        }
        return result
    }

    /// Apply one Control Surface binding to `slot` (spec §3.2).  SET (0x84) is an OUT transfer carrying the 24-byte binding; the
    /// firmware validates + applies it deferred on its main loop and
    /// stores it by itself.
    /// The outcome is not synchronous: we poll CS.STATUS until
    /// `lastSlot == slot` leaves CS_STATUS_PENDING, then refresh the live
    /// binding + status.  Returns the PIN_CONFIG_* / CS_STATUS_* result (0xFF if
    /// readback failed).  USB-only; must be called off the main thread (blocks).
    @discardableResult
    func setCsBinding(slot: Int, binding: CsBinding) -> UInt8 {
        transport.send(VC.CS.BINDING, value: UInt16(slot), data: binding.toData())
        let result = pollCsDeferred(expectedSlot: UInt8(slot))
        fetchCsBinding(slot: slot)
        // An aux slot that appeared, changed kind or went away moves its live
        // on/off flag and level (a same-type edit keeps them; aux spec 4).
        fetchCsAuxValues()
        fetchCsStatus()
        // Forced: a Control Surfaces busy state is not part of the pin
        // generation, so an answer that was BUSY could look current.
        DispatchQueue.main.async { self.refreshPinMap(force: true) }
        return result
    }

    /// Set (or clear) a slot's name (spec §3.4).  SET (0x8B) is an OUT transfer
    /// applied deferred like a binding.  Send a single NUL
    /// byte to clear.  Returns the PIN_CONFIG_* / CS_STATUS_* result.  USB-only;
    /// must be called off the main thread (blocks on the poll).
    @discardableResult
    func setCsName(slot: Int, name: String) -> UInt8 {
        // Truncate to 31 bytes + implicit NUL (the firmware truncates too).
        var bytes = Array(csTruncated(name, bytes: CS_NAME_LEN - 1).utf8)
        if bytes.isEmpty { bytes = [0] }   // empty payload is INVALID_VALUE; one NUL clears
        transport.send(VC.CS.SLOT_NAME, value: UInt16(slot), data: Data(bytes))
        let result = pollCsDeferred(expectedSlot: UInt8(slot))
        fetchCsName(slot: slot)
        fetchCsStatus()
        return result
    }

    /// Apply one IR command sub-slot (spec §3.6).  SET (0x8D)
    /// carries the 16-byte IrCommand; the outcome is reported with
    /// `lastSlot == 0x80 | sub`.  Send an all-zero record to clear.  Returns the
    /// status code.  USB-only; must be called off the main thread (blocks).
    @discardableResult
    func setCsIrCommand(sub: Int, command: IrCommand) -> UInt8 {
        transport.send(VC.CS.IR_CMD, value: UInt16(sub), data: command.toData())
        let result = pollCsDeferred(expectedSlot: CS_LAST_SLOT_IR_FLAG | UInt8(sub))
        fetchCsIrCommand(sub: sub)
        fetchCsStatus()
        return result
    }

    // MARK: - Control Surfaces: auxiliary outputs (caps v18)
    //
    // An aux output is a CS_TYPE_AUX_OUT / CS_TYPE_AUX_PWM binding: its pin,
    // name and boot behaviour go through the ordinary binding and name SETs.
    // Only the two live values have commands of their own, applied in the
    // firmware's handler with no flash write.  See control_surfaces_aux_spec.md.

    /// Read every live state and level in one transfer (0x05 with wValue
    /// 0xFFFF): sixteen state bytes, then sixteen little-endian 8.8 levels.
    /// Slots that are not an up aux output read zero (aux spec 3.3).  A
    /// pre-v18 device STALLs and the arrays keep their zeros.
    func fetchCsAuxValues() {
        guard let d = transport.getData(VC.CS.AUX_ALL, length: 48),
              d.count >= 48 else { return }
        let b = d.startIndex
        let states = (0..<CS_MAX_BINDINGS).map { d[b + $0] != 0 }
        let levels = (0..<CS_MAX_BINDINGS).map { i -> UInt16 in
            let off = b + CS_MAX_BINDINGS + 2 * i
            return min(UInt16(d[off]) | (UInt16(d[off + 1]) << 8), CS_AUX_LEVEL_MAX_Q8)
        }
        DispatchQueue.main.async {
            self.csAuxState = states
            self.csAuxLevel = levels
        }
    }

    /// Switch one aux output on or off.  Applied in the firmware's handler with
    /// no flash write and no dirty flag, so this is a plain fire-and-forget SET
    /// like a volume change; the device echoes it back on NOTIFY_EVT_CS_AUX.
    func setCsAuxState(_ slot: Int, on: Bool) {
        guard slot >= 0, slot < CS_MAX_BINDINGS else { return }
        self.csAuxState[slot] = on
        guard csAuxSupported else { return }
        transport.send(VC.CS.AUX_STATE, value: UInt16(slot), data: Data([on ? 1 : 0]))
    }

    /// Set a dimmable output's level in percent.  8.8 on the wire, clamped to
    /// 100 %; immediate, like the state above.
    func setCsAuxLevel(_ slot: Int, percent: Float) {
        guard slot >= 0, slot < CS_MAX_BINDINGS else { return }
        let q8 = UInt16(min(Float(CS_AUX_LEVEL_MAX_Q8), max(0, (percent * 256).rounded())))
        self.csAuxLevel[slot] = q8
        guard csAuxSupported else { return }
        transport.send(VC.CS.AUX_LEVEL, value: UInt16(slot), data: Data([UInt8(q8 & 0xFF), UInt8(q8 >> 8)]))
    }

    // MARK: - Control Surfaces: macros (caps v9)

    /// Read one live 132-byte macro (name, step count and all 8 steps) into
    /// `csMacros[index]`.  The GET returns the whole record even though a SET
    /// has to be split into a header plus one write per step.
    func fetchCsMacro(_ index: Int) {
        guard index >= 0, index < CS_MAX_MACROS,
              let d = transport.getData(VC.CS.MACRO, value: UInt16(index), length: CS_MACRO_LEN),
              let macro = CsMacro.fromData(d) else { return }
        DispatchQueue.main.async {
            if index < self.csMacros.count { self.csMacros[index] = macro }
        }
    }

    /// Read the 12-byte extended status: macro record validity plus what the
    /// sequencer is doing right now.
    /// Returns the packet as well as publishing it, so a caller polling the
    /// sequencer can test the result directly instead of reading back the
    /// @Published copy it just scheduled onto the main thread.
    @discardableResult
    func fetchCsExtStatus() -> CsExtStatusPacket? {
        guard let d = transport.getData(VC.CS.EXT_STATUS, length: CS_EXT_STATUS_LEN),
              let st = CsExtStatusPacket.fromData(d) else { return nil }
        DispatchQueue.main.async { if self.csExtStatus != st { self.csExtStatus = st } }
        return st
    }

    /// A deferred SET and its result.  A SET refused at the command never reaches
    /// CS.STATUS, which would still hold the last success under the same tag.
    func setCsDeferred(_ command: VendorCommand, value: UInt16, data: Data, slot: UInt8) -> UInt8 {
        switch transport.setAndWait(command, value: value, data: data) {
        case .ok: return pollCsDeferred(expectedSlot: slot)
        case .vcBusy: return CS_STATUS_BUSY
        case .vcBlocked: return CS_STATUS_WIRED_ONLY
        default: return 0xFF
        }
    }

    /// Apply one macro step.  All-zero clears the step.
    /// wValue packs the step index above the macro index.  Reported with
    /// `lastSlot == 0x60 | macro`, the same tag as the header SET.
    @discardableResult
    func setCsMacroStep(macro: Int, step: Int, value: CsMacroStep) -> UInt8 {
        let wValue = UInt16(step << 8) | UInt16(macro)
        return setCsDeferred(VC.CS.MACRO_STEP, value: wValue, data: value.toData(),
                             slot: CS_LAST_SLOT_MACRO_FLAG | UInt8(macro))
    }

    /// Apply one macro's name and step count (the 36-byte header).
    @discardableResult
    func setCsMacroHeader(_ index: Int, macro: CsMacro) -> UInt8 {
        return setCsDeferred(VC.CS.MACRO_HEADER, value: UInt16(index), data: macro.headerData(),
                             slot: CS_LAST_SLOT_MACRO_FLAG | UInt8(index))
    }

    /// Apply a whole macro: every step first, then the header carrying the
    /// final step count.  That order matters - the spec's recommendation exists
    /// because a macro fired mid-edit must never see a `step_count` reaching
    /// past the steps actually written.  Returns the first failing status, or
    /// success.  USB-only; must be called off the main thread (blocks).
    @discardableResult
    func setCsMacro(_ index: Int, macro: CsMacro) -> UInt8 {
        var worst: UInt8 = PIN_CONFIG_SUCCESS
        let generation = transport.generation
        // The sequencer reads the live steps, so a run in progress would go on into the new ones.
        if let st = fetchCsExtStatus(), Int(st.macroRunning) == index {
            _ = transport.setAndWait(VC.CS.MACRO_CANCEL)
        }
        for (s, step) in macro.steps.enumerated() where s < CS_MAX_MACRO_STEPS {
            guard transport.generation == generation else { return 0xFF }
            let r = setCsMacroStep(macro: index, step: s, value: step)
            if r != PIN_CONFIG_SUCCESS && worst == PIN_CONFIG_SUCCESS { worst = r }
        }
        guard transport.generation == generation else { return 0xFF }
        let r = setCsMacroHeader(index, macro: macro)
        if r != PIN_CONFIG_SUCCESS && worst == PIN_CONFIG_SUCCESS { worst = r }
        fetchCsMacro(index)
        fetchCsStatus()
        fetchCsExtStatus()
        return worst
    }

    /// Fire a macro now, or cancel the running one with
    /// `CS_MACRO_FIRE_CANCEL`.  Immediate, not deferred: the reply is the
    /// accept/reject status, and the sequence then runs on the device.  Firing
    /// while another macro runs cancels that one at its current step boundary.
    @discardableResult
    func csMacroFire(_ index: UInt16) -> UInt8 {
        let status = index == CS_MACRO_FIRE_CANCEL
            ? transport.setAndWait(VC.CS.MACRO_CANCEL)
            : transport.setAndWait(VC.CS.MACRO_FIRE, value: index)
        fetchCsExtStatus()
        switch status {
        case .ok: return PIN_CONFIG_SUCCESS
        case .vcBusy: return CS_STATUS_BUSY          // a revert is running
        case .vcState: return CS_STATUS_CONDITION_FALSE   // its conditions apply to manual runs
        case .vcBlocked: return CS_STATUS_WIRED_ONLY
        case .vcValue: return CS_STATUS_INVALID_MACRO
        default: return 0xFF
        }
    }

    // MARK: - Control Surfaces: I2C display (caps v10)

    /// Read the display config, returning the device's page-slot count so the
    /// caller can size its page loop.  CS.DISPLAY_CAPS (4 bytes: page slots,
    /// model count) and CS.DISPLAY_CONFIG (the 12-byte config) are two reads.
    @discardableResult
    func fetchCsDisplayCfg() -> UInt8 {
        guard let caps = transport.getData(VC.CS.DISPLAY_CAPS, length: 4), caps.count >= 2,
              let d = transport.getData(VC.CS.DISPLAY_CONFIG, length: 12),
              let cfg = CsDisplayCfg.fromData(d, offset: 0) else { return 0 }
        let b = caps.startIndex
        let maxPages = caps[b], modelCount = caps[b + 1]
        DispatchQueue.main.async {
            self.csDisplayMaxPages = maxPages
            self.csDisplayModelCount = modelCount
            self.csDisplayCfg = cfg
        }
        return maxPages
    }

    /// Read when the idle panel dims and switches off (caps v31).  While a newer
    /// edit waits to go out the read is dropped, or it would undo that edit.
    func fetchCsDisplayPower() {
        guard let d = transport.getData(VC.CS.DISPLAY_POWER, length: CS_DISPLAY_POWER_LEN),
              let power = CsDisplayPower.fromData(d) else { return }
        DispatchQueue.main.async {
            self.displayPendingLock.lock()
            let superseded = self.pendingDisplayPower != nil
            self.displayPendingLock.unlock()
            if !superseded { self.csDisplayPower = power }
        }
    }

    /// Read one 24-byte page record into `csDisplayPages[index]`.  While a newer
    /// edit of the page is outstanding the read is dropped: publishing it would
    /// put the older page back under the user's next click.
    func fetchCsDisplayPage(_ index: Int, finishingEdit: Bool = false) {
        guard index >= 0, index < CS_MAX_DISPLAY_PAGES else { return }
        let page = transport.getData(VC.CS.DISPLAY_PAGE, value: UInt16(index), length: CS_DISPLAY_PAGE_LEN)
            .flatMap(CsDisplayPage.fromData)
        DispatchQueue.main.async {
            if finishingEdit { self.displayPageEdits[index, default: 1] -= 1 }
            guard let page, self.displayPageEdits[index, default: 0] == 0,
                  index < self.csDisplayPages.count else { return }
            self.csDisplayPages[index] = page
        }
    }

    /// Read the live display state: whether the panel came up, what it shows,
    /// and the running I2C abort count.
    @discardableResult
    func fetchCsDisplayStatus() -> CsDisplayStatus? {
        guard let d = transport.getData(VC.CS.DISPLAY_STATUS, length: CS_DISPLAY_STATUS_LEN),
              let st = CsDisplayStatus.fromData(d) else { return nil }
        DispatchQueue.main.async { self.csDisplayStatus = st }
        return st
    }

    /// Apply the display config (reported with `lastSlot`
    /// 0x50).  USB-only; must be called off the main thread (blocks on poll).
    ///
    /// Serialized with the page SETs below: the firmware tags the config bare
    /// and pages `0x50 | page`, so the config and page 0 arrive under the same
    /// byte.  One display SET at a time keeps that from being ambiguous, and
    /// these are auto-applied from the UI as the user edits, which is exactly
    /// the case that would otherwise overlap.
    @discardableResult
    func setCsDisplayCfg(_ cfg: CsDisplayCfg) -> UInt8 {
        displaySetQueue.sync { performDisplayCfgSet(cfg) }
    }

    /// The write itself.  Assumes the caller already holds `displaySetQueue`;
    /// `setCsDisplayCfg` takes it, and `queueDisplayCfg` runs on it.
    private func performDisplayCfgSet(_ cfg: CsDisplayCfg) -> UInt8 {
        var cfg = cfg
        // Byte 10 was reserved before caps v24, which refuses a config carrying it.
        if csCaps.capsVersion < 24 { cfg.scrollStep = 0 }
        transport.send(VC.CS.DISPLAY_CONFIG, data: cfg.toData())
        let result = pollCsDeferred(expectedSlot: CS_LAST_SLOT_DISPLAY_FLAG)
        fetchCsDisplayCfg()
        fetchCsStatus()
        fetchCsDisplayStatus()
        // These apply live as the user edits, so nothing waits on a return
        // value; publish the outcome or a rejection would be invisible - the
        // row would just snap back when the re-fetch landed.
        DispatchQueue.main.async { self.csDisplayLastStatus = result }
        return result
    }

    /// Queue a config write, replacing any that has not gone out yet.  These
    /// come from live UI edits (a scroll wheel commits per detent), so sending
    /// every intermediate value would be a queue of stale round trips.
    func queueDisplayCfg(_ cfg: CsDisplayCfg) {
        displayPendingLock.lock(); pendingDisplayCfg = cfg; displayPendingLock.unlock()
        displaySetQueue.async { [weak self] in
            guard let self else { return }
            self.displayPendingLock.lock()
            let next = self.pendingDisplayCfg
            self.pendingDisplayCfg = nil
            self.displayPendingLock.unlock()
            guard let next else { return }   // a later edit already carried it
            _ = self.performDisplayCfgSet(next)
        }
    }

    /// Apply the panel power, reported with the config's `lastSlot`, so it shares
    /// the display queue.  Blocks; call off the main thread.
    @discardableResult
    func setCsDisplayPower(_ power: CsDisplayPower) -> UInt8 {
        displaySetQueue.sync { performDisplayPowerSet(power) }
    }

    private func performDisplayPowerSet(_ power: CsDisplayPower) -> UInt8 {
        transport.send(VC.CS.DISPLAY_POWER, data: power.toData())
        let result = pollCsDeferred(expectedSlot: CS_LAST_SLOT_DISPLAY_FLAG)
        fetchCsDisplayPower()
        fetchCsStatus()
        fetchCsDisplayStatus()
        DispatchQueue.main.async { self.csDisplayLastStatus = result }
        return result
    }

    /// Queue a panel power write, replacing any that has not gone out yet.
    func queueDisplayPower(_ power: CsDisplayPower) {
        displayPendingLock.lock(); pendingDisplayPower = power; displayPendingLock.unlock()
        displaySetQueue.async { [weak self] in
            guard let self else { return }
            self.displayPendingLock.lock()
            let next = self.pendingDisplayPower
            self.pendingDisplayPower = nil
            self.displayPendingLock.unlock()
            guard let next else { return }   // a later edit already carried it
            _ = self.performDisplayPowerSet(next)
        }
    }

    /// Same for one page slot; edits to different pages do not displace each
    /// other.  Main thread only.
    func queueDisplayPage(_ index: Int, _ page: CsDisplayPage) {
        displayPendingLock.lock()
        let replaced = pendingDisplayPages.updateValue(page, forKey: index)
        displayPendingLock.unlock()
        if replaced == nil { displayPageEdits[index, default: 0] += 1 }
        displaySetQueue.async { [weak self] in
            guard let self else { return }
            self.displayPendingLock.lock()
            let next = self.pendingDisplayPages.removeValue(forKey: index)
            self.displayPendingLock.unlock()
            guard let next else { return }
            _ = self.performDisplayPageSet(index, page: next, finishingEdit: true)
        }
    }

    /// Apply one page (all-zero clears it), reported with `lastSlot` 0x50 | page.
    @discardableResult
    func setCsDisplayPage(_ index: Int, page: CsDisplayPage) -> UInt8 {
        displaySetQueue.sync { performDisplayPageSet(index, page: page) }
    }

    private func performDisplayPageSet(_ index: Int, page: CsDisplayPage, finishingEdit: Bool = false) -> UInt8 {
        transport.send(VC.CS.DISPLAY_PAGE, value: UInt16(index), data: page.toData())
        let result = pollCsDeferred(expectedSlot: CS_LAST_SLOT_DISPLAY_FLAG | UInt8(index))
        fetchCsDisplayPage(index, finishingEdit: finishingEdit)
        fetchCsStatus()
        DispatchQueue.main.async { self.csDisplayLastStatus = result }
        return result
    }

    /// Arm the IR learn listener (CS.IR_LEARN_ARM; spec §3.6.1).  The
    /// device listens on the receiver for up to 10 s for the next cleanly
    /// decoded remote button.  `.noReceiver` if it STALLs (no live IR
    /// component -> CS_STATUS_NO_IR).  USB-only.
    ///
    /// Takes the device lock for the whole learn window, so another session
    /// cannot rewrite the IR setup mid-learn.  It is released by the read
    /// that ends the learn, by cancel, or by `csIrLearnEnd`.
    @discardableResult
    func csIrLearnArm() -> CsIrLearnArmResult {
        guard transport.acquireDeviceLock(reason: "Learning an IR code", timeout: Self.irLearnLockTimeout) else {
            return .locked
        }
        irLearnLock.held = true
        // VC_ERR_STATE: no receiver bound; VC_ERR_BUSY: a revert is running.
        guard transport.setAndWait(VC.CS.IR_LEARN_ARM) == .ok else {
            csIrLearnEnd()
            return .noReceiver
        }
        return .armed
    }

    /// The 10 s learn window plus the UI's polling margin.
    static let irLearnLockTimeout: TimeInterval = 15

    /// Cancel an armed IR learn (CS.IR_LEARN_CANCEL); state returns to idle.
    func csIrLearnCancel() {
        defer { csIrLearnEnd() }
        _ = transport.setAndWait(VC.CS.IR_LEARN_CANCEL)
    }

    /// Read the current IR learn result (CS.IR_LEARN_STATUS, 8 bytes;
    /// spec §3.6.1): the state and, when done, the captured protocol + code.
    /// USB-only; safe to poll while armed.  A result that is no longer armed
    /// ends the learn and releases its lock.
    func csIrLearnRead() -> CsIrLearnResult? {
        guard let d = transport.getData(VC.CS.IR_LEARN_STATUS, length: 8) else { return nil }
        let result = CsIrLearnResult.fromData(d)
        if let r = result, r.state != CS_IR_LEARN_STATE_ARMED { csIrLearnEnd() }
        return result
    }

    /// Release the learn's lock without a device round-trip (the window
    /// closed, the device switched, or polling gave up).  Idempotent, so it
    /// never drops a lock a later flow of this session took.
    func csIrLearnEnd() {
        guard irLearnLock.take() else { return }
        transport.releaseDeviceLock()
    }

    // MARK: - Firmware install

    /// Restart the device into the bootloader for an install, holding the
    /// device lock so no other session writes to a device about to vanish.
    /// The lock normally dies with the hub's router when the device drops off
    /// the bus; `releaseFirmwareInstallLock` covers a restart that never
    /// happened.  `completion` (main thread) gets false when the lock was
    /// refused and nothing was sent.
    func enterBootloaderForInstall(completion: @escaping (Bool) -> Void) {
        // Every caller gates on `canEnterBootloader`; this keeps a remote
        // board out of BOOTSEL even if one does not (see `isRemoteBoard`).
        guard !isRemoteBoard else {
            DispatchQueue.main.async { completion(false) }
            return
        }
        let transport = self.transport
        if legacyFirmwareVersion != nil {
            // A 1.1.6 board has no router, so there is no lock to take.  Its
            // old request may STALL on firmware too old to have it; the update
            // window then keeps asking the user to hold BOOTSEL, so this still
            // reports "sent" (false means only "another session holds the lock").
            DispatchQueue.global(qos: .userInitiated).async {
                let status = transport.enterLegacyBootloader()
                if status == .error || status == .unsupported {
                    print("[FIRMWARE] legacy ENTER_BOOTLOADER not taken: \(status)")
                }
                DispatchQueue.main.async { completion(true) }
            }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            guard transport.acquireDeviceLock(reason: "Installing firmware", timeout: DeviceLock.maxTimeout) else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            self.firmwareInstallLock.held = true
            // The board acknowledges, then drops off the bus to reboot.
            _ = transport.setAndWait(VC.SYS.ENTER_BOOTLOADER, timeout: 3)
            DispatchQueue.main.async { completion(true) }
        }
    }

    /// Called when the install ends, however it ends.  Idempotent.
    func releaseFirmwareInstallLock() {
        guard firmwareInstallLock.take() else { return }
        transport.releaseDeviceLock()
    }

    // MARK: - Signal Generator

    /// Enumerate siggen capabilities + live state at connect.  The caps
    /// header (MEAS.SIGGEN_CAPS) doubles as the feature
    /// probe: older firmware STALLs it and the Tools window shows its
    /// unsupported notice.  On success we cache every per-type descriptor
    /// (the authoritative parameter ranges/defaults, spec §3.4) plus the
    /// applied config and status, and seed the editing draft.
    func fetchSiggen() {
        guard let h = transport.getData(VC.MEAS.SIGGEN_CAPS, length: 8),
              let caps = SiggenCapsHeader.fromData(h) else {
            DispatchQueue.main.async { self.siggenSupported = false }
            return
        }
        var descs: [SiggenTypeDesc] = []
        for t in 0..<Int(caps.typeCount) {
            guard let d = transport.getData(VC.MEAS.SIGGEN_TYPE_DESC, value: UInt16(t), length: 62),
                  let desc = SiggenTypeDesc.fromData(d) else { continue }
            descs.append(desc)
        }
        // The applied config: a zeroed struct (channelMask == 0) means
        // nothing was ever staged - keep the local draft in that case.
        let applied = transport.getData(VC.MEAS.SIGGEN_CONFIG, length: 36)
            .flatMap(SiggenConfig.fromData)
        DispatchQueue.main.async {
            self.siggenSupported = true
            self.siggenCaps = caps
            self.siggenTypeDescs = descs
            if let cfg = applied, cfg.channelMask != 0 {
                self.siggenDraft = cfg
            } else {
                // Clamp the default draft mask to this platform's outputs.
                self.siggenDraft.channelMask &= caps.validChannelMask
                if self.siggenDraft.channelMask == 0 { self.siggenDraft.channelMask = 1 }
            }
        }
        fetchSiggenStatus()
    }

    /// Read the 16-byte live status (state, elapsed, cycles, sweep freq)
    /// into `siggenStatus`.  Cheap enough to poll while running.
    /// `poll`: the Test Signals window's periodic refresh.
    func fetchSiggenStatus(poll: Bool = false) {
        let read = poll ? transport.pollData(VC.MEAS.SIGGEN_STATUS, length: 16)
                        : transport.getData(VC.MEAS.SIGGEN_STATUS, length: 16)
        guard let d = read,
              let st = SiggenStatus.fromData(d) else { return }
        DispatchQueue.main.async { self.siggenStatus = st }
    }

    /// Stage a config (OUT, 36 bytes).  Never auto-starts; if the generator
    /// is already running the firmware restarts it with a fade
    /// (stop_reason = RECONFIG), which is what makes live editing safe.
    func siggenSetConfig(_ cfg: SiggenConfig) {
        transport.send(VC.MEAS.SIGGEN_CONFIG, data: cfg.toData())
    }

    /// Issue a parameterless transport action (MEAS.SIGGEN_START, _STOP or
    /// _STOP_NOW, each a zero-length SET).  Returns false on a refusal (unknown action, or START with no staged
    /// config).  Blocks; call off the main thread.
    @discardableResult
    func siggenControl(_ action: UInt16) -> Bool {
        let command: VendorCommand
        switch action {
        case SIGGEN_CTL_STOP: command = VC.MEAS.SIGGEN_STOP
        case SIGGEN_CTL_START: command = VC.MEAS.SIGGEN_START
        case SIGGEN_CTL_STOP_NOW: command = VC.MEAS.SIGGEN_STOP_NOW
        default: return false
        }
        return transport.setAndWait(command) == .ok
    }

    /// Stage `cfg` and start (or restart) the generator, then refresh the
    /// status.  The send is queued ahead of the control read on the USB
    /// serial queue, so ordering is guaranteed.  Blocks; call off main.
    func siggenStart(with cfg: SiggenConfig) {
        siggenSetConfig(cfg)
        siggenControl(SIGGEN_CTL_START)
        fetchSiggenStatus()
    }

    /// Stop the generator (faded by default, hard stop when `immediate`),
    /// then refresh the status.  Blocks; call off main.
    func siggenStop(immediate: Bool = false) {
        siggenControl(immediate ? SIGGEN_CTL_STOP_NOW : SIGGEN_CTL_STOP)
        fetchSiggenStatus()
    }

    /// Play the channel-ID ident tone on a single output (matrix output index
    /// 0..8) so a listener can physically locate it.  Stages a CHANNEL_ID
    /// config masked to just that output and starts it: the firmware's walk
    /// position latches to the lowest set mask bit, so it plays exactly
    /// (index + 1) pentatonic blips at that channel's pitch (spec §2.2).  Two
    /// passes then auto-complete to idle - brief but unmistakable.
    ///
    /// Transient, never persisted; leaves the Signal Generator editing draft
    /// untouched (a running user signal is restarted as the ident and resumes
    /// only if the user restarts it).  No-op when the firmware has no
    /// generator.  Dispatches the blocking USB work off the caller's thread,
    /// so it is safe to invoke directly from a menu action on the main thread.
    func identifyOutput(_ outputIndex: Int) {
        guard siggenSupported, outputIndex >= 0, outputIndex < 16 else { return }
        let bit = UInt16(1) << UInt16(outputIndex)
        // Clamp to the platform's valid outputs (caps mask is authoritative);
        // fall back to the raw bit before the first caps fetch.
        let validMask = siggenCaps.validChannelMask != 0 ? siggenCaps.validChannelMask : bit
        let mask = bit & validMask
        guard mask != 0 else { return }
        let cfg = SiggenConfig(
            signalType: SIGGEN_CHANNEL_ID,
            channelMask: mask,
            levelDB: -12.0,        // spec §13.4 ident level; trim/volume still apply
            repeatCount: 2,        // two passes over the single channel, then idle
            p1: 120.0)             // 120 ms blips (CHANNEL_ID default)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.siggenStart(with: cfg)
        }
    }

    // MARK: - Bulk Parameter Transfer

    /// Fetches all DSP parameters in a single STORE.ALL_PARAMS transfer.
    /// Parses the flat WireBulkParams structure (unified channel model: inputs
    /// 0..N-1, outputs follow) and updates all published properties.  Returns
    /// true on a payload of the current wire version, false otherwise.
    @discardableResult
    func fetchAllParams(markDisconnectedOnFailure: Bool = true) -> Bool {
        let generation = transport.generation
        let result = transport.get(VC.STORE.ALL_PARAMS, length: BULK_PARAMS_SIZE)
        guard case .success(let data) = result else {
            // LOCKED means another session is mid-flow on a live device, not a
            // dead link; the notifications from its writes resync us after.  A
            // read that failed because a newer connection replaced the one it
            // was issued on says nothing about that newer one.
            if markDisconnectedOnFailure, result != .failure(.locked), transport.generation == generation {
                self.transport.markDisconnected()
            }
            return false
        }
        // The bulk image is all-or-nothing: only the full, current layout is
        // accepted.  A short or wrong-version payload means incompatible
        // firmware - the device is still connected, so don't disconnect (avoids
        // a reconnect loop); just record the version so the UI can react.
        // Requiring the full size keeps the last section in range along with
        // every section before it.
        guard data.count >= Int(BULK_PARAMS_SIZE), Int(data[0]) == WIRE_FORMAT_VERSION else {
            DispatchQueue.main.async { self.firmwareWireFormatVersion = Int(data.first ?? 0) }
            return false
        }

        // --- Header (offset 0, 16 bytes) ---
        let formatVersion = data[0]
        let platformId = data[1]
        let numCh = min(Int(data[2]), WIRE_MAX_CHANNELS)          // total channels (6 / 16)
        let numOutCh = min(Int(data[3]), WIRE_MAX_OUTPUT_CHANNELS) // output channels (4 / 8)
        let numInCh = max(min(Int(data[4]), MAX_MATRIX_INPUTS), BASE_MATRIX_INPUTS)  // input channels (2 / 8)
        let platform: String
        switch platformId {
        case 1:  platform = "RP2350"
        case 2:  platform = "STM32H723"
        default: platform = "RP2040"
        }

        // --- Bypass and loudness ---
        let bypassVal = data[BULK_BYPASS_OFFSET] != 0
        let loudnessEn = data[BULK_LOUDNESS_OFFSET] != 0
        let loudnessTreble = data[BULK_LOUDNESS_OFFSET + 1] != 0
        let loudnessMask = UInt16(data[BULK_LOUDNESS_OFFSET + 2]) | (UInt16(data[BULK_LOUDNESS_OFFSET + 3]) << 8)
        let loudnessRef: Float = data.withUnsafeBytes { $0.load(fromByteOffset: BULK_LOUDNESS_OFFSET + 4, as: Float.self) }
        let loudnessInt: Float = data.withUnsafeBytes { $0.load(fromByteOffset: BULK_LOUDNESS_OFFSET + 8, as: Float.self) }

        // --- Crossfeed (offset 32) ---
        let cfEnabled = data[BULK_CROSSFEED_OFFSET] != 0
        let cfPreset = Int(data[BULK_CROSSFEED_OFFSET + 1])
        let cfITD = data[BULK_CROSSFEED_OFFSET + 2] != 0
        // Output-pair mask lives in the former reserved byte at offset 3 (V20+).
        let cfOutputMask = data[BULK_CROSSFEED_OFFSET + 3]
        let cfFreq: Float = data.withUnsafeBytes { $0.load(fromByteOffset: BULK_CROSSFEED_OFFSET + 4, as: Float.self) }
        let cfFeed: Float = data.withUnsafeBytes { $0.load(fromByteOffset: BULK_CROSSFEED_OFFSET + 8, as: Float.self) }

        // --- Delays (float[16]) ---
        var delays = [Int: Float]()
        for i in 0..<numCh {
            delays[i] = data.withUnsafeBytes { $0.load(fromByteOffset: BULK_DELAYS_OFFSET + i * 4, as: Float.self) }
        }

        // --- Matrix crosspoints (crosspoints[8][8] inline) ---
        // Backing arrays are always MAX_MATRIX_INPUTS rows; rows beyond numInCh
        // stay disabled / 0 dB on stereo firmware.
        var routing = Array(repeating: Array(repeating: false, count: WIRE_MAX_OUTPUT_CHANNELS), count: MAX_MATRIX_INPUTS)
        var mxGain = Array(repeating: Array(repeating: Float(0.0), count: WIRE_MAX_OUTPUT_CHANNELS), count: MAX_MATRIX_INPUTS)
        var mxInvert = Array(repeating: Array(repeating: false, count: WIRE_MAX_OUTPUT_CHANNELS), count: MAX_MATRIX_INPUTS)
        for input in 0..<numInCh {
            for output in 0..<numOutCh {
                let base = BULK_CROSSPOINT_OFFSET + (input * WIRE_MAX_OUTPUT_CHANNELS + output) * WIRE_CROSSPOINT_SIZE
                routing[input][output] = data[base] != 0
                mxInvert[input][output] = data[base + 1] != 0
                mxGain[input][output] = data.withUnsafeBytes { $0.load(fromByteOffset: base + 4, as: Float.self) }
            }
        }

        // --- Matrix outputs (WireOutputChannel[8]) ---
        var outEnabled = Array(repeating: false, count: WIRE_MAX_OUTPUT_CHANNELS)
        var outMuted = Array(repeating: false, count: WIRE_MAX_OUTPUT_CHANNELS)
        var outGain = Array(repeating: Float(0.0), count: WIRE_MAX_OUTPUT_CHANNELS)
        var outDelay = Array(repeating: Float(0.0), count: WIRE_MAX_OUTPUT_CHANNELS)
        for output in 0..<numOutCh {
            let base = BULK_OUTPUTS_OFFSET + output * 12
            outEnabled[output] = data[base] != 0
            outMuted[output] = data[base + 1] != 0
            outGain[output] = data.withUnsafeBytes { $0.load(fromByteOffset: base + 4, as: Float.self) }
            outDelay[output] = data.withUnsafeBytes { $0.load(fromByteOffset: base + 8, as: Float.self) }
        }

        // --- Wiring: output pins (PWM left), PWM right pins and PWM levels ---
        let numPins = numOutCh / 2
        var pins = OUTPUT_PIN_DEFAULTS
        var pinsR = OUTPUT_PIN_R_DEFAULTS
        var pwmLevels = [UInt8](repeating: PWM_LEVEL_DEFAULT, count: WIRE_MAX_PIN_OUTPUTS)
        for i in 0..<min(numPins, WIRE_MAX_PIN_OUTPUTS) {
            pins[i] = data[BULK_OUTPUT_PINS_OFFSET + i]
            pinsR[i] = data[BULK_OUTPUT_PINS_R_OFFSET + i]
            pwmLevels[i] = min(data[BULK_PWM_LEVELS_OFFSET + i], PWM_LEVEL_HIGH)
        }
        let outputBlock = OutputBlock(raw: data[BULK_OUTPUT_BLOCK_OFFSET], slots: max(1, numPins),
                                      hasSwitch: platform == "RP2350")

        // --- EQ bands (eq[16][12]) ---
        // WireBandParams layout: type(1) bypass(1) reserved(2) freq(4) q(4) gain_db(4)
        let bandsInFirmware = 12
        let bandsInApp = 10
        var channelFilters = [Int: [FilterParams]]()
        for ch in 0..<numCh {
            var bands = [FilterParams]()
            bands.reserveCapacity(bandsInApp)
            for band in 0..<bandsInApp {
                let base = BULK_EQ_OFFSET + (ch * bandsInFirmware + band) * WIRE_BAND_PARAMS_SIZE
                let typeByte = data[base]
                let bypassByte = data[base + 1]
                let freq: Float = data.withUnsafeBytes { $0.load(fromByteOffset: base + 4, as: Float.self) }
                let q: Float = data.withUnsafeBytes { $0.load(fromByteOffset: base + 8, as: Float.self) }
                let gain: Float = data.withUnsafeBytes { $0.load(fromByteOffset: base + 12, as: Float.self) }
                let type = FilterType(rawValue: Int(typeByte)) ?? .flat
                var fp = FilterParams(
                    type: type,
                    freq: freq,
                    q: q,
                    gain: gain,
                    bypass: bypassByte == 1
                )
                // Reserved bytes 2-3 carry qp_x512 for LT bands (V22+), zero
                // otherwise; little-endian u16.
                if type == .linkwitzTransform {
                    let qpRaw: UInt16 = data.withUnsafeBytes { $0.load(fromByteOffset: base + 2, as: UInt16.self) }
                    fp.qp = FilterParams.decodeQp(qpRaw)
                }
                bands.append(fp)
            }
            channelFilters[ch] = bands
        }

        // --- Channel names (names[16][32]) ---
        var names = [String](repeating: "", count: WIRE_MAX_CHANNELS)
        for ch in 0..<numCh {
            let base = BULK_CHANNEL_NAMES_OFFSET + ch * 32
            let end = min(base + 32, data.count)
            names[ch] = Self.decodeStoredName(data[base..<end])
        }

        // --- Wiring: output types and I2S clocks ---
        var slotTypes: [UInt8] = [0, 0, 0, 0]
        for i in 0..<4 { slotTypes[i] = data[BULK_OUTPUT_TYPES_OFFSET + i] }
        let bckPin = data[BULK_I2S_BCK_PIN_OFFSET]
        let mckPinVal = data[BULK_MCK_PIN_OFFSET]
        let mckEn = data[BULK_MCK_ENABLED_OFFSET] != 0
        let mckMult = data[BULK_MCK_MULTIPLIER_OFFSET] == 1 ? 256 : 128
        let clockPinMode = data[BULK_I2S_CLOCK_PIN_MODE_OFFSET]
        let bckPinSlaveRaw = data[BULK_I2S_BCK_PIN_SLAVE_OFFSET]

        // --- Volume Leveller ---
        let lvlEnabled = data[BULK_LEVELLER_OFFSET] != 0
        let lvlSpeed = Int(data[BULK_LEVELLER_OFFSET + 1])
        let lvlLookahead = data[BULK_LEVELLER_OFFSET + 2] != 0
        let lvlAmount: Float = data.withUnsafeBytes { $0.load(fromByteOffset: BULK_LEVELLER_OFFSET + 4, as: Float.self) }
        let lvlMaxGain: Float = data.withUnsafeBytes { $0.load(fromByteOffset: BULK_LEVELLER_OFFSET + 8, as: Float.self) }
        let lvlGateDB: Float = data.withUnsafeBytes { $0.load(fromByteOffset: BULK_LEVELLER_OFFSET + 12, as: Float.self) }
        let lvlDetectorMask = data[BULK_LEVELLER_OFFSET + 16]   // V18: bit k = input channel k feeds detector
        let lvlApplyMask = data[BULK_LEVELLER_OFFSET + 17]      // V18: bit k = gain applied to input channel k

        // --- Per-Input Preamp (preamp_db[8]) ---
        var preampAll = Array(repeating: Float(0.0), count: MAX_MATRIX_INPUTS)
        for ch in 0..<numInCh {
            preampAll[ch] = data.withUnsafeBytes { $0.load(fromByteOffset: BULK_PREAMP_OFFSET + ch * 4, as: Float.self) }
        }

        // --- Master Volume ---
        let masterVol: Float = data.withUnsafeBytes { $0.load(fromByteOffset: BULK_MASTER_VOLUME_OFFSET, as: Float.self) }

        // --- Input source, and the wiring of every input (a pin or count of 0
        // is unset and keeps the live default) ---
        let bulkInputSource = Int(data[BULK_INPUT_SOURCE_OFFSET])
        let bulkSpdifRxPin = data[BULK_SPDIF_RX_PIN_OFFSET]
        let bulkSpdifRxPinsExt: [UInt8] = [data[BULK_SPDIF_RX_PIN_EXT_OFFSET],
                                           data[BULK_SPDIF_RX_PIN_EXT_OFFSET + 1],
                                           data[BULK_SPDIF_RX_PIN4_OFFSET]]
        let bulkInputBlocks = InputBlocks(data[BULK_INPUT_BLOCKS_OFFSET])
        let bulkI2SRxPin = data[BULK_I2S_RX_PIN_OFFSET]
        let bulkI2SRxPinsExt = (0..<3).map { data[BULK_I2S_RX_PIN_EXT_OFFSET + $0] }
        let bulkI2SInputRateP1 = data[BULK_I2S_INPUT_RATE_P1_OFFSET]
        let bulkI2SInputChannels = Int(data[BULK_I2S_INPUT_CHANNELS_OFFSET])
        let bulkI2SClockMode = data[BULK_I2S_CLOCK_MODE_OFFSET]
        let bulkAdatInputPin = data[BULK_ADAT_INPUT_PIN_OFFSET]
        let bulkAdatInputEnabled = data[BULK_ADAT_INPUT_ENABLED_OFFSET] != 0
        let bulkAdatInputClockMode = data[BULK_ADAT_INPUT_CLOCK_MODE_OFFSET] == 1
            ? ADAT_INPUT_CLOCK_MODE_SLAVE : ADAT_INPUT_CLOCK_MODE_MASTER

        // --- What the active preset recalls ---
        let bulkRecall = PresetRecall(rawValue: data[BULK_PRESET_RECALL_OFFSET])

        // --- LG Sound Sync: only `enabled` honoured on SET ---
        let bulkLgEnabled = data[BULK_LG_OFFSET] != 0

        // --- User Volume ---
        let bulkUserVolume: Float = data.withUnsafeBytes { $0.load(fromByteOffset: BULK_USER_VOLUME_OFFSET, as: Float.self) }

        // --- DAC Hardware Mute (16 bytes) ---
        let bulkDacHwMute = DacHwMuteConfig.fromData(data.subdata(in: BULK_DAC_HW_MUTE_OFFSET..<(BULK_DAC_HW_MUTE_OFFSET + 16))) ?? DacHwMuteConfig()

        // --- Crossovers, one row per output, kept by EQ channel ---
        var bulkCrossovers = [Int: [FilterParams]]()
        for output in 0..<numOutCh {
            var bands: [FilterParams] = []
            bands.reserveCapacity(WIRE_MAX_XOVER_BANDS)
            for band in 0..<WIRE_MAX_XOVER_BANDS {
                let base = BULK_CROSSOVER_OFFSET + (output * WIRE_MAX_XOVER_BANDS + band) * WIRE_BAND_PARAMS_SIZE
                let typeByte = data[base]
                let bypassByte = data[base + 1]
                let freq: Float = data.withUnsafeBytes { $0.load(fromByteOffset: base + 4, as: Float.self) }
                let q: Float = data.withUnsafeBytes { $0.load(fromByteOffset: base + 8, as: Float.self) }
                let gain: Float = data.withUnsafeBytes { $0.load(fromByteOffset: base + 12, as: Float.self) }
                bands.append(FilterParams(
                    type: FilterType(rawValue: Int(typeByte)) ?? .flat,
                    freq: max(freq, 10),
                    q: q > 0 ? q : 0.707,
                    gain: gain,
                    bypass: bypassByte == 1
                ))
            }
            bulkCrossovers[numInCh + output] = bands
        }

        // --- Wiring: ADAT output (a pin of 0 is the platform default) ---
        let bulkAdatEnabled = data[BULK_ADAT_ENABLED_OFFSET] != 0
        let bulkAdatPinRaw = data[BULK_ADAT_PIN_OFFSET]
        let bulkAdatPin = bulkAdatPinRaw == 0 ? ADAT_PIN_DEFAULT : bulkAdatPinRaw

        // --- Psychoacoustic Bass (WirePsybassParams, 24 bytes) ---
        let pbEnabled = data[BULK_PSYBASS_OFFSET] != 0
        let pbOutputMask = UInt16(data[BULK_PSYBASS_OFFSET + 2]) | (UInt16(data[BULK_PSYBASS_OFFSET + 3]) << 8)
        let pbCutoff: Float = data.withUnsafeBytes { $0.load(fromByteOffset: BULK_PSYBASS_OFFSET + 4, as: Float.self) }
        let pbHarmonics: Float = data.withUnsafeBytes { $0.load(fromByteOffset: BULK_PSYBASS_OFFSET + 8, as: Float.self) }
        let pbDrive: Float = data.withUnsafeBytes { $0.load(fromByteOffset: BULK_PSYBASS_OFFSET + 12, as: Float.self) }
        let pbCharacter: Float = data.withUnsafeBytes { $0.load(fromByteOffset: BULK_PSYBASS_OFFSET + 16, as: Float.self) }
        let pbOriginal: Float = data.withUnsafeBytes { $0.load(fromByteOffset: BULK_PSYBASS_OFFSET + 20, as: Float.self) }

        // --- Stereo Upmixer: each profile's base, then its extension ---
        var umProfiles = [UpmixProfile](repeating: UpmixProfile(), count: UPMIX_NUM_PROFILES)
        for p in 0..<UPMIX_NUM_PROFILES {
            let base = BULK_UPMIX_OFFSET + p * WIRE_UPMIX_PROFILE_SIZE
            umProfiles[p].decodeBase(data, at: base)
            umProfiles[p].decodeExt(data, at: base + UPMIX_CONFIG_PACKET_SIZE)
        }

        // --- Stereo Spatializer (WireSpatialParams, 32 bytes) ---
        let spConfig = SpatialConfig(packet: data, at: BULK_SPATIAL_OFFSET)

        // --- AC-3 / DTS decode settings (8 bytes) ---
        let decodeCfg = DecodeConfig.fromBulk(data, at: BULK_DECODE_OFFSET)
        let bulkLinks = ChannelLinkTable((0..<ChannelLinkTable.count).map {
            ChannelLink(data, at: BULK_LINKS_OFFSET + $0 * ChannelLink.size) ?? ChannelLink()
        })

        // --- Tone (WireToneParams, 16 bytes) ---
        let tnEnabled = data[BULK_TONE_OFFSET] != 0
        let tnMode = ToneMode(rawValue: Int(data[BULK_TONE_OFFSET + 1])) ?? .standard
        let tnOutputMask = UInt16(data[BULK_TONE_OFFSET + 2]) | (UInt16(data[BULK_TONE_OFFSET + 3]) << 8)
        func tnF(_ off: Int) -> Float { data.withUnsafeBytes { $0.load(fromByteOffset: BULK_TONE_OFFSET + off, as: Float.self) } }
        let tnBass = tnF(4), tnTreble = tnF(8), tnTilt = tnF(12)

        // --- Subharmonic Synthesizer (WireSubharmParams, 36 bytes) ---
        // `solo` is deliberately not on the wire, so it is not parsed here and a
        // bulk apply can never switch the program signal off.
        let shEnabled = data[BULK_SUBHARM_OFFSET] != 0
        let shOutputMask = UInt16(data[BULK_SUBHARM_OFFSET + 2]) | (UInt16(data[BULK_SUBHARM_OFFSET + 3]) << 8)
        func shF(_ off: Int) -> Float { data.withUnsafeBytes { $0.load(fromByteOffset: BULK_SUBHARM_OFFSET + off, as: Float.self) } }
        let shLow = shF(4), shHigh = shF(8), shBoost = shF(12)
        let shTop = shF(16), shDepth = shF(20), shHold = shF(24), shCeiling = shF(28)
        let shSelectMode = min(Int(data[BULK_SUBHARM_OFFSET + 32]), SUBHARM_SELECT_SUSTAINED)
        let shLinkPairs = data[BULK_SUBHARM_OFFSET + 33] != 0

        // --- Tube Modeller (WireTubeParams, 48 bytes) ---
        // Restored verbatim, with no row lookup: a preset saved as a type keeps
        // its stored knobs even if a later firmware retunes that row.
        let tbEnabled = data[BULK_TUBE_OFFSET] != 0
        let tbType = min(Int(data[BULK_TUBE_OFFSET + 1]), TUBE_TYPE_MAX)
        let tbRectifier = min(Int(data[BULK_TUBE_OFFSET + 2]), TUBE_RECT_MAX)
        let tbXfmrEnabled = data[BULK_TUBE_OFFSET + 3] != 0
        let tbOutputMask = UInt16(data[BULK_TUBE_OFFSET + 4]) | (UInt16(data[BULK_TUBE_OFFSET + 5]) << 8)
        func tbF(_ off: Int) -> Float { data.withUnsafeBytes { $0.load(fromByteOffset: BULK_TUBE_OFFSET + off, as: Float.self) } }
        let tbDrive = tbF(8), tbBias = tbF(12), tbAsym = tbF(16), tbHardness = tbF(20), tbSag = tbF(24)
        let tbXfmrDamping = tbF(28), tbXfmrRes = tbF(32), tbMix = tbF(36), tbTrim = tbF(40)

        // --- Output Limiter (WireLimiterParams, 96 bytes) ---
        // One record per wire slot; slots past this device's outputs are zero
        // and are read as defaults rather than as a -0 dBFS, 0 ms limiter.
        var lmOutputs = [LimiterOutputSettings](repeating: LimiterOutputSettings(),
                                                count: WIRE_MAX_OUTPUT_CHANNELS)
        for k in 0..<min(numOutCh, WIRE_MAX_OUTPUT_CHANNELS) {
            let o = BULK_LIMITER_OFFSET + k * WIRE_LIMITER_OUTPUT_SIZE
            func lmF(_ off: Int) -> Float { data.withUnsafeBytes { $0.load(fromByteOffset: o + off, as: Float.self) } }
            lmOutputs[k] = LimiterOutputSettings(
                enabled: data[o] != 0,
                thresholdDB: Self.clampLimiterThreshold(lmF(4)),
                releaseMs: Self.clampLimiterRelease(lmF(8)),
                linkGroup: LimiterGang.storedGroup(data[o + 1]))
        }
        // A restore can leave a group disagreeing (an older preset).  The
        // firmware gangs it at its next recompute and notifies each change;
        // doing the same here keeps a read taken before that from showing
        // settings that are about to change.
        LimiterGang.gangAll(&lmOutputs, count: min(numOutCh, WIRE_MAX_OUTPUT_CHANNELS))

        // --- Apply all parsed values on main thread ---
        DispatchQueue.main.async {
            self.platformName = platform
            self.numInputChannels = numInCh

            self.preampDB = preampAll
            self.masterVolumeDB = masterVol
            self.bypass = bypassVal
            self.loudnessEnabled = loudnessEn
            self.loudness.outputMask = loudnessMask
            self.loudness.refSPL = loudnessRef
            self.loudness.intensity = loudnessInt
            self.loudnessTrebleSupported = true
            self.loudness.trebleEnabled = loudnessTreble

            self.toneEnabled = tnEnabled
            self.tone.mode = tnMode
            self.tone.outputMask = tnOutputMask
            self.tone.bassDB = tnBass
            self.tone.trebleDB = tnTreble
            self.tone.tiltDB = tnTilt

            self.crossfeedEnabled = cfEnabled
            self.crossfeed.preset = cfPreset
            self.crossfeed.itd = cfITD
            self.crossfeed.freq = cfFreq
            self.crossfeed.feed = cfFeed
            self.crossfeed.outputMask = cfOutputMask

            self.psybassEnabled = pbEnabled
            self.psybass.outputMask = pbOutputMask
            self.psybass.cutoffHz = pbCutoff
            self.psybass.harmonicsDB = pbHarmonics
            self.psybass.driveDB = pbDrive
            self.psybass.characterPct = pbCharacter
            self.psybass.originalDB = pbOriginal

            self.subharmEnabled = shEnabled
            self.subharm.outputMask = shOutputMask
            self.subharm.lowDB = shLow
            self.subharm.highDB = shHigh
            self.subharm.topDB = shTop
            self.subharm.boostDB = shBoost
            self.subharm.selectMode = shSelectMode
            self.subharm.selectDepthPct = shDepth
            self.subharm.selectHoldMs = shHold
            self.subharm.ceilingDB = shCeiling
            self.subharm.linkPairs = shLinkPairs

            self.tubeEnabled = tbEnabled
            self.tube.outputMask = tbOutputMask
            self.tube.type = tbType
            self.tube.driveDB = tbDrive
            self.tube.biasPct = tbBias
            self.tube.asymDB = tbAsym
            self.tube.hardnessPct = tbHardness
            self.tube.sagPct = tbSag
            self.tube.rectifier = tbRectifier
            self.tube.xfmrEnabled = tbXfmrEnabled
            self.tube.xfmrDamping = tbXfmrDamping
            self.tube.xfmrResHz = tbXfmrRes
            self.tube.mixPct = tbMix
            self.tube.trimDB = tbTrim

            self.limiter.outputs = lmOutputs

            if self.upmix.profiles != umProfiles { self.upmix.profiles = umProfiles }
            self.spatialEnabled = spConfig.enabled
            self.spatial.load(spConfig)

            // Every current image carries the section, on both platforms.
            self.decodeConfigSupported = true
            if self.decodeConfig != decodeCfg { self.decodeConfig = decodeCfg }

            self.channelDelays = delays

            self.matrixRouting = routing
            self.matrixGain = mxGain
            self.matrixInvert = mxInvert

            self.outputEnabled = outEnabled
            self.outputMuted = outMuted
            self.outputGainDB = outGain
            self.outputDelayMS = outDelay

            self.outputPins = pins
            self.outputPinsR = pinsR
            self.pwmLevels = pwmLevels

            self.outputSlotTypes = slotTypes
            self.outputBlock = outputBlock
            if self.pendingOutputBlock == outputBlock { self.pendingOutputBlock = nil }
            self.i2sBckPin = bckPin
            self.mckPin = mckPinVal
            self.mckEnabled = mckEn
            self.mckMultiplier = mckMult
            // Slave BCK 0 is unset, so the live default stays.
            self.i2sClockPinModeSupported = true
            self.i2sClockPinMode = clockPinMode
            if bckPinSlaveRaw != 0 { self.i2sBckPinSlave = bckPinSlaveRaw }

            self.levellerEnabled = lvlEnabled
            self.leveller.amount = lvlAmount
            self.leveller.speed = lvlSpeed
            self.leveller.maxGainDB = lvlMaxGain
            self.leveller.lookahead = lvlLookahead
            self.leveller.gateDB = lvlGateDB
            self.leveller.detectorMask = lvlDetectorMask
            self.leveller.applyMask = lvlApplyMask

            self.channelData = channelFilters
            self.channelNames = names

            self.inputSource = bulkInputSource
            self.inputSourceSupported = true
            self.spdifRxPin = bulkSpdifRxPin
            // The build's input limit comes from SPDIF_RX_CONFIG
            // (fetchSpdifInputConfig); assume the full limit until it lands.
            self.multiSpdifSupported = true
            if self.spdifInputCount < 2 { self.spdifInputCount = SPDIF_RX_NUM_INPUTS }
            self.spdifRxCount = min(bulkInputBlocks.spdifCount, SPDIF_RX_NUM_INPUTS)
            for i in 0..<(SPDIF_RX_NUM_INPUTS - 1) where bulkSpdifRxPinsExt[i] != 0 {
                self.spdifRxPinsExt[i] = bulkSpdifRxPinsExt[i]
            }
            self.spdifRxEnabled = bulkInputBlocks.spdifOn
            self.i2sInputEnabled = bulkInputBlocks.i2sOn
            if platform == "RP2350" {
                self.adatInputEnabled = bulkAdatInputEnabled
                self.adatInputStatus.enabled = bulkAdatInputEnabled
            }
            self.i2sInputSupported = true
            self.i2sRxPins[0] = bulkI2SRxPin
            for pair in 1..<min(4, self.i2sRxPins.count) where bulkI2SRxPinsExt[pair - 1] != 0 {
                self.i2sRxPins[pair] = bulkI2SRxPinsExt[pair - 1]
            }
            if bulkI2SInputChannels != 0 { self.i2sInputChannels = bulkI2SInputChannels }
            if bulkI2SInputRateP1 != 0 { self.i2sInputRateHz = i2sRateEnumToHz(bulkI2SInputRateP1 - 1) }
            // The live lock state arrives via fetchI2SClockMode / NOTIFY 0x09.
            self.i2sClockModeSupported = true
            self.i2sClockMode = bulkI2SClockMode
            self.i2sSlaveStatus.clockMode = bulkI2SClockMode
            self.userVolumeDB = bulkUserVolume
            self.lgSoundSyncEnabled = bulkLgEnabled
            self.lgSoundSyncSupported = true
            self.dacHwMuteConfig = self.dacHwMuteConfig.updated(from: bulkDacHwMute)
            self.dacHwMuteSupported = true

            // ADAT bulk output is RP2350-only (the engine is compiled out on
            // RP2040, which reports zeros here).  fetchAdatConfig() refines this
            // with live active/rate status right after the bulk fetch.
            self.adatSupported = (platform == "RP2350")
            self.adatEnabled = bulkAdatEnabled
            self.adatPin = bulkAdatPin
            self.adatStatus.enabled = bulkAdatEnabled
            self.adatStatus.pin = bulkAdatPin

            // ADAT input, RP2350 only as well.  fetchAdatInputConfig() adds the
            // live lock status right after the bulk fetch.
            self.adatInputSupported = (platform == "RP2350")
            self.adatInputPin = bulkAdatInputPin
            self.adatInputStatus.pin = bulkAdatInputPin
            self.adatInputClockMode = bulkAdatInputClockMode
            self.adatInputStatus.clockMode = bulkAdatInputClockMode
            self.presetRecall = bulkRecall

            self.firmwareWireFormatVersion = Int(formatVersion)

            self.firmwareSupportsCrossover = true
            self.xoverData = bulkCrossovers

            // Refresh channel visibility now that platform/outputs are populated.
            // (chOut1 reflects the freshly-set platformName.)  Any dashboard
            // snapshot predates this channel set, so drop it - leaving a channel
            // page now re-derives the defaults instead of restoring stale pills.
            self.savedOverviewVisibility = nil
            if self.isOverviewMode {
                for i in 0..<self.chOut1 {
                    self.channelVisibility[i] = (i < self.effectiveInputChannels)
                }
                for outputIdx in 0..<numOutCh {
                    self.channelVisibility[self.eqChannel(forOutput: outputIdx)] = outEnabled[outputIdx]
                }
            }

            self.recomputeAllMagnitudes()
            self.heldLinkChanges.removeAll()
            if self.channelLinks != bulkLinks {
                self.channelLinks = bulkLinks
                self.refreshLinkedVisibility()
            }
            self.adoptFetchedSnapshot()
            // After the snapshot, so a link moved out of the app's settings shows as
            // a change to save.
            self.adoptStoredPairLinks()
        }

        return true
    }

    // MARK: - Preset Commands

    @discardableResult
    func fetchPresetDirectory() -> UInt16 {
        guard let data = transport.getData(VC.STORE.DIRECTORY, length: 5),
              data.count >= 5 else { return 0 }
        let occupied = data.withUnsafeBytes { $0.load(as: UInt16.self) }
        let startupMode = Int(data[2])
        let defaultSlot = Int(data[3])
        let lastActive = data[4]
        DispatchQueue.main.async {
            self.presetOccupied = occupied
            self.presetStartupMode = startupMode
            self.presetDefaultSlot = defaultSlot
            self.activePresetSlot = Int(lastActive)
            // Ensure UI cannot show stale names for slots that are not occupied.
            for slot in 0..<10 where (occupied & UInt16(1 << slot)) == 0 {
                self.presetNames[slot] = ""
            }
        }
        fetchPresetUndo()
        return occupied
    }

    private func fetchPresetUndo() {
        let undo = transport.implements(VC.STORE.PRESET_UNDO, set: false) == false ? nil
            : transport.getData(VC.STORE.PRESET_UNDO, length: PresetUndo.replyLength).flatMap(PresetUndo.init(reply:))
        DispatchQueue.main.async { self.saving.apply(undo) }
    }

    func fetchPresetName(slot: Int) {
        guard let data = transport.getData(VC.STORE.PRESET_NAME, value: UInt16(slot), length: 32) else {
            DispatchQueue.main.async {
                self.presetNames[slot] = ""
            }
            return
        }
        let name = Self.decodeStoredName(data)
        DispatchQueue.main.async {
            self.presetNames[slot] = name
        }
    }

    func fetchPresetActive() {
        guard let data = transport.getData(VC.STORE.PRESET_ACTIVE, length: 1) else { return }
        DispatchQueue.main.async {
            self.activePresetSlot = Int(data[0])
        }
    }

    /// Save live state to `slot` under the device lock (spec 7.7), so no other
    /// session's write lands in the snapshot.  PRESET_STATUS_LOCKED when
    /// another session holds the lock; nothing is sent then.
    ///
    /// `activeSlot` is the slot that was active when the caller decided to
    /// save, read on the main thread before handing the save to a background
    /// queue; it only names the lock (nil names a plain preset save).
    @discardableResult
    func savePreset(slot: Int, activeSlot: Int? = nil) -> UInt8 {
        transport.withDeviceLock(reason: Self.presetSaveLockReason(slot: slot, activeSlot: activeSlot),
                                 timeout: 5) {
            savePresetUnlocked(slot: slot)
        } ?? PRESET_STATUS_LOCKED
    }

    /// Firmware 1.1.7 has no separate flash save: a save to the active slot
    /// is it, and other consoles see it under its own name (spec 7.7).
    static func presetSaveLockReason(slot: Int, activeSlot: Int?) -> String {
        slot == activeSlot ? "Saving to flash" : "Saving preset"
    }

    /// Save Preset for the active slot, which gets a name if it has none.
    func saveActivePreset(_ slot: Int) -> UInt8 {
        if presetNames[slot].isEmpty { setPresetName(slot: slot, name: "Preset \(slot + 1)") }
        return savePreset(slot: slot, activeSlot: slot)
    }

    /// The save itself, for callers that already hold the lock.  Taking it
    /// again here would release it early, since a release is not counted.
    /// Returns when the device has stored the preset or failed to.
    func savePresetUnlocked(slot: Int) -> UInt8 {
        let before = readSaveState()
        guard let status = transport.legacyAction(VC.STORE.PRESET_SAVE, value: UInt16(slot), family: .preset)?.first else { return 0xFF }
        guard status == PRESET_OK else { return status }
        if let before {
            // The device stores its list first and counts that as a save, so
            // only the result says whether the preset followed.
            guard let after = waitForSaveState(timeout: 5, {
                ($0.saves != before.saves && !$0.listPending) || ($0.state.lastResult != 0 && before.state.lastResult == 0)
            }) else { return before.state.lastResult != 0 ? before.state.lastResult : 0xFF }
            DispatchQueue.main.async { self.saving.apply(after.state) }
            guard after.state.lastResult == 0 else { return after.state.lastResult }
        }
        DispatchQueue.main.async {
            self.activePresetSlot = slot
            self.presetOccupied |= UInt16(1 << slot)
        }
        fetchPresetUndo()
        return PRESET_OK
    }

    /// `listPending`: an accepted preset request has not run yet.
    private typealias SaveReading = (state: DeviceSaveState, saves: UInt32, listPending: Bool)

    private func readSaveState() -> SaveReading? {
        guard let reply = transport.getData(VC.STORE.SAVE_STATE, length: DeviceSaveState.replyLength),
              let state = DeviceSaveState(reply: reply) else { return nil }
        return (state, reply.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) },
                reply[reply.startIndex + 8] & 0x02 != 0)
    }

    /// Polls until `done`.  Nil after the timeout.
    private func waitForSaveState(timeout: TimeInterval, _ done: (SaveReading) -> Bool) -> SaveReading? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
            if let now = readSaveState(), done(now) { return now }
        }
        return nil
    }

    /// Copy the current live DSP state into `destinationSlot` while leaving
    /// `sourceSlot` as the active preset.  A save makes its slot active, so the
    /// source is loaded again after it: saving it again would replace what the
    /// device can undo.  One lock covers both.
    @discardableResult
    func copyPreset(from sourceSlot: Int, to destinationSlot: Int) -> UInt8 {
        transport.withDeviceLock(reason: "Copying preset", timeout: 10) {
            let generation = transport.generation
            // The load may bring back another input and volume.
            let listening = DeviceListening.read(transport)
            let status = savePresetUnlocked(slot: destinationSlot)
            // A device switch during the save must not let the load run
            // against the new device.
            guard status == PRESET_OK, transport.generation == generation else { return status == PRESET_OK ? 0xFF : status }
            var mute = DeviceRuntimeMute.engage(transport)
            let loaded = loadPreset(slot: sourceSlot)
            let active = loaded == PRESET_OK && waitForPresetActivation(slot: sourceSlot, timeout: 5)
            guard transport.generation == generation else { return 0xFF }
            listening.putBack(transport)
            mute.release(transport)
            if !active { fetchPresetActive() }
            fetchAllParams()
            return loaded == PRESET_OK && !active ? 0xFF : loaded
        } ?? PRESET_STATUS_LOCKED
    }

    enum PresetUndoResult { case done, superseded, failed }

    /// Puts back what the last save or clear replaced, unless something else
    /// has been saved since `undo` was read.  Blocks.
    func undoPreset(_ undo: PresetUndo) -> PresetUndoResult {
        transport.withDeviceLock(reason: "Undoing a preset change", timeout: 5) { undoPresetUnlocked(undo) } ?? .failed
    }

    private func undoPresetUnlocked(_ undo: PresetUndo) -> PresetUndoResult {
        guard let now = transport.getData(VC.STORE.PRESET_UNDO, length: PresetUndo.replyLength) else { return .failed }
        guard PresetUndo(reply: now) == undo else { fetchPresetUndo(); return .superseded }
        guard transport.setAndWait(VC.STORE.PRESET_UNDO, data: Data()) == .ok else { return .failed }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
            guard let reply = transport.getData(VC.STORE.PRESET_UNDO, length: PresetUndo.replyLength),
                  PresetUndo(reply: reply) == nil else { continue }
            if fetchPresetDirectory() & UInt16(1 << undo.slot) != 0 { fetchPresetName(slot: undo.slot) }
            // An active slot is loaded again, which the device announces.
            return .done
        }
        return .failed
    }

    @discardableResult
    func loadPreset(slot: Int) -> UInt8 {
        // We refetch everything below, so drop the PRESET_LOADED /
        // BULK_INVALIDATED pair the device is about to send rather than pay for
        // a second bulk read of the state we are already fetching.  Armed
        // before the request so the notification can never beat it.
        suppressDeviceResync()
        defer { endResyncSuppression() }
        guard let status = transport.legacyAction(VC.STORE.PRESET_LOAD, value: UInt16(slot), family: .preset,
                                                  overrides: [.vcState: PRESET_ERR_CRC])?.first else {
            // nil = USB request failed; empty Data = device returned no status
            // byte (e.g. it reset/disconnected mid-transfer).  Treat both as a
            // failure rather than indexing [0] on an empty buffer (which traps).
            return 0xFF
        }
        if status == PRESET_OK {
            // Publish the new active slot BEFORE the bulk refresh so the UI
            // converges quickly and the NSPopUpButton's native click-set
            // selection state reconciles with @Binding's view of truth.
            //
            // Why this matters: when the user picks a slot from the preset
            // popup, NSPopUpButton immediately sets .state=.on on the clicked
            // NSMenuItem (native click handling).  If activePresetSlot never
            // follows, the next BorderlessPopUpButton.updateNSView call
            // (triggered by any @Published poll update) will call
            // selectItem(withTag:) with the STALE activePresetSlot — which,
            // depending on NSPopUpButton's internal selectedItem-pointer
            // state vs. the NSMenuItem .state fields, can leave a checkmark
            // on BOTH the old and new slots until something else resyncs.
            // Mirroring savePreset's behavior (Commands.swift:~1144) keeps
            // the invariant "on PRESET_OK, activePresetSlot reflects the
            // slot the device is now on" uniform across both ops.
            DispatchQueue.main.async {
                self.activePresetSlot = slot
                self.savedSnapshotIsStale = true
            }
            Thread.sleep(forTimeInterval: 0.1)
            // A load that also moves the wiring takes longer than that.
            _ = waitForPresetActivation(slot: slot)
            // Loading the active preset again shows only here.
            if let now = waitForSaveState(timeout: 1, { $0.state.flags.isDisjoint(with: [.soundChanged, .soundAutomatic]) })
                ?? readSaveState() {
                DispatchQueue.main.async { self.saving.apply(now.state) }
            }
            fetchAllParams()
        }
        return status
    }

    private func waitForPresetActivation(slot: Int, timeout: TimeInterval = 1.5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let data = transport.getData(VC.STORE.PRESET_ACTIVE, length: 1),
               data.count >= 1,
               Int(data[0]) == slot {
                return true
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return false
    }

    @discardableResult
    func deletePreset(slot: Int) -> UInt8 {
        guard let data = transport.legacyAction(VC.STORE.PRESET_DELETE, value: UInt16(slot), family: .preset) else { return 0xFF }
        let status = data[0]
        if status == PRESET_OK {
            DispatchQueue.main.async {
                self.presetOccupied &= ~UInt16(1 << slot)
            }
        }
        return status
    }

    /// Poll STORE.DIRECTORY until the firmware has actually finished
    /// processing a deferred delete for `slot` (slot_occupied bit cleared).
    ///
    /// STORE.PRESET_DELETE is queued and answered at once.  A read before the
    /// bit clears would overwrite the optimistic local state with the old one.
    ///
    /// Returns true on observed completion, false on timeout (default 1.5 s
    /// of polling at 20 ms intervals).
    @discardableResult
    func waitForPresetDeletion(slot: Int, timeout: TimeInterval = 1.5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let data = transport.getData(VC.STORE.DIRECTORY, length: 5),
               data.count >= 2 {
                let occupied = UInt16(data[0]) | (UInt16(data[1]) << 8)
                if (occupied & UInt16(1 << slot)) == 0 {
                    return true
                }
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return false
    }

    func setPresetName(slot: Int, name: String) {
        let trimmed = Self.utf8Prefix(name, maxBytes: 31)
        var nameData = Data(trimmed.utf8)
        nameData.append(0) // NUL terminator
        transport.send(VC.STORE.PRESET_NAME, value: UInt16(slot), data: nameData)
        DispatchQueue.main.async {
            self.presetNames[slot] = trimmed
        }
    }

    /// The longest prefix of `s` that fits `maxBytes` of UTF-8 without
    /// splitting a character.  The firmware takes names of at most 32 bytes
    /// and refuses longer ones, so a cut by characters would drop a long
    /// non-ASCII name instead of shortening it.
    static func utf8Prefix(_ s: String, maxBytes: Int) -> String {
        var out = "", used = 0
        for ch in s {
            let n = String(ch).utf8.count
            guard used + n <= maxBytes else { break }
            out.append(ch); used += n
        }
        return out
    }

    func setPresetStartup(mode: Int, defaultSlot: Int) {
        let data = Data([UInt8(mode), UInt8(defaultSlot)])
        DispatchQueue.main.async {
            self.presetStartupMode = mode
            self.presetDefaultSlot = defaultSlot
        }
        transport.send(VC.STORE.STARTUP, data: data)
    }

    // MARK: - Channel Names

    func setChannelName(channel: Int, name: String) {
        let trimmed = Self.utf8Prefix(name, maxBytes: 31)
        var nameData = Data(count: 32)  // Always send full 32-byte buffer, zero-padded
        let utf8 = Data(trimmed.utf8)
        nameData.replaceSubrange(0..<utf8.count, with: utf8)
        transport.send(VC.ROUTE.CHANNEL_NAME, value: UInt16(channel), data: nameData)
        DispatchQueue.main.async {
            self.channelNames[channel] = trimmed
        }
    }

    func fetchChannelName(channel: Int) {
        guard let data = transport.getData(VC.ROUTE.CHANNEL_NAME, value: UInt16(channel), length: 32) else { return }
        let name = Self.decodeStoredName(data)
        DispatchQueue.main.async {
            self.channelNames[channel] = name
        }
    }

    /// Whether a bulk offset falls in the stored channel names.
    func isChannelName(offset: UInt16) -> Bool {
        let off = Int(offset)
        return off >= BULK_CHANNEL_NAMES_OFFSET && off < BULK_CHANNEL_NAMES_OFFSET + WIRE_MAX_CHANNELS * 32
    }

    // MARK: - Notification → State Mirroring

    /// Apply a v2 PARAM_CHANGED notification (already filtered to non-HOST
    /// sources) to local UI state.  Runs on the main thread.
    ///
    /// The listed offsets are decoded in place: EQ and crossover bands, channel
    /// names, dac_hw_mute, user volume, LG, and the input / I2S / ADAT config.
    /// Anything else - the DSP feature blocks (loudness, tone, crossfeed, leveller,
    /// psybass, subharm, tube, limiter, upmixer, spatializer, preamp, output gain / mute / delay) - falls through to
    /// a coalesced full re-read instead, which costs one bulk transfer but
    /// needs no per-block decoder here and cannot drift out of step with the
    /// wire format.  That path is what lets a bound pot or IR button move those
    /// parameters and have the matching window follow (spec §7.3,
    /// PARAM_SRC_GPIO).  Note InterruptMonitor.decode names every offset, but
    /// that is the diagnostics log only - naming an offset there mirrors
    /// nothing.
    func applyNotifiedParamChange(offset: UInt16, size: UInt16, payload: Data) {
        let off = Int(offset)
        let sz = Int(size)

        // EQ band updates: 16 channels x 12 bands x 16 bytes at
        // BULK_EQ_OFFSET.  Firmware sends a full WireBandParams (16 bytes) on any
        // band change, including FILTER.BAND_BYPASS — see band_bypass_spec §6.4.
        // Decode and update channelData so other hosts' edits flow into our
        // UI without a re-poll.
        let eqBase = BULK_EQ_OFFSET
        let bandsInFirmware = 12
        let bandSize = WIRE_BAND_PARAMS_SIZE
        let channelCount = WIRE_MAX_CHANNELS
        if sz == bandSize,
           off >= eqBase,
           off < eqBase + channelCount * bandsInFirmware * bandSize,
           (off - eqBase) % bandSize == 0,
           payload.count >= bandSize {
            let flatIdx = (off - eqBase) / bandSize
            let ch = flatIdx / bandsInFirmware
            let band = flatIdx % bandsInFirmware
            // App tracks 10 bands per channel; firmware tracks 12 — ignore
            // updates for the two bands we don't surface.
            if band < 10, var bands = self.channelData[ch], band < bands.count {
                let typeByte = payload[0]
                let bypassByte = payload[1]
                let freq: Float = payload.withUnsafeBytes { $0.load(fromByteOffset: 4, as: Float.self) }
                let q: Float = payload.withUnsafeBytes { $0.load(fromByteOffset: 8, as: Float.self) }
                let gain: Float = payload.withUnsafeBytes { $0.load(fromByteOffset: 12, as: Float.self) }
                let type = FilterType(rawValue: Int(typeByte)) ?? .flat
                var fp = bands[band]
                fp.type = type
                fp.freq = freq
                fp.q = q
                fp.gain = gain
                fp.bypass = bypassByte == 1
                // Reserved bytes 2-3 carry qp_x512 for LT bands (V22+).
                if type == .linkwitzTransform {
                    let qpRaw: UInt16 = payload.withUnsafeBytes { $0.load(fromByteOffset: 2, as: UInt16.self) }
                    fp.qp = FilterParams.decodeQp(qpRaw)
                }
                if bands[band] != fp {
                    bands[band] = fp
                    self.channelData[ch] = bands
                    self.recomputeMagnitudes(for: ch)
                }
            }
            return
        }

        // Crossover band updates: one row of 4 bands per output, each band
        // packed like a PEQ band.
        let xoverBase = BULK_CROSSOVER_OFFSET
        let xoverChannelStride = WIRE_MAX_XOVER_BANDS * WIRE_BAND_PARAMS_SIZE
        if sz == WIRE_BAND_PARAMS_SIZE,
           off >= xoverBase,
           off < xoverBase + WIRE_MAX_OUTPUT_CHANNELS * xoverChannelStride,
           (off - xoverBase) % WIRE_BAND_PARAMS_SIZE == 0,
           payload.count >= WIRE_BAND_PARAMS_SIZE {
            let flatIdx = (off - xoverBase) / WIRE_BAND_PARAMS_SIZE
            let ch = self.chOut1 + flatIdx / WIRE_MAX_XOVER_BANDS
            let localBand = flatIdx % WIRE_MAX_XOVER_BANDS
            if var bands = self.xoverData[ch], localBand < bands.count {
                let typeByte = payload[0]
                let bypassByte = payload[1]
                let freq: Float = payload.withUnsafeBytes { $0.load(fromByteOffset: 4, as: Float.self) }
                let q: Float = payload.withUnsafeBytes { $0.load(fromByteOffset: 8, as: Float.self) }
                let gain: Float = payload.withUnsafeBytes { $0.load(fromByteOffset: 12, as: Float.self) }
                var fp = bands[localBand]
                fp.type = FilterType(rawValue: Int(typeByte)) ?? .flat
                fp.freq = freq
                fp.q = q
                fp.gain = gain
                fp.bypass = bypassByte == 1
                if bands[localBand] != fp {
                    bands[localBand] = fp
                    self.xoverData[ch] = bands
                    self.recomputeMagnitudes(for: ch)
                }
                self.firmwareSupportsCrossover = true
            }
            return
        }

        // Channel names: 16 channels x 32 bytes at BULK_CHANNEL_NAMES_OFFSET.
        let channelNamesBase = BULK_CHANNEL_NAMES_OFFSET
        let channelNameSize = 32
        if sz == channelNameSize,
           off >= channelNamesBase,
           off < channelNamesBase + channelCount * channelNameSize,
           (off - channelNamesBase) % channelNameSize == 0,
           payload.count >= channelNameSize {
            let ch = (off - channelNamesBase) / channelNameSize
            self.channelNames[ch] = Self.decodeStoredName(payload.prefix(channelNameSize))
            return
        }

        // dac_hw_mute (full 16-byte struct).  Emitted by the
        // firmware on a successful OUTPUT.DAC_MUTE_CONFIG or after a
        // factory-reset rewrite of the directory.  Mirror back so the UI
        // stays in sync with non-HOST writes.
        if off == BULK_DAC_HW_MUTE_OFFSET && sz == 16 && payload.count >= 16,
           let cfg = DacHwMuteConfig.fromData(payload) {
            self.dacHwMuteConfig = cfg
            self.dacHwMuteSupported = true
            return
        }

        // user_volume.user_volume_db (4 bytes float dB).
        // Fired on ROUTE.USER_VOLUME (PARAM_SRC_HOST_SET — ignored
        // upstream as our own echo), bulk apply, and — crucially — on
        // OS volume-slider moves via UAC1, which the firmware reports
        // with PARAM_SRC_UAC1.  Those UAC1 events are how the in-app
        // slider stays synced with the OS volume control during USB
        // playback (UAC1 can't push the value the other direction, so
        // this notification is the only signal we get).  GPIO/INTERNAL
        // (hardware-knob / firmware) writes flow through here too.
        if off == BULK_USER_VOLUME_OFFSET && sz == 4 && payload.count >= 4 {
            let db: Float = payload.withUnsafeBytes { $0.load(as: Float.self) }
            if abs(self.userVolumeDB - db) > 0.01 {
                self.userVolumeDB = db
            }
            return
        }

        // lg_sound_sync.enabled (1 byte).  Fired by
        // lg_sound_sync_set_enabled() on the firmware side, and on bulk
        // apply.  Mirrors the user-controlled gate so external hosts /
        // preset loads flow into our Settings toggle without a re-poll.
        if off == BULK_LG_OFFSET && sz == 1 && payload.count >= 1 {
            let en = payload[0] != 0
            if self.lgSoundSyncEnabled != en {
                self.lgSoundSyncEnabled = en
            }
            self.lgSoundSyncSupported = true
            return
        }

        // input.source (1 byte).  Fired at the
        // tail of the firmware's deferred input-source switch handler —
        // i.e. after all per-source thaw/init work has run (including
        // the SPDIF→USB audio_set_volume() thaw).  Use this as the
        // "switch complete" trigger to refresh user volume so the
        // slider lands on the firmware's authoritative value, regardless
        // of which direction we switched.
        if off == BULK_INPUT_SOURCE_OFFSET && sz == 1 && payload.count >= 1 {
            let src = Int(payload[0])
            if self.inputSource != src {
                self.inputSource = src
            }
            let inputChannelCount = self.numInputChannels
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.fetchUserVolume()
                // The firmware relabels default input-channel names to follow the
                // new source (e.g. "SPDIF L/R"); custom names are preserved.
                // Refetch the input rows so the sidebar/matrix reflect the change.
                for ch in 0..<inputChannelCount {
                    self?.fetchChannelName(channel: ch)
                }
            }
            return
        }

        // What the active preset recalls besides its sound.
        if off == BULK_PRESET_RECALL_OFFSET && sz == 1 && payload.count >= 1 {
            let recall = PresetRecall(rawValue: payload[0])
            if self.presetRecall != recall { self.presetRecall = recall }
            return
        }

        // Wiring: the I2S pair 0 data pin.
        // Fires when 0xF1 (pair 0) succeeds, bulk apply, or a preset load.
        if off == BULK_I2S_RX_PIN_OFFSET && sz == 1 && payload.count >= 1 {
            self.i2sInputSupported = true
            self.i2sRxPins[0] = payload[0]
            return
        }

        // Wiring: the I2S input rate, stored plus one,
        // fires when 0xED accepts a rate.
        if off == BULK_I2S_INPUT_RATE_P1_OFFSET && sz == 1 && payload.count >= 1, payload[0] != 0 {
            self.i2sInputSupported = true
            self.i2sInputRateHz = i2sRateEnumToHz(payload[0] - 1)
            return
        }

        // Wiring: the I2S input channels (2/4/6/8),
        // fires when 0xF3 changes the active I2S channel count.
        if off == BULK_I2S_INPUT_CHANNELS_OFFSET && sz == 1 && payload.count >= 1, payload[0] != 0 {
            self.i2sInputSupported = true
            self.i2sInputChannels = Int(payload[0])
            return
        }

        // Wiring: the I2S data pins for
        // stereo pairs 1..3.  Fires when 0xF1 (pair >= 1) succeeds, bulk, preset.
        if off >= BULK_I2S_RX_PIN_EXT_OFFSET && off < BULK_I2S_RX_PIN_EXT_OFFSET + 3 && sz == 1 && payload.count >= 1 {
            let pair = off - BULK_I2S_RX_PIN_EXT_OFFSET + 1   // 1..3
            self.i2sInputSupported = true
            if self.i2sRxPins.indices.contains(pair) { self.i2sRxPins[pair] = payload[0] }
            return
        }

        // Wiring: the I2S clock mode (0=master/1=slave).
        // Fired at the tail of the firmware's deferred mode-change transition
        // (not at SET time) - i.e. the "mode is now live" confirmation.  A
        // NOTIFY 0x09 with the fresh lock state follows; refresh the full status.
        if off == BULK_I2S_CLOCK_MODE_OFFSET && sz == 1 && payload.count >= 1 {
            let mode = payload[0]
            self.i2sClockModeSupported = true
            self.i2sInputSupported = true
            if self.i2sClockMode != mode { self.i2sClockMode = mode }
            self.i2sSlaveStatus.clockMode = mode
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.fetchI2SSlaveStatus()
            }
            return
        }

        // Wiring: the ADAT input pin (0xFF = unset).
        // Fires when 0x6A re-routes the RX pin, on bulk apply, and on preset load.
        if off == BULK_ADAT_INPUT_PIN_OFFSET && sz == 1 && payload.count >= 1 {
            let pin = payload[0]
            if self.adatInputPin != pin { self.adatInputPin = pin }
            self.adatInputStatus.pin = pin
            return
        }

        // Wiring: the S/PDIF count and the S/PDIF and I2S switches share a byte.
        if off == BULK_INPUT_BLOCKS_OFFSET && sz == 1 && payload.count >= 1 {
            let blocks = InputBlocks(payload[0])
            let count = min(blocks.spdifCount, SPDIF_RX_NUM_INPUTS)
            if self.spdifRxCount != count { self.spdifRxCount = count }
            if self.spdifRxEnabled != blocks.spdifOn { self.spdifRxEnabled = blocks.spdifOn }
            if self.i2sInputEnabled != blocks.i2sOn { self.i2sInputEnabled = blocks.i2sOn }
            return
        }

        // Wiring: the ADAT input switch.
        if off == BULK_ADAT_INPUT_ENABLED_OFFSET && sz == 1 && payload.count >= 1 {
            let on = payload[0] != 0
            if self.adatInputSupported {
                if self.adatInputEnabled != on { self.adatInputEnabled = on }
                self.adatInputStatus.enabled = on
            }
            return
        }

        // Wiring: the ADAT input clock mode (0=master, 1=slave).  Fired at the tail of the firmware's deferred clock-mode apply
        // (the "mode is now live" confirmation); a NOTIFY 0x0B follows, so refresh
        // the full status.
        if off == BULK_ADAT_INPUT_CLOCK_MODE_OFFSET && sz == 1 && payload.count >= 1 {
            let mode = payload[0] == 1 ? ADAT_INPUT_CLOCK_MODE_SLAVE : ADAT_INPUT_CLOCK_MODE_MASTER
            if self.adatInputClockMode != mode { self.adatInputClockMode = mode }
            self.adatInputStatus.clockMode = mode
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.fetchAdatInputStatus()
            }
            return
        }

        // Wiring: the main output count and switch.
        if off == BULK_OUTPUT_BLOCK_OFFSET && sz == 1, let raw = payload.first {
            applyNotifiedOutputBlock(raw)
            return
        }

        // Output slot pins: data (left) pins, PWM right pins and PWM levels.
        // A left-pin SET that drags the right pin notifies both.
        if sz == 1, let value = payload.first {
            switch off {
            case BULK_OUTPUT_PINS_OFFSET..<BULK_OUTPUT_PINS_OFFSET + WIRE_MAX_PIN_OUTPUTS:
                self.outputPins[off - BULK_OUTPUT_PINS_OFFSET] = value
                return
            case BULK_OUTPUT_PINS_R_OFFSET..<BULK_OUTPUT_PINS_R_OFFSET + WIRE_MAX_PIN_OUTPUTS:
                self.outputPinsR[off - BULK_OUTPUT_PINS_R_OFFSET] = value
                return
            case BULK_PWM_LEVELS_OFFSET..<BULK_PWM_LEVELS_OFFSET + WIRE_MAX_PIN_OUTPUTS:
                self.pwmLevels[off - BULK_PWM_LEVELS_OFFSET] = min(value, PWM_LEVEL_HIGH)
                return
            default: break
            }
        }

        // Wiring: output types, notified when a TYPE SET is accepted,
        // against the type the slot will run once the main loop applies it.
        if off >= BULK_OUTPUT_TYPES_OFFSET && off < BULK_OUTPUT_TYPES_OFFSET + 4 && sz == 1 && payload.count >= 1 {
            let slot = off - BULK_OUTPUT_TYPES_OFFSET
            if self.outputSlotTypes.indices.contains(slot), self.outputSlotTypes[slot] != payload[0] {
                self.outputSlotTypes[slot] = payload[0]
            }
            return
        }

        // Wiring: the I2S BCK pin.  Fired when 0xC2
        // role 0 re-routes the master/unified BCK pair, on bulk, and on preset.
        if off == BULK_I2S_BCK_PIN_OFFSET && sz == 1 && payload.count >= 1 {
            if self.i2sBckPin != payload[0] { self.i2sBckPin = payload[0] }
            return
        }

        // Wiring: the I2S clock pin mode (0=unified, 1=split).  Fired when 0xFE applies, on bulk, and
        // on preset load.  0xFE applies synchronously so this is a confirmation.
        if off == BULK_I2S_CLOCK_PIN_MODE_OFFSET && sz == 1 && payload.count >= 1 {
            let mode = payload[0]
            self.i2sClockPinModeSupported = true
            if self.i2sClockPinMode != mode { self.i2sClockPinMode = mode }
            return
        }

        // Wiring: the split mode's slave BCK pin (plain GPIO).  Fired when 0xC2 role 1 moves the slave pair, on bulk, preset.
        if off == BULK_I2S_BCK_PIN_SLAVE_OFFSET && sz == 1 && payload.count >= 1, payload[0] != 0 {
            if self.i2sBckPinSlave != payload[0] { self.i2sBckPinSlave = payload[0] }
            return
        }

        // Wiring: the ADAT output switch.  Fired when 0xCA
        // toggles the stream, on bulk apply, and on preset load.  The richer
        // live state (active / rate_ok) arrives via NOTIFY_EVT_ADAT_STATE and
        // fetchAdatStatus(); here we just mirror the persisted enable intent.
        if off == BULK_ADAT_ENABLED_OFFSET && sz == 1 && payload.count >= 1 {
            let en = payload[0] != 0
            if self.adatEnabled != en { self.adatEnabled = en }
            self.adatStatus.enabled = en
            return
        }

        // Wiring: the ADAT output pin.  Fired when 0xCC
        // re-routes the data pin, on bulk apply, and on preset load.  A stored
        // 0 means "unset — use the platform default".
        if off == BULK_ADAT_PIN_OFFSET && sz == 1 && payload.count >= 1 {
            let pin = payload[0] == 0 ? ADAT_PIN_DEFAULT : payload[0]
            if self.adatPin != pin { self.adatPin = pin }
            self.adatStatus.pin = pin
            return
        }

        // decode settings (BULK_DECODE_OFFSET..+2).
        if sz == 1 && applyNotifiedDecodeParam(offset: off, payload: payload) {
            return
        }

        if applyNotifiedLinkable(offset: off, size: sz, payload: payload) { return }

        // Not an offset we decode here.  Re-read the whole block instead, on a
        // longer delay than the preset path uses: a pot bound to one of these
        // parameters emits at the notification rate, and a quarter second of
        // coalescing turns a knob sweep into a handful of fetches.
        scheduleDeviceResync(delay: 0.25)
    }

    // MARK: - Flash Storage Commands

    func loadParams() -> UInt8 {
        guard isDeviceConnected else { return FLASH_ERR_WRITE }
        // "Revert to Saved" reloads the active preset slot from flash,
        // discarding unsaved live edits.  Route it through the DEFERRED
        // STORE.PRESET_LOAD path (loadPreset) rather than a synchronous load: a
        // synchronous flash read + state apply inside the device's USB-IRQ
        // handler WITHOUT stopping the SPDIF receiver crashes the device when
        // SPDIF is the active input (its decode-timeout alarm tears down
        // DMA/PIO during the ~45 ms flash blackout).  loadPreset defers
        // on-device — it stops RX, fences Core 1, and resyncs the pipeline — so
        // it is safe on every input source, and it also refreshes the UI and
        // rebaselines the unsaved-changes snapshot.
        let status = loadPreset(slot: activePresetSlot)
        // Map preset status codes onto the FLASH_* codes the caller expects.
        switch status {
        case PRESET_OK:      return FLASH_OK
        case PRESET_ERR_CRC: return FLASH_ERR_CRC
        default:             return FLASH_ERR_WRITE   // invalid slot / USB failure (0xFF)
        }
    }

    /// The live sound goes back to its defaults; nothing is stored.
    func resetSound() -> UInt8 {
        guard isDeviceConnected else { return FLASH_ERR_WRITE }
        // fetchAll() below covers the rewrite; drop the device's own
        // BULK_INVALIDATED(source=FACTORY) so it doesn't duplicate that work.
        suppressDeviceResync()
        defer { endResyncSuppression() }
        if let data = transport.legacyAction(VC.STORE.RESET_SOUND, family: .flash) {
            let result = data[0]
            if result == FLASH_OK {
                // Re-fetch all params to update UI
                fetchAll()
            }
            return result
        }
        return FLASH_ERR_WRITE
    }
}
