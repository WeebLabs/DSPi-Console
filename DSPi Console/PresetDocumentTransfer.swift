import Foundation

// Moving a `PresetDocument` between a file and a device: capture reads the view
// model, apply writes it back through the ordinary setters.
//
// Apply deliberately does not use a bulk write.  Every value goes through the
// same setter a user edit would, so it gets the same clamping, quantization,
// platform gating and dirty-tracking - and anything the firmware refuses comes
// back as a status code we can report instead of a silent no-op.

// MARK: - Capture

extension PresetDocument {

    /// Snapshot the current configuration.  Reads the view model, which is the
    /// live mirror of the device (kept current by the bulk fetch and the notify
    /// endpoint), so this does not need the bus to be idle.
    ///
    /// Call on the main thread: it reads `@Published` state.
    static func capture(from vm: DSPViewModel, name: String? = nil) -> PresetDocument {
        var doc = PresetDocument()
        let platform = vm.platformName

        doc.meta.name = name
        doc.meta.savedUtc = ISO8601DateFormatter().string(from: Date())
        doc.meta.appVersion = GeneralSettingsTab.appVersion
        doc.meta.platform = platform.isEmpty ? nil : platform
        doc.meta.firmwareVersion = vm.firmwareVersion
            .map { FirmwareVersion($0.major, $0.minor, $0.patch, $0.beta).description }
        doc.meta.wireFormatVersion = vm.firmwareWireFormatVersion
        doc.meta.inputChannelCount = vm.chOut1
        doc.meta.outputChannelCount = vm.numOutputChannels

        // Global
        doc.global.inputPreampsDb = vm.preampDB
        doc.global.bypass = vm.bypass
        doc.global.masterVolumeDb = vm.masterVolumeDB
        doc.global.userVolumeDb = vm.userVolumeDB
        doc.global.inputSource = vm.inputSource
        doc.global.recall = Int(vm.presetRecall.rawValue)
        doc.global.lgSoundSyncEnabled = vm.lgSoundSyncEnabled
        doc.global.inputPairLinked = (0..<PresetDocument.GlobalBlock.inputPairCount).map {
            2 * $0 + 1 < vm.chOut1
                && vm.channelLinks.link(for: .eq, channel: 2 * $0)?.channels == csTargetMask([2 * $0, 2 * $0 + 1])
        }
        doc.global.links = vm.channelLinks.active.map {
            PresetDocument.LinkBlock(vm.channelLinks[$0], inputCount: vm.chOut1)
        }

        // Feature blocks
        doc.loudness.enabled = vm.loudnessEnabled
        doc.loudness.refSpl = vm.loudness.refSPL
        doc.loudness.intensityPct = vm.loudness.intensity
        doc.loudness.outputMask = Int(vm.loudness.outputMask)
        doc.loudness.trebleEnabled = vm.loudness.trebleEnabled

        var tone = PresetDocument.ToneBlock()
        tone.enabled = vm.toneEnabled
        tone.mode = vm.tone.mode.rawValue
        tone.bassDb = vm.tone.bassDB
        tone.trebleDb = vm.tone.trebleDB
        tone.tiltDb = vm.tone.tiltDB
        tone.outputMask = Int(vm.tone.outputMask)
        doc.tone = tone

        doc.crossfeed.enabled = vm.crossfeedEnabled
        doc.crossfeed.preset = vm.crossfeed.preset
        doc.crossfeed.freqHz = vm.crossfeed.freq
        doc.crossfeed.feedDb = vm.crossfeed.feed
        doc.crossfeed.itd = vm.crossfeed.itd
        doc.crossfeed.outputPairMask = Int(vm.crossfeed.outputMask)

        doc.leveller.enabled = vm.levellerEnabled
        doc.leveller.speed = vm.leveller.speed
        doc.leveller.lookahead = vm.leveller.lookahead
        doc.leveller.amountPct = vm.leveller.amount
        doc.leveller.maxGainDb = vm.leveller.maxGainDB
        doc.leveller.gateDb = vm.leveller.gateDB
        doc.leveller.detectorMask = Int(vm.leveller.detectorMask)
        doc.leveller.applyMask = Int(vm.leveller.applyMask)

        // Optional blocks are written only when the source device had the
        // feature, so a document never claims something the device never had.
        if vm.firmwareSupportsPsybass {
            var block = PsybassBlock()
            block.enabled = vm.psybassEnabled
            block.cutoffHz = vm.psybass.cutoffHz
            block.harmonicsDb = vm.psybass.harmonicsDB
            block.driveDb = vm.psybass.driveDB
            block.characterPct = vm.psybass.characterPct
            block.originalDb = vm.psybass.originalDB
            block.outputMask = Int(vm.psybass.outputMask)
            doc.psybass = block
        }

        if vm.firmwareSupportsUpmixer {
            var block = UpmixBlock(vm.upmix.profiles[0])
            block.additionalProfiles = vm.upmix.profiles.dropFirst().map(UpmixBlock.init)
            doc.upmix = block
        }

        if vm.firmwareSupportsSpatializer {
            doc.spatial = SpatialBlock(vm.spatial.config(enabled: vm.spatialEnabled))
        }

        if vm.decodeConfigSupported {
            doc.decode = DecodeBlock(vm.decodeConfig)
        }

        if vm.firmwareSupportsSubharm {
            var block = SubharmBlock()
            block.enabled = vm.subharmEnabled
            block.lowDb = vm.subharm.lowDB
            block.highDb = vm.subharm.highDB
            block.boostDb = vm.subharm.boostDB
            block.outputMask = Int(vm.subharm.outputMask)
            // V30 fields keep their defaults on V29 firmware, which has no such
            // state to capture.  Solo is never written: it is runtime-only.
            if vm.firmwareSupportsSubharmExtended {
                block.topDb = vm.subharm.topDB
                block.selectMode = vm.subharm.selectMode
                block.selectDepthPct = vm.subharm.selectDepthPct
                block.selectHoldMs = vm.subharm.selectHoldMs
                block.ceilingDb = vm.subharm.ceilingDB
                block.linkPairs = vm.subharm.linkPairs
            }
            doc.subharm = block
        }

        if vm.firmwareSupportsTube {
            var block = TubeBlock()
            block.enabled = vm.tubeEnabled
            block.outputMask = Int(vm.tube.outputMask)
            block.tubeType = vm.tube.type
            block.driveDb = vm.tube.driveDB
            block.biasPct = vm.tube.biasPct
            block.asymDb = vm.tube.asymDB
            block.hardnessPct = vm.tube.hardnessPct
            block.sagPct = vm.tube.sagPct
            block.rectifier = vm.tube.rectifier
            block.xfmrEnabled = vm.tube.xfmrEnabled
            block.xfmrDamping = vm.tube.xfmrDamping
            block.xfmrResHz = vm.tube.xfmrResHz
            block.mixPct = vm.tube.mixPct
            block.trimDb = vm.tube.trimDB
            doc.tube = block
        }

        // Channels: every input the platform has (not just the ones currently
        // streaming - the dormant ones still hold EQ on the device), then every
        // output.
        for input in 0..<vm.chOut1 {
            doc.channels.append(channelBlock(vm: vm, ref: .input(input), platform: platform))
        }
        for output in 0..<vm.numOutputChannels {
            doc.channels.append(channelBlock(vm: vm, ref: .output(output), platform: platform))
        }

        // Matrix
        for input in 0..<MAX_MATRIX_INPUTS {
            for output in 0..<vm.numOutputChannels {
                var cp = CrosspointBlock()
                cp.input = input
                cp.output = output
                cp.enabled = vm.matrixRouting[input][output]
                cp.invert = vm.matrixInvert[input][output]
                cp.gainDb = vm.matrixGain[input][output]
                doc.matrix.append(cp)
            }
        }

        doc.io = ioBlock(vm: vm)
        return doc
    }

    private static func channelBlock(vm: DSPViewModel, ref: PresetChannelRef,
                                     platform: String) -> ChannelBlock {
        var block = ChannelBlock()
        let eqCh: Int

        switch ref {
        case .input(let input):
            eqCh = input
            block.channelId = PresetChannelID.id(forInput: input)
            block.inputIndex = input
            block.isOutput = false
        case .output(let output):
            eqCh = vm.eqChannel(forOutput: output)
            block.channelId = PresetChannelID.id(forOutput: output, platform: platform)
            block.outputIndex = output
            block.isOutput = true
            block.gainDb = vm.outputGainDB[output]
            block.muted = vm.outputMuted[output]
            block.enabled = vm.outputEnabled[output]
            block.outputDelayMs = vm.outputDelayMS[output]
            if vm.firmwareSupportsLimiter, output < vm.limiter.outputs.count {
                block.limiter = LimiterBlock(vm.limiter.outputs[output])
            }
            block.crossover = (vm.xoverData[eqCh] ?? []).map { BandBlock($0) }
        }

        block.eqChannel = eqCh
        block.name = eqCh < vm.channelNames.count ? vm.channelNames[eqCh] : ""
        block.delayMs = vm.channelDelays[eqCh] ?? 0
        block.eq = (vm.channelData[eqCh] ?? []).map { BandBlock($0) }
        return block
    }

    private static func ioBlock(vm: DSPViewModel) -> IoBlock {
        var io = IoBlock()
        io.outputPins = Array(vm.outputPins.prefix(vm.numOutputSlots))
        io.outputSlotTypes = vm.outputSlotTypes
        io.outputPinsR = Array(vm.outputPinsR.prefix(vm.numOutputSlots))
        io.pwmLevels = Array(vm.pwmLevels.prefix(vm.numOutputSlots))
        io.outputsEnabled = vm.hasOutputSwitch ? vm.eventualOutputBlock.on : nil
        io.outputSlotCount = vm.eventualOutputBlock.count
        io.i2sBckPin = vm.i2sBckPin
        io.mckEnabled = vm.mckEnabled
        io.mckPin = vm.mckPin
        io.mckMultiplier = vm.mckMultiplier
        io.i2sClockMode = vm.i2sClockMode
        io.i2sClockPinMode = vm.i2sClockPinMode
        io.i2sBckPinSlave = vm.i2sBckPinSlave

        // The shared schema's S/PDIF pin array is three long (input 1 plus two
        // optional).  The fourth input is newer than the schema, so its pin
        // travels in its own additive field.
        io.spdifRxPins = (0..<3).map { vm.spdifPin(index: $0) }
        if SPDIF_RX_NUM_INPUTS > 3 { io.spdifRxPin4 = vm.spdifPin(index: 3) }
        // The block model in its own fields; the old per-input mask is kept
        // for readers that predate it (inputs 2..count while the block is on).
        io.spdifInputEnabled = vm.spdifRxEnabled
        io.spdifInputCount = vm.spdifRxCount
        io.spdifEnabledExt = (1..<SPDIF_RX_NUM_INPUTS).reduce(into: UInt8(0)) { mask, index in
            if vm.spdifInputEnabled(index: index) { mask |= UInt8(1) << (index - 1) }
        }

        io.i2sRxPins = vm.i2sRxPins
        io.i2sInputChannels = vm.i2sInputChannels
        io.i2sInputRateHz = vm.i2sInputRateHz
        io.i2sInputEnabled = vm.i2sInputEnabled

        io.adatEnabled = vm.adatEnabled
        io.adatPin = vm.adatPin
        io.adatInputEnabled = vm.adatInputEnabled
        io.adatInputPin = vm.adatInputPin
        io.adatInputClockMode = vm.adatInputClockMode

        if vm.dacHwMuteSupported { io.dacHwMute = DacHwMuteBlock(vm.dacHwMuteConfig) }
        return io
    }
}

// MARK: - Apply options and report

/// Which parts of a document an import should apply.
struct PresetApplyOptions {
    /// EQ, crossover, delays, gains, matrix, the DSP feature blocks and channel
    /// names.  Always applied - it is what a configuration file is for.
    var audioProcessing = true

    /// Listening volume.  Off by default: a document from another
    /// system would otherwise change how loud the room gets on import.
    var volumeLevels = false

    /// GPIO pin assignments, clocking, ADAT, the S/PDIF & I2S input wiring,
    /// the output limiters, the AC-3 / DTS decode settings and LG Sound Sync.
    /// Off by default - these describe a board, not a listening setup.
    var hardwareIO = false

    /// With `hardwareIO`, only the wiring a preset can have of its own, so not
    /// the limiters, the decode settings or LG Sound Sync.
    var onlyPresetWiring = false

    /// Restoring a backup slot rather than importing a file.  An import
    /// leaves alone whatever the document does not mention; a restore must
    /// not, or each slot would inherit whatever the previous one left live.
    /// So an absent feature block turns that feature off, a channel without
    /// bands is flattened, and missing channels and crosspoints take their
    /// factory state (see `PresetDocument.filledForRestore`).
    var restoreMode = false
}

/// What the connected device has, for `PresetDocument.filledForRestore`.
/// Separate from the view model so the fill is testable without one.
struct PresetRestoreCapabilities {
    var platform = ""
    var inputs = MAX_MATRIX_INPUTS
    var outputs = WIRE_MAX_OUTPUT_CHANNELS
    var psybass = false
    var subharm = false
    var tube = false
    var upmix = false
    var spatial = false
    var crossover = false
    var limiter = false
    var decode = false

    init() {}

    init(vm: DSPViewModel) {
        platform = vm.platformName
        inputs = vm.chOut1
        outputs = vm.numOutputChannels
        psybass = vm.firmwareSupportsPsybass
        subharm = vm.firmwareSupportsSubharm
        tube = vm.firmwareSupportsTube
        upmix = vm.firmwareSupportsUpmixer
        spatial = vm.firmwareSupportsSpatializer
        crossover = vm.firmwareSupportsCrossover
        limiter = vm.firmwareSupportsLimiter
        decode = vm.decodeConfigSupported
    }
}

extension PresetDocument {
    /// This document with every gap filled by the factory state, for a
    /// restore.  Only features the device has are filled, so a gap for a
    /// feature it lacks is not reported as skipped.
    func filledForRestore(_ caps: PresetRestoreCapabilities) -> PresetDocument {
        var doc = self
        // The apply ignores it where the device has no tone controls.
        if doc.tone == nil { doc.tone = ToneBlock() }
        if doc.psybass == nil, caps.psybass { doc.psybass = PsybassBlock() }
        if doc.subharm == nil, caps.subharm { doc.subharm = SubharmBlock() }
        if doc.tube == nil, caps.tube { doc.tube = TubeBlock() }
        if doc.spatial == nil, caps.spatial { doc.spatial = SpatialBlock(SpatialConfig()) }
        if doc.upmix == nil, caps.upmix {
            var block = UpmixBlock(UpmixProfile())
            block.additionalProfiles = [UpmixBlock(UpmixProfile())]
            doc.upmix = block
        }
        if doc.decode == nil, caps.decode { doc.decode = DecodeBlock(DecodeConfig()) }

        // One flat band is enough: the apply flattens every band past the
        // ones a document carries.
        let flat = [BandBlock()]
        var present = Set<PresetChannelRef>()
        for i in doc.channels.indices {
            if let ref = doc.channels[i].ref(platform: caps.platform) { present.insert(ref) }
            if doc.channels[i].eq.isEmpty { doc.channels[i].eq = flat }
            guard doc.channels[i].isOutput else { continue }
            if doc.channels[i].crossover.isEmpty, caps.crossover { doc.channels[i].crossover = flat }
            if doc.channels[i].limiter == nil, caps.limiter { doc.channels[i].limiter = LimiterBlock() }
        }
        for input in 0..<caps.inputs where !present.contains(.input(input)) {
            var ch = ChannelBlock()
            ch.channelId = PresetChannelID.id(forInput: input)
            ch.inputIndex = input
            ch.eq = flat
            doc.channels.append(ch)
        }
        for output in 0..<caps.outputs where !present.contains(.output(output)) {
            var ch = ChannelBlock()
            ch.channelId = PresetChannelID.id(forOutput: output, platform: caps.platform)
            ch.isOutput = true
            ch.outputIndex = output
            ch.outputDelayMs = 0
            ch.eq = flat
            if caps.crossover { ch.crossover = flat }
            if caps.limiter { ch.limiter = LimiterBlock() }
            doc.channels.append(ch)
        }

        var routed = Set<Int>()
        for cp in doc.matrix { routed.insert(cp.input * 256 + cp.output) }
        for input in 0..<MAX_MATRIX_INPUTS {
            for output in 0..<caps.outputs where !routed.contains(input * 256 + output) {
                var cp = CrosspointBlock()
                cp.input = input
                cp.output = output
                doc.matrix.append(cp)
            }
        }
        return doc
    }
}

/// What an import actually did, so the user is told rather than left to infer
/// it from the UI.  A reference type because the apply steps run as closures.
final class PresetApplyReport {
    var channelsApplied = 0
    var bandsApplied = 0
    var crossoverBandsApplied = 0
    var crosspointsApplied = 0

    /// Channels in the document that this device does not have.
    var missingChannels: [String] = []

    /// Blocks skipped because this firmware or platform lacks the feature, or
    /// because the device refused the write.
    private(set) var skipped: [String] = []

    /// Records a reason once.  Per-band problems would otherwise repeat for
    /// every band in the file.
    func skip(_ reason: String) {
        guard !skipped.contains(reason) else { return }
        skipped.append(reason)
    }

    /// Another DSPi Link session held the device lock, so nothing was sent.
    var lockedOut = false

    var isClean: Bool { missingChannels.isEmpty && skipped.isEmpty }
}

// MARK: - Apply

enum PresetDocumentApply {

    /// One unit of work.  `blocking` marks the steps that issue synchronous
    /// control transfers (every pin and clock setter does): those must run off
    /// the main thread, while the audio setters mutate `@Published` state and
    /// so must run on it.
    private struct Step {
        let blocking: Bool
        let work: () -> Void
    }

    /// Push a document to the device.  Call on the main thread.
    ///
    /// Steps are run one per run-loop turn so a progress sheet actually redraws;
    /// `completion` lands back on the main thread when everything has been sent.
    ///
    /// `holdingLock`: the caller already holds the device lock (a backup
    /// restore, which applies several documents under one).  Taking it again
    /// here would release the caller's lock at the end, as releases are not
    /// counted.
    static func apply(_ doc: PresetDocument, to vm: DSPViewModel,
                      options: PresetApplyOptions,
                      holdingLock: Bool = false,
                      progress: @escaping (Double) -> Void = { _ in },
                      completion: @escaping (PresetApplyReport) -> Void) {
        let report = PresetApplyReport()
        let platform = vm.platformName
        let doc = options.restoreMode ? doc.filledForRestore(PresetRestoreCapabilities(vm: vm)) : doc

        // Index the document by the channel it refers to on *this* device, and
        // name the blocks that don't land anywhere.
        var byRef: [PresetChannelRef: PresetDocument.ChannelBlock] = [:]
        for block in doc.channels {
            // A hand-edited file with a duplicated channel applies the last one
            // rather than failing.
            guard let ref = block.ref(platform: platform), exists(ref, on: vm) else {
                report.missingChannels.append(block.name.isEmpty ? "channel \(block.channelId)" : block.name)
                continue
            }
            byRef[ref] = block
        }

        var steps: [Step] = []

        // With hardware IO applied, the input source goes with the pins: it is
        // a pin-checked start, so it comes after the pins it needs (see PinIOApply).
        let ioOwnsStarts = options.hardwareIO
        if options.audioProcessing {
            steps += audioSteps(doc, vm: vm, byRef: byRef, report: report, ioOwnsStarts: ioOwnsStarts,
                                restoring: options.restoreMode)
        }
        if options.volumeLevels {
            steps.append(Step(blocking: false) {
                vm.setUserVolume(doc.global.userVolumeDb)
            })
        }
        if options.hardwareIO {
            // The device stores these by itself, so an import needs a way back.
            if !options.restoreMode {
                SettingsHistory.shared.willEditDevice()
                SettingsHistory.shared.willEditWiring()
            }
            steps.append(Step(blocking: true) { applyIO(doc, vm: vm, applySource: options.audioProcessing,
                                                                report: report) })
            if !options.onlyPresetWiring {
                steps.append(Step(blocking: false) { applyLimiters(byRef, vm: vm, report: report) })
                steps.append(Step(blocking: false) { applyDecode(doc, vm: vm, report: report) })
            }
            // A backup keeps it apart from the wiring.
            if !options.restoreMode {
                steps.append(Step(blocking: false) { applyLgSoundSync(doc, vm: vm, report: report) })
            }
        }

        // The sound is not stored in a preset, so that stays marked dirty -
        // which is what the result dialog tells the user.
        //
        // The whole apply holds the device lock (spec 7.7) so no other session
        // interleaves its writes with the document's.  Acquiring may wait on
        // the network, so it happens off the main thread.
        if holdingLock {
            run(steps, index: 0, progress: progress) { completion(report) }
            return
        }
        let transport = vm.transport
        DispatchQueue.global(qos: .userInitiated).async {
            let locked = transport.acquireDeviceLock(reason: "Applying configuration",
                                                     timeout: DeviceLock.maxTimeout)
            DispatchQueue.main.async {
                guard locked else {
                    report.lockedOut = true
                    completion(report)
                    return
                }
                run(steps, index: 0, progress: progress) {
                    transport.releaseDeviceLock()
                    completion(report)
                }
            }
        }
    }

    private static func run(_ steps: [Step], index: Int,
                            progress: @escaping (Double) -> Void,
                            done: @escaping () -> Void) {
        guard index < steps.count else {
            progress(1.0)
            done()
            return
        }
        let step = steps[index]
        let queue = step.blocking ? DispatchQueue.global(qos: .userInitiated) : DispatchQueue.main
        queue.async {
            step.work()
            DispatchQueue.main.async {
                progress(Double(index + 1) / Double(steps.count))
                run(steps, index: index + 1, progress: progress, done: done)
            }
        }
    }

    private static func exists(_ ref: PresetChannelRef, on vm: DSPViewModel) -> Bool {
        switch ref {
        case .input(let input):   return input >= 0 && input < vm.chOut1
        case .output(let output): return output >= 0 && output < vm.numOutputChannels
        }
    }

    // MARK: Audio processing

    private static func audioSteps(_ doc: PresetDocument, vm: DSPViewModel,
                                   byRef: [PresetChannelRef: PresetDocument.ChannelBlock],
                                   report: PresetApplyReport, ioOwnsStarts: Bool, restoring: Bool) -> [Step] {
        var steps: [Step] = []

        // No links while the channels are written: the device would carry each
        // value on to the linked channels.  The document's links come last.
        // A restored preset must not take links from the one before it.
        let links = doc.linkTable(inputCount: vm.chOut1, outputCount: vm.numOutputChannels,
                                  keeping: restoring ? nil : vm.channelLinks)
        steps.append(Step(blocking: false) { vm.setChannelLinks(ChannelLinkTable()) })
        steps.append(Step(blocking: true) { DSPViewModel.waitForLinkWrites() })

        // Output enables.  None is pin-checked, so no ordering is needed.
        steps.append(Step(blocking: false) {
            for output in 0..<vm.numOutputChannels {
                guard let block = byRef[.output(output)], vm.outputEnabled[output] != block.enabled else { continue }
                vm.setOutputEnable(output: output, enabled: block.enabled)
            }
        })

        // One step per channel, so the progress bar tracks something real.
        for input in 0..<vm.chOut1 {
            guard let block = byRef[.input(input)] else { continue }
            steps.append(Step(blocking: false) {
                applyChannel(block, ref: .input(input), vm: vm, report: report)
                vm.setPreampChannel(channel: input, db: preamp(doc, input: input))
            })
        }
        for output in 0..<vm.numOutputChannels {
            guard let block = byRef[.output(output)] else { continue }
            steps.append(Step(blocking: false) {
                applyChannel(block, ref: .output(output), vm: vm, report: report)
            })
        }

        steps.append(Step(blocking: false) {
            vm.setChannelLinks(links)
        })
        steps.append(Step(blocking: true) { DSPViewModel.waitForLinkWrites() })

        steps.append(Step(blocking: false) { applyMatrix(doc, vm: vm, report: report) })
        steps.append(Step(blocking: false) { applyFeatureBlocks(doc, vm: vm, report: report, setSource: !ioOwnsStarts,
                                                                 restoring: restoring) })
        return steps
    }

    /// Output limiters, from each output's block.  A limiter protects the
    /// hardware on an output, so they come with the hardware I/O option.  A
    /// block without a limiter leaves that output's alone.
    private static func applyLimiters(_ byRef: [PresetChannelRef: PresetDocument.ChannelBlock],
                                      vm: DSPViewModel, report: PresetApplyReport) {
        let blocks = (0..<vm.numOutputChannels).compactMap { out in
            byRef[.output(out)]?.limiter.map { (out, $0) }
        }
        guard !blocks.isEmpty else { return }
        guard vm.firmwareSupportsLimiter else {
            report.skip("Output limiter (not supported by this firmware)")
            return
        }
        var targets: [Int: LimiterOutputSettings] = [:]
        for (output, lm) in blocks {
            targets[output] = LimiterOutputSettings(enabled: lm.enabled, thresholdDB: lm.thresholdDb,
                                                    releaseMs: lm.releaseMs, linkGroup: lm.linkGroup)
        }
        vm.applyLimiterSettings(targets)
    }

    private static func applyLgSoundSync(_ doc: PresetDocument, vm: DSPViewModel, report: PresetApplyReport) {
        if vm.lgSoundSyncSupported {
            vm.setLgSoundSyncEnabled(doc.global.lgSoundSyncEnabled)
        } else if doc.global.lgSoundSyncEnabled {
            report.skip("LG Sound Sync (not supported by this firmware)")
        }
    }

    private static func applyDecode(_ doc: PresetDocument, vm: DSPViewModel, report: PresetApplyReport) {
        guard let block = doc.decode else { return }
        guard vm.decodeConfigSupported else {
            report.skip("AC-3 / DTS decode settings (not supported by this firmware)")
            return
        }
        let config = block.config
        guard config != vm.decodeConfig else { return }
        vm.setDecodeConfig(config)
    }

    private static func preamp(_ doc: PresetDocument, input: Int) -> Float {
        input < doc.global.inputPreampsDb.count ? doc.global.inputPreampsDb[input] : 0
    }

    private static func applyChannel(_ block: PresetDocument.ChannelBlock, ref: PresetChannelRef,
                                     vm: DSPViewModel, report: PresetApplyReport) {
        let eqCh: Int
        switch ref {
        case .input(let input):   eqCh = input
        case .output(let output): eqCh = vm.eqChannel(forOutput: output)
        }

        if !block.name.isEmpty, eqCh < vm.channelNames.count, block.name != vm.channelNames[eqCh] {
            vm.setChannelName(channel: eqCh, name: block.name)
        }
        vm.setDelay(ch: eqCh, ms: block.delayMs)

        if case .output(let output) = ref {
            vm.setOutputGain(output: output, db: block.gainDb)
            if vm.outputMuted[output] != block.muted {
                vm.setOutputMute(output: output, muted: block.muted)
            }
            // Additive field: a document written by a build (or a platform) that
            // doesn't carry it has the output's delay in `delayMs` above.
            if let delay = block.outputDelayMs { vm.setOutputDelay(output: output, ms: delay) }
        }

        // A document that carries no bands for this channel leaves its EQ alone
        // (the same rule a filter file with no PEQ section follows); one that
        // carries some flattens the rest, so an imported channel is never a
        // blend of two configurations.  Bands past this channel's bank are
        // dropped - a wider source read by a narrower build.
        if !block.eq.isEmpty {
            let bandCount = vm.channelData[eqCh]?.count ?? 10
            for band in 0..<bandCount {
                let params = band < block.eq.count
                    ? sanitize(block.eq[band].filterParams, vm: vm, report: report)
                    : FilterParams(type: .flat)
                vm.setFilter(ch: eqCh, band: band, p: params)
                report.bandsApplied += 1
            }
        }

        if case .output = ref, !block.crossover.isEmpty {
            if vm.isDeviceConnected && !vm.firmwareSupportsCrossover {
                report.skip("Crossover bands (not supported by this firmware)")
            } else {
                for band in 0..<DSPViewModel.crossoverBandsPerChannel {
                    let params = band < block.crossover.count
                        ? block.crossover[band].filterParams
                        : FilterParams(type: .flat)
                    vm.setCrossoverBand(ch: eqCh, localBand: band, p: params)
                    report.crossoverBandsApplied += 1
                }
            }
        }

        report.channelsApplied += 1
    }

    /// Neutralise a band the connected firmware can't represent.  Writing one
    /// blind would leave the device audibly different from what the app shows:
    /// an unknown type is rejected outright, and a bypass flag on firmware
    /// without per-band bypass would leave the band audible while the app
    /// believed it muted.
    private static func sanitize(_ params: FilterParams, vm: DSPViewModel,
                                 report: PresetApplyReport) -> FilterParams {
        var params = params
        if !vm.firmwareSupports(filterType: params.type) {
            report.skip("\(params.type.name) bands (not supported by this firmware) were set to Off")
            return FilterParams(type: .flat)
        }
        if params.bypass && vm.isDeviceConnected && !vm.firmwareSupportsBandBypass {
            report.skip("Per-band bypass (not supported by this firmware) was cleared")
            params.bypass = false
        }
        return params
    }

    private static func applyMatrix(_ doc: PresetDocument, vm: DSPViewModel,
                                    report: PresetApplyReport) {
        for cp in doc.matrix {
            guard cp.input >= 0, cp.input < MAX_MATRIX_INPUTS,
                  cp.output >= 0, cp.output < vm.numOutputChannels else { continue }
            vm.setMatrixRoute(input: cp.input, output: cp.output,
                              enabled: cp.enabled, gain: cp.gainDb, invert: cp.invert)
            report.crosspointsApplied += 1
        }
    }

    private static func applyFeatureBlocks(_ doc: PresetDocument, vm: DSPViewModel,
                                           report: PresetApplyReport, setSource: Bool, restoring: Bool) {
        // Master EQ bypass and input source.  (The per-input preamps are applied
        // with their channels - see audioSteps.)
        vm.setBypass(doc.global.bypass)

        if !setSource {
            // Applied with the pins, by the hardware IO step.
        } else if vm.inputSourceSupported {
            // Without the hardware IO step the input blocks stay as they are,
            // and the device refuses a source whose block is off.
            let src = doc.global.inputSource
            if vm.inputSource != src, vm.inputSourceSelectable(src) {
                vm.setInputSource(src)
            } else if vm.inputSource != src, let reason = wirelessSourceSkip(src, vm: vm) {
                report.skip(reason)
            } else if vm.inputSource != src {
                let fix = restoring ? "turn it on in Settings > Inputs, select it and save the preset"
                                    : "apply Hardware I/O too, or turn it on in Settings"
                report.skip("Input source \(vm.builtInInputSourceTitle(src)) (its input is switched off on this device; \(fix))")
            }
        } else if doc.global.inputSource != INPUT_SOURCE_USB {
            report.skip("Input source (not supported by this firmware)")
        }

        // Each feature sets its parameters before its enable flag, so the device
        // never spends a moment running the feature with the old settings.
        vm.setLoudnessRef(doc.loudness.refSpl)
        vm.setLoudnessIntensity(doc.loudness.intensityPct)
        if vm.firmwareSupportsLoudnessMask {
            vm.setLoudnessMask(UInt16(truncatingIfNeeded: doc.loudness.outputMask))
        }
        if vm.loudnessTrebleSupported {
            vm.setLoudnessTreble(doc.loudness.trebleEnabled)
        } else if !doc.loudness.trebleEnabled {
            report.skip("Loudness bass only (not supported by this firmware)")
        }
        vm.setLoudness(doc.loudness.enabled)

        if let tone = doc.tone, vm.firmwareSupportsTone {
            let mode = ToneMode(rawValue: tone.mode) ?? .standard
            if vm.firmwareSupportsToneModes {
                vm.setToneMode(mode)
            } else if mode != .standard {
                report.skip("Tone mode \(mode.name) (not supported by this firmware)")
            }
            vm.setToneBass(tone.bassDb)
            vm.setToneTreble(tone.trebleDb)
            vm.setToneTilt(tone.tiltDb)
            vm.setToneMask(UInt16(truncatingIfNeeded: tone.outputMask))
            vm.setTone(tone.enabled)
        } else if let tone = doc.tone, tone != PresetDocument.ToneBlock() {
            report.skip("Tone controls (not supported by this firmware)")
        }

        vm.setCrossfeedPreset(doc.crossfeed.preset)
        vm.setCrossfeedFreq(doc.crossfeed.freqHz)
        vm.setCrossfeedFeed(doc.crossfeed.feedDb)
        vm.setCrossfeedITD(doc.crossfeed.itd)
        if vm.firmwareSupportsCrossfeedMask {
            vm.setCrossfeedMask(UInt8(truncatingIfNeeded: doc.crossfeed.outputPairMask))
        }
        vm.setCrossfeed(doc.crossfeed.enabled)

        vm.setLevellerSpeed(doc.leveller.speed)
        vm.setLevellerLookahead(doc.leveller.lookahead)
        vm.setLevellerAmount(doc.leveller.amountPct)
        vm.setLevellerMaxGain(doc.leveller.maxGainDb)
        vm.setLevellerGate(doc.leveller.gateDb)
        if vm.firmwareSupportsLevellerMasks {
            vm.setLevellerMasks(detector: UInt8(truncatingIfNeeded: doc.leveller.detectorMask),
                                apply: UInt8(truncatingIfNeeded: doc.leveller.applyMask))
        }
        vm.setLeveller(doc.leveller.enabled)

        if let psybass = doc.psybass {
            if vm.firmwareSupportsPsybass {
                vm.setPsybassCutoff(psybass.cutoffHz)
                vm.setPsybassHarmonics(psybass.harmonicsDb)
                vm.setPsybassDrive(psybass.driveDb)
                vm.setPsybassCharacter(psybass.characterPct)
                vm.setPsybassOriginal(psybass.originalDb)
                vm.setPsybassMask(UInt16(truncatingIfNeeded: psybass.outputMask))
                vm.setPsybass(psybass.enabled)
            } else {
                report.skip("Psychoacoustic bass (not supported by this firmware)")
            }
        }

        if let subharm = doc.subharm {
            if vm.firmwareSupportsSubharm {
                vm.setSubharmLow(subharm.lowDb)
                vm.setSubharmHigh(subharm.highDb)
                vm.setSubharmBoost(subharm.boostDb)
                vm.setSubharmMask(UInt16(truncatingIfNeeded: subharm.outputMask))
                if vm.firmwareSupportsSubharmExtended {
                    vm.setSubharmTop(subharm.topDb)
                    vm.setSubharmSelectMode(subharm.selectMode)
                    vm.setSubharmSelectDepth(subharm.selectDepthPct)
                    vm.setSubharmSelectHold(subharm.selectHoldMs)
                    vm.setSubharmCeiling(subharm.ceilingDb)
                    vm.setSubharmLinkPairs(subharm.linkPairs)
                } else if subharm.topDb > SUBHARM_LEVEL_MIN {
                    report.skip("Subharm 56-80 Hz band (needs wire format V30)")
                }
                vm.setSubharm(subharm.enabled)
            } else {
                report.skip("Subharmonic synthesizer (not supported by this firmware)")
            }
        }

        if let tube = doc.tube {
            if vm.firmwareSupportsTube {
                // The type goes first: it loads its row, and the stored knobs
                // written after it only drop the type to Custom if they differ
                // from that row.  So a file matching the row keeps its type,
                // and one that does not still restores its exact sound.
                vm.setTubeType(tube.tubeType)
                vm.setTubeBias(tube.biasPct)
                vm.setTubeAsym(tube.asymDb)
                vm.setTubeHardness(tube.hardnessPct)
                vm.setTubeSag(tube.sagPct)
                vm.setTubeDrive(tube.driveDb)
                vm.setTubeRectifier(tube.rectifier)
                vm.setTubeXfmrDamping(tube.xfmrDamping)
                vm.setTubeXfmrRes(tube.xfmrResHz)
                vm.setTubeXfmr(tube.xfmrEnabled)
                vm.setTubeMix(tube.mixPct)
                vm.setTubeTrim(tube.trimDb)
                vm.setTubeMask(UInt16(truncatingIfNeeded: tube.outputMask))
                vm.setTube(tube.enabled)
            } else {
                report.skip("Tube preamp (not supported by this firmware)")
            }
        }

        if let upmix = doc.upmix {
            if vm.firmwareSupportsUpmixer {
                var p0 = upmix.profile
                if upmix.isV1 {
                    // A v1 device routed through matrix rows 0-4; derive the
                    // routes from the document's matrix as the firmware does for
                    // an old preset slot (v2 spec §8.1).
                    p0.routes = UpmixProfile.migratedRoutes(from: doc.matrix.map {
                        UpmixProfile.MigrationCrosspoint(input: $0.input, output: $0.output, enabled: $0.enabled,
                                                         gainDB: $0.gainDb, invert: $0.invert)
                    }, outputs: vm.numOutputChannels)
                }
                vm.applyUpmixProfile(p0, profile: 0)
                let p1 = upmix.additionalProfiles?.first?.profile ?? UpmixProfile()
                vm.applyUpmixProfile(p1, profile: 1)
            } else {
                report.skip("Stereo upmixer (not supported by this device)")
            }
        }

        if let spatial = doc.spatial {
            if vm.firmwareSupportsSpatializer {
                vm.applySpatialConfig(spatial.config)
            } else {
                report.skip("Stereo spatializer (not supported by this firmware)")
            }
        }
    }

    // MARK: Physical IO

    /// The GPIO, clocking and input-wiring writes.  Synchronous and blocking -
    /// runs on a background queue.  Refusals are collected rather than thrown:
    /// the setters answer with a PIN_CONFIG_* status, and a GPIO that is already
    /// in use is otherwise refused silently, which surfaces later as no audio.
    private static func applyIO(_ doc: PresetDocument, vm: DSPViewModel,
                                applySource: Bool, report: PresetApplyReport) {
        let io = doc.io
        let generation = vm.transport.generation
        let current = DispatchQueue.main.sync { vm.currentPinIOConfig() }

        // The document as a target, for what this board has.  Unsupported
        // features are reported and left out, so the routine never sends them.
        var target = PinIOConfig()
        let slots = vm.numOutputSlots
        target.slotTypes = (0..<slots).map { $0 < io.outputSlotTypes.count ? io.outputSlotTypes[$0] : 0 }
        if let cur = current.outputPins {
            target.outputPins = (0..<slots).map { $0 < io.outputPins.count ? io.outputPins[$0] : cur[$0] }
        }
        if let cur = current.outputPinsR, let pins = io.outputPinsR {
            target.outputPinsR = (0..<slots).map { $0 < pins.count ? pins[$0] : cur[$0] }
        }
        if let cur = current.pwmLevels, let levels = io.pwmLevels {
            target.pwmLevels = (0..<slots).map { $0 < levels.count ? min(levels[$0], PWM_LEVEL_HIGH) : cur[$0] }
        }
        let block = outputBlockTarget(io, current: current, slots: slots)
        target.outputsOn = block.on
        target.outputCount = block.count
        if let skipped = block.skipped { report.skip(skipped) }
        if current.bckPins != nil {
            target.bckPins = [io.i2sBckPin, vm.i2sClockPinModeSupported ? io.i2sBckPinSlave : vm.i2sBckPinSlave]
            target.mckEnabled = io.mckEnabled
            target.mckPin = io.mckPin
            target.mckMultiplier = io.mckMultiplier
        }
        if vm.i2sClockPinModeSupported { target.clockPinMode = io.i2sClockPinMode }
        if vm.i2sClockModeSupported {
            target.clockMode = io.i2sClockMode
        } else if io.i2sClockMode != 0 {
            report.skip("I2S clock-slave mode (not supported by this firmware)")
        }
        if let pins = current.spdifPins {
            target.spdifPins = pins.indices.map { i in
                i == 0 ? (io.spdifRxPins.first ?? pins[0]) : (documentSpdifPin(io, index: i) ?? pins[i])
            }
            target.spdifEnabled = io.resolvedSpdifEnabled
            if current.spdifCount != nil {
                target.spdifCount = min(io.resolvedSpdifCount, pins.count)
            }
            if io.resolvedSpdifCount > pins.count {
                report.skip("S/PDIF inputs above \(pins.count) (not supported by this firmware)")
            }
            // The source belongs to the audio processing option; with it
            // ticked it is applied here, after the pins it needs.
            // The wireless sources have no block in the pin routine, so their switches are checked here.
            if applySource, let reason = wirelessSourceSkip(doc.global.inputSource, vm: vm) {
                report.skip(reason)
            } else if applySource {
                target.inputSource = doc.global.inputSource
            }
        } else if applySource && doc.global.inputSource != INPUT_SOURCE_USB {
            report.skip("Input source (not supported by this firmware)")
        }
        if let pins = current.i2sRxPins {
            let channels = min(io.i2sInputChannels, vm.i2sMaxInputChannels)
            if [2, 4, 6, 8].contains(channels) { target.i2sChannels = channels }
            target.i2sEnabled = io.resolvedI2sEnabled(inputSource: doc.global.inputSource)
            target.i2sRxPins = pins.indices.map { $0 < io.i2sRxPins.count ? io.i2sRxPins[$0] : pins[$0] }
            target.i2sRate = io.i2sInputRateHz
        }
        if current.adatPin != nil {
            target.adatPin = io.adatPin
            target.adatEnabled = io.adatEnabled
        } else if io.adatEnabled {
            report.skip("ADAT output (not supported by this device)")
        }
        if current.adatInPin != nil {
            if io.adatInputPin != ADAT_INPUT_PIN_UNSET { target.adatInPin = io.adatInputPin }
            target.adatInClockMode = io.adatInputClockMode
            target.adatInEnabled = io.adatInputEnabled
        } else if io.adatInputEnabled {
            report.skip("ADAT input (not supported by this device)")
        }

        let routine = vm.applyPinIO(current: current, target: target)
        for problem in routine.problems { report.skip(problem) }
        for note in routine.notes { report.skip(note) }
        guard vm.transport.generation == generation else { return }

        if let mute = io.dacHwMute {
            if vm.dacHwMuteSupported {
                vm.setDacHwMuteConfig(mute.config)
            } else {
                report.skip("External DAC hardware mute (not supported by this firmware)")
            }
        }
    }

    /// Why a Bluetooth, AirPlay or VBAN source in the document cannot be selected here, or nil.
    static func wirelessSourceSkip(_ source: Int, vm: DSPViewModel) -> String? {
        guard DSPViewModel.wirelessInputSources.contains(source),
              !vm.inputSourceSelectable(source) else { return nil }
        let name = vm.builtInInputSourceTitle(source)
        return vm.inputSourceMasks.exists(source)
            ? "Input source \(name) (the \(name) input is off; turn it on in Settings > Inputs)"
            : "Input source \(name) (this device has no \(name) input)"
    }

    /// The main output switch and count a document asks of this board; nil leaves
    /// the device's own value, as for every file from before the settings.
    static func outputBlockTarget(_ io: PresetDocument.IoBlock, current: PinIOConfig,
                                  slots: Int) -> (on: Bool?, count: Int?, skipped: String?) {
        let count = current.outputCount == nil ? nil : io.outputSlotCount.map { max(1, min($0, slots)) }
        guard current.outputsOn == nil else { return (io.outputsEnabled, count, nil) }
        return (nil, count, io.outputsEnabled == false ? "Main outputs off (this device can't switch them off)" : nil)
    }

    private static func documentSpdifPin(_ io: PresetDocument.IoBlock, index: Int) -> UInt8? {
        if index == 3 { return io.spdifRxPin4 }
        return index < io.spdifRxPins.count ? io.spdifRxPins[index] : nil
    }
}
