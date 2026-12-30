import Foundation

/// How room correction writes to a DSPi and reads it back.
///
/// The app's ordinary setters suit somebody moving a control: they step gains
/// by 0.1 dB, carry a change on to linked channels and return before the DSPi
/// has answered. A correction needs exact gains on one channel at a time, and
/// to know when they have landed.
@MainActor
extension DSPViewModel {

    /// Returns once the DSPi has everything written so far.
    ///
    /// Bands and links go out on queues of their own, so without this a gain
    /// could overtake the filters it makes room for.
    func finishWrites() async {
        let bands = bandWriter, transport = transport
        await Task.detached(priority: .userInitiated) {
            DSPViewModel.waitForLinkWrites()
            let deadline = Date().addingTimeInterval(2)
            while !bands.isIdle, Date() < deadline { Thread.sleep(forTimeInterval: 0.002) }
            // The last band is accepted a millisecond or two before it is used.
            Thread.sleep(forTimeInterval: 0.005)
            // The other writes are answered in order, so a read waits for them.
            _ = transport.getData(VC.ROUTE.MASTER_VOLUME, length: 4)
        }.value
    }

    func setLinks(_ links: ChannelLinkTable) async {
        guard links != channelLinks else { return }
        setChannelLinks(links)
        await finishWrites()
    }

    /// Sets one channel's trim or gain exactly, leaving its link behind.
    fileprivate func writeExactGain(channel: Int, db: Float) async {
        let value = db == 0 ? 0 : db   // -0 shows as "-0.0"
        // Left from a drag, either would put the old gain back on screen.
        let output = channel - chOut1
        heldLinkChanges[isLinkInput(channel) ? BULK_PREAMP_OFFSET + channel * 4
                                             : BULK_OUTPUTS_OFFSET + output * 12 + 4] = nil
        if !outputGainPreview.gains.isEmpty { outputGainPreview.gains.removeAll() }
        applyLinkGain(channel, value)
        let isLinked = channelLinks.link(for: .gain, channel: channel) != nil
        let command = isLinked ? VC.LINK.CHANNEL_GAIN
            : isLinkInput(channel) ? VC.ROUTE.PREAMP : VC.ROUTE.OUTPUT_GAIN
        let address = UInt16(isLinked || isLinkInput(channel) ? channel : output)
        let data = withUnsafeBytes(of: value.bitPattern.littleEndian) { Data($0) }
        let transport = transport
        let status = await Task.detached(priority: .userInitiated) {
            transport.setAndWait(command, value: address, data: data)
        }.value
        DeviceRefusal.notice.post(VendorRefusal(command: command, value: address, status: status))
    }

    /// From the DSPi itself: this app's own copy only says what it meant to send.
    fileprivate func readFloat(_ command: VendorCommand, _ address: Int) async -> Float? {
        guard let data = await readDevice(command, address, length: 4) else { return nil }
        return data.getFloat(at: 0)
    }

    private func readDevice(_ command: VendorCommand, _ address: Int, length: Int) async -> Data? {
        let transport = transport
        return await Task.detached(priority: .userInitiated) {
            guard let data = transport.getData(command, value: UInt16(address),
                                               length: UInt16(length)),
                  data.count >= length else { return nil }
            return data
        }.value
    }

    fileprivate func readRecord(channel: Int, band: Int) async -> FilterParams? {
        let address = Int(Self.filterBandAddress(ch: channel, band: band))
        guard let data = await readDevice(VC.FILTER.BAND, address, length: 16) else { return nil }
        return FilterParams(bandRecord: data)
    }
}

extension FilterParams {
    /// The inverse of `DSPViewModel.filterBandRecord`.
    init?(bandRecord data: Data) {
        guard data.count >= 16 else { return nil }
        let bytes = [UInt8](data.prefix(4))
        self.init(type: FilterType(rawValue: Int(bytes[0])) ?? .flat,
                  freq: data.getFloat(at: 4), q: data.getFloat(at: 8),
                  gain: data.getFloat(at: 12), bypass: bytes[1] == 1)
        if type == .linkwitzTransform {
            qp = Self.decodeQp(UInt16(bytes[2]) | UInt16(bytes[3]) << 8)
        }
    }
}

// MARK: - Applying a correction

@MainActor
extension DSPViewModel: CorrectionApplyTarget {
    var deviceSerial: String? { selectedDevice?.serial }
    var routingSnapshot: [[Bool]] { matrixRouting }
    var links: ChannelLinkTable { channelLinks }

    func writeBand(channel: Int, band: Int, params: FilterParams) {
        setFilter(ch: channel, band: band, p: params)
    }

    func readBand(channel: Int, band: Int) async -> FilterParams? {
        await readRecord(channel: channel, band: band)
    }

    func writeOutputGain(output: Int, db: Float) async {
        await writeExactGain(channel: eqChannel(forOutput: output), db: db)
    }

    func readOutputGain(output: Int) async -> Float? {
        await readFloat(VC.ROUTE.OUTPUT_GAIN, output)
    }

    func writeInputPreamp(channel: Int, db: Float) async {
        await writeExactGain(channel: channel, db: db)
    }

    func readInputPreamp(channel: Int) async -> Float? {
        await readFloat(VC.ROUTE.PREAMP, channel)
    }

    func writeCrossoverBand(channel: Int, localBand: Int, params: FilterParams) {
        setCrossoverBand(ch: channel, localBand: localBand, p: params)
    }

    func readCrossoverBand(channel: Int, localBand: Int) async -> FilterParams? {
        await readRecord(channel: channel, band: Self.crossoverWireBand(localBand))
    }
}

extension ChannelLinkTable {
    /// The links as they can be once every channel has its own correction.
    ///
    /// Linked channels hold the same EQ, which no two corrections are. Their
    /// gains keep moving together from wherever the match put them, and a
    /// crossover stays shared when all of them are getting the same one.
    func separated(for plans: [ChannelApplyPlan]) -> ChannelLinkTable {
        var table = self
        for index in active {
            var link = links[index]
            let touched = plans.filter { link.list.contains($0.destinationChannel) }
            guard !touched.isEmpty else { continue }
            link.settings.remove(.eq)
            if link.settings.contains(.gain) { link.keep.insert(.gain) }
            let crossovers = touched.compactMap(\.crossover)
            if !crossovers.isEmpty,
               crossovers.count < link.list.count
                || crossovers.contains(where: { $0.bands != crossovers[0].bands }) {
                link.settings.remove(.crossover)
            }
            link.tidy()
            table[index] = link
        }
        return table
    }

    /// Channels that would stop sharing their EQ.
    func losingEQ(for plans: [ChannelApplyPlan]) -> [Int] {
        active.map { links[$0] }
            .filter { link in
                link.settings.contains(.eq)
                    && plans.contains { link.list.contains($0.destinationChannel) }
            }
            .flatMap(\.list)
    }
}
