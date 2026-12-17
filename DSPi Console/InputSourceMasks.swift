import Foundation

/// INPUT.SOURCES: which input sources this board can ever offer and which a SET
/// of INPUT.SOURCE would accept now.  Bit n is source n (INPUT_SOURCE_*).
struct InputSourceMasks: Equatable {
    static let replyLength = 4

    var valid: UInt16
    var selectable: UInt16

    init(valid: UInt16, selectable: UInt16) {
        self.valid = valid
        self.selectable = selectable
    }

    /// Two little-endian u16s, valid then selectable.  Nil on a short reply.
    /// Selectable is kept within valid, so a source that cannot exist is never offered.
    init?(reply: Data) {
        guard reply.count >= Self.replyLength else { return nil }
        let b = [UInt8](reply.prefix(Self.replyLength))
        valid = UInt16(b[0]) | UInt16(b[1]) << 8
        selectable = (UInt16(b[2]) | UInt16(b[3]) << 8) & valid
    }

    /// An 8-byte NOTIFY_EVT_INPUT_SOURCES packet.  Nil for any other or a short packet.
    init?(notification p: Data) {
        let s = p.startIndex
        guard p.count >= 4 + Self.replyLength, p[s] == 0x02, p[s + 1] == NOTIFY_EVT_INPUT_SOURCES else { return nil }
        self.init(reply: Data(p[(s + 4)..<(s + 4 + Self.replyLength)]))
    }

    static func bit(_ source: Int) -> UInt16 {
        (0..<16).contains(source) ? 1 << UInt16(source) : 0
    }

    func exists(_ source: Int) -> Bool { valid & Self.bit(source) != 0 }
    func isSelectable(_ source: Int) -> Bool { selectable & Self.bit(source) != 0 }
}
