import Foundation

/// Which way a message went: from the desk to whatever talks to it (an editor app, a remote), or
/// to the desk.
public enum Direction: String, Codable, Hashable {
    case fromDesk, toDesk
}

/// One conversation with the desk, from the desk's side: its port, and who it talks to.
public struct FlowKey: Hashable, Codable, Comparable, CustomStringConvertible {
    public var proto: TransportProtocol
    public var deskPort: UInt16
    public var peer: IPv4
    public var peerPort: UInt16

    public init(proto: TransportProtocol, deskPort: UInt16, peer: IPv4, peerPort: UInt16) {
        self.proto = proto
        self.deskPort = deskPort
        self.peer = peer
        self.peerPort = peerPort
    }

    public var description: String { "\(proto.rawValue.uppercased()) \(deskPort) ↔ \(peer):\(peerPort)" }

    public static func < (a: FlowKey, b: FlowKey) -> Bool {
        (a.deskPort, a.proto.rawValue, a.peer, a.peerPort) < (b.deskPort, b.proto.rawValue, b.peer, b.peerPort)
    }
}

/// Where a kind of message travels: the desk's port, the protocol and the direction. Framing and
/// rules are kept per channel, since an editor port and a names port frame differently.
public struct ChannelKey: Hashable, Codable, Comparable, CustomStringConvertible {
    public var proto: TransportProtocol
    public var deskPort: UInt16
    public var direction: Direction

    public init(proto: TransportProtocol, deskPort: UInt16, direction: Direction) {
        self.proto = proto
        self.deskPort = deskPort
        self.direction = direction
    }

    public var description: String {
        "\(proto.rawValue.uppercased()) \(deskPort) \(direction == .fromDesk ? "from the desk" : "to the desk")"
    }

    public static func < (a: ChannelKey, b: ChannelKey) -> Bool {
        (a.deskPort, a.proto.rawValue, a.direction.rawValue) < (b.deskPort, b.proto.rawValue, b.direction.rawValue)
    }
}

/// One message to or from the desk, after reassembly and framing.
public struct WireMessage: Equatable {
    public var time: Double
    public var flow: FlowKey
    public var direction: Direction
    public var bytes: [UInt8]

    public var channel: ChannelKey { ChannelKey(proto: flow.proto, deskPort: flow.deskPort, direction: direction) }

    public init(time: Double, flow: FlowKey, direction: Direction, bytes: [UInt8]) {
        self.time = time
        self.flow = flow
        self.direction = direction
        self.bytes = bytes
    }
}

// MARK: Framing

/// How a stream splits into messages.
public enum Framing: Codable, Hashable, CustomStringConvertible {
    /// UDP: each datagram.
    case datagram
    /// TCP that nothing better explains: each segment's payload, as the sender wrote it.
    case segments
    /// Text, one message a line (RCP).
    case lines
    /// MIDI over TCP: SysEx and channel messages (Yamaha's editor port, A&H's TCP MIDI).
    case midi
    /// A length in a header (Yamaha's MMS frames: a 4-byte tag, then a big-endian length).
    case lengthPrefixed(LengthField)

    public var description: String {
        switch self {
        case .datagram: return "datagrams"
        case .segments: return "TCP segments (no framing found)"
        case .lines: return "text lines"
        case .midi: return "MIDI (SysEx and channel messages)"
        case .lengthPrefixed(let f): return f.description
        }
    }
}

/// A header's length field: a frame is `value + adjust` bytes long in all.
public struct LengthField: Codable, Hashable, CustomStringConvertible {
    public var offset: Int
    public var width: Int
    public var bigEndian: Bool
    public var adjust: Int
    /// Bytes every frame starts with (a tag such as "EEVT" may differ, so this may be empty).
    public var magic: [UInt8]

    public init(offset: Int, width: Int, bigEndian: Bool, adjust: Int, magic: [UInt8] = []) {
        self.offset = offset
        self.width = width
        self.bigEndian = bigEndian
        self.adjust = adjust
        self.magic = magic
    }

    public var description: String {
        "length-prefixed: \(width * 8)-bit \(bigEndian ? "big" : "little")-endian length at byte \(offset), frame = length + \(adjust)"
    }

    func value(_ b: ArraySlice<UInt8>) -> Int? {
        let s = b.startIndex + offset
        guard b.count >= offset + width else { return nil }
        var v = 0
        for i in 0..<width {
            let byte = Int(b[s + (bigEndian ? i : width - 1 - i)])
            v = v << 8 | byte
        }
        return v
    }

    /// The frame's whole length, if the header is there and makes sense.
    func frameLength(_ b: ArraySlice<UInt8>) -> Int? {
        guard let v = value(b) else { return nil }
        let l = v + adjust
        return l >= offset + width && l <= 1 << 20 ? l : nil
    }
}

/// Splits one direction of a stream into messages, a piece at a time.
public final class StreamFramer {
    public let framing: Framing
    private var buffer: [UInt8] = []
    /// When each byte still in the buffer arrived: (index of the piece's first byte, its time).
    private var arrivals: [(Int, Double)] = []
    private var runningStatus: UInt8?

    public init(_ framing: Framing) { self.framing = framing }

    public func feed(_ bytes: [UInt8], time: Double) -> [(time: Double, bytes: [UInt8])] {
        guard !bytes.isEmpty else { return [] }
        switch framing {
        case .datagram, .segments: return [(time, bytes)]
        default: break
        }
        arrivals.append((buffer.count, time))
        buffer += bytes
        var out: [(Double, [UInt8])] = []
        var start = 0
        func emit(_ end: Int) {
            out.append((timeOf(start), Array(buffer[start..<end])))
            start = end
        }
        loop: while start < buffer.count {
            switch framing {
            case .lines:
                guard let nl = buffer[start...].firstIndex(of: 0x0A) else { break loop }
                var end = nl
                if end > start, buffer[end - 1] == 0x0D { end -= 1 }
                let msg = Array(buffer[start..<end])
                let t = timeOf(start)
                start = nl + 1
                if !msg.isEmpty { out.append((t, msg)) }
            case .midi:
                guard let end = midiEnd(from: start) else { break loop }
                if end < 0 { start += 1; continue }          // a stray data byte with no status
                emit(end)
            case .lengthPrefixed(let f):
                if !f.magic.isEmpty, !buffer[start...].starts(with: f.magic) {
                    if buffer.count - start < f.magic.count, f.magic.starts(with: buffer[start...]) { break loop }
                    // Lost: find the next frame by its magic.
                    if let i = find(f.magic, from: start + 1) { start = i; continue }
                    start = max(start, buffer.count - f.magic.count + 1)
                    break loop
                }
                guard buffer.count - start >= f.offset + f.width else { break loop }
                guard let l = f.frameLength(buffer[start...]) else { start += 1; continue }
                guard buffer.count - start >= l else { break loop }
                emit(start + l)
            case .datagram, .segments:
                break loop
            }
        }
        if start > 0 {
            buffer.removeFirst(start)
            arrivals = arrivals.compactMap { $0.0 >= start ? ($0.0 - start, $0.1) : nil }
            if arrivals.first.map({ $0.0 > 0 }) ?? !buffer.isEmpty {
                arrivals.insert((0, time), at: 0)
            }
        }
        if buffer.count > 1 << 20 { buffer.removeAll(); arrivals.removeAll() }    // never framed: give up
        return out
    }

    private func timeOf(_ index: Int) -> Double {
        arrivals.last(where: { $0.0 <= index })?.1 ?? arrivals.first?.1 ?? 0
    }

    private func find(_ needle: [UInt8], from: Int) -> Int? {
        guard needle.count > 0, buffer.count >= needle.count, from <= buffer.count - needle.count else { return nil }
        for i in from...(buffer.count - needle.count) where buffer[i] == needle[0] {
            if buffer[i..<(i + needle.count)].elementsEqual(needle) { return i }
        }
        return nil
    }

    /// The end of the MIDI message at `i`; nil if it isn't all here, -1 to skip a stray byte.
    private func midiEnd(from i: Int) -> Int? {
        let b = buffer[i]
        if b == 0xF0 {
            guard let e = buffer[i...].firstIndex(of: 0xF7) else { return nil }
            return e + 1
        }
        if b >= 0xF8 { return i + 1 }
        var status = b, dataStart = i + 1
        if b < 0x80 {
            guard let r = runningStatus else { return -1 }
            status = r
            dataStart = i
        } else if b < 0xF0 {
            runningStatus = b
        }
        let n: Int
        switch status & 0xF0 {
        case 0xC0, 0xD0: n = 1
        case 0xF0: n = status == 0xF2 ? 2 : (status == 0xF1 || status == 0xF3 ? 1 : 0)
        default: n = 2
        }
        return buffer.count >= dataStart + n ? dataStart + n : nil
    }
}

/// Picks a framing for one channel from its bytes: the start of each of its streams, and the
/// segments as they came.
public enum FramingDetector {
    public static func detect(proto: TransportProtocol, streams: [[UInt8]], segments: [[UInt8]]) -> Framing {
        guard proto == .tcp else { return .datagram }
        let total = streams.reduce(0) { $0 + $1.count }
        guard total > 0 else { return .segments }
        let all = streams.flatMap { $0.prefix(65_536) }
        // Text: nearly all printable, with line ends.
        let printable = all.filter { ($0 >= 0x20 && $0 < 0x7F) || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }.count
        if Double(printable) / Double(all.count) > 0.97, all.contains(0x0A) { return .lines }
        // MIDI: every segment starts with a status byte, and there is SysEx.
        let starts = segments.filter { !$0.isEmpty }
        if !starts.isEmpty, starts.allSatisfy({ $0[0] >= 0x80 }), all.contains(0xF0),
           Double(starts.filter { $0[0] == 0xF0 || $0[0] & 0xF0 == 0xB0 || $0[0] & 0xF0 == 0x90 }.count) / Double(starts.count) > 0.6 {
            return .midi
        }
        if let f = lengthField(streams: streams.map { Array($0.prefix(65_536)) }) { return .lengthPrefixed(f) }
        return .segments
    }

    /// The length field that frames the most of every stream, from its first byte. Needs streams
    /// that start at their beginning (a connection seen from its SYN), and at least four frames.
    static func lengthField(streams: [[UInt8]]) -> LengthField? {
        let usable = streams.filter { $0.count >= 8 }
        guard !usable.isEmpty else { return nil }
        var best: (LengthField, Int, Int)?
        for offset in [0, 1, 2, 4, 6, 8] {
            for width in [2, 4] {
                for bigEndian in [true, false] {
                    for adjust in Set([0, offset + width, 2, 4, 8, 12, 16]) {
                        let f = LengthField(offset: offset, width: width, bigEndian: bigEndian, adjust: adjust)
                        var covered = 0, frames = 0, ok = true
                        for s in usable {
                            var i = 0, n = 0
                            while i < s.count {
                                guard let l = f.frameLength(s[i...]), l > f.offset + f.width || adjust > 0 else { break }
                                if i + l > s.count { break }
                                i += l
                                n += 1
                            }
                            // What's left must be a frame still arriving: a header's worth or less.
                            if s.count - i > max(256, s.count / 20) { ok = false; break }
                            covered += i
                            frames += n
                        }
                        guard ok, frames >= 4 else { continue }
                        if best == nil || covered > best!.1 || (covered == best!.1 && frames > best!.2) {
                            best = (f, covered, frames)
                        }
                    }
                }
            }
        }
        guard var f = best?.0 else { return nil }
        // Frames with many short lengths would fit any field: demand most of the bytes.
        let total = usable.reduce(0) { $0 + $1.count }
        guard Double(best!.1) / Double(total) > 0.9 else { return nil }
        // The magic: bytes before the length that every frame shares.
        var heads: [[UInt8]] = []
        for s in usable {
            var i = 0
            while i < s.count, let l = f.frameLength(s[i...]), i + l <= s.count {
                heads.append(Array(s[i..<(i + f.offset)]))
                i += l
            }
        }
        if let first = heads.first, !first.isEmpty {
            var n = first.count
            for h in heads { n = min(n, zip(h, first).prefix { $0 == $1 }.count) }
            f.magic = Array(first.prefix(n))
        }
        return f
    }
}

// MARK: Streams

/// Puts one direction of a TCP connection back in order.
final class TCPReassembly {
    private var next: UInt32?
    private var pending: [UInt32: (Double, [UInt8])] = [:]

    func feed(_ p: IPPacket) -> [(Double, [UInt8])] {
        if p.syn { next = p.seq &+ 1; pending.removeAll() }
        if next == nil { next = p.seq }
        guard !p.payload.isEmpty else { return [] }
        var out: [(Double, [UInt8])] = []
        place(p.seq, p.time, p.payload, into: &out)
        while let n = next, let (t, b) = pending.removeValue(forKey: n) { place(n, t, b, into: &out) }
        if pending.count > 64, let lowest = pending.keys.min(by: { Int32(bitPattern: $0 &- next!) < Int32(bitPattern: $1 &- next!) }) {
            next = lowest     // a gap that will never fill (capture dropped it): skip it
            while let n = next, let (t, b) = pending.removeValue(forKey: n) { place(n, t, b, into: &out) }
        }
        return out
    }

    private func place(_ seq: UInt32, _ time: Double, _ bytes: [UInt8], into out: inout [(Double, [UInt8])]) {
        guard let n = next else { return }
        let rel = Int(Int32(bitPattern: seq &- n))
        if rel == 0 {
            out.append((time, bytes))
            next = n &+ UInt32(bytes.count)
        } else if rel < 0 {
            let fresh = bytes.count + rel           // a retransmission that overlaps: keep the new part
            if fresh > 0 {
                out.append((time, Array(bytes.suffix(fresh))))
                next = n &+ UInt32(fresh)
            }
        } else {
            pending[seq] = (time, bytes)
        }
    }
}

/// Turns packets to and from one desk into messages: reassembled, framed, labelled with their
/// flow and direction. Framings not given are `segments` for TCP and `datagram` for UDP.
public final class DeskDemux {
    public let desk: IPv4
    public var framings: [ChannelKey: Framing]
    private var tcp: [FlowKey: [Direction: TCPReassembly]] = [:]
    private var framers: [FlowKey: [Direction: StreamFramer]] = [:]
    /// Flows whose opening (SYN) was seen.
    public private(set) var opened: Set<FlowKey> = []

    public init(desk: IPv4, framings: [ChannelKey: Framing] = [:]) {
        self.desk = desk
        self.framings = framings
    }

    /// Ports on the desk that were seen being connected to (a SYN without ACK went to them).
    private var servers: Set<UInt16> = []

    /// The flow and direction of a packet to or from the desk; nil for any other packet. When the
    /// desk and its peer share an address (a fake desk and an app on one computer's loopback), the
    /// desk's side is the port that was connected to, else the lower port: desks serve on fixed,
    /// low ports, and apps connect from high ones.
    public func classify(_ p: IPPacket) -> (FlowKey, Direction)? {
        if p.src == desk && p.dst == desk {
            if p.proto == .tcp, p.syn, !p.ack { servers.insert(p.dstPort) }
            let fromDesk = servers.contains(p.srcPort) ? true
                : servers.contains(p.dstPort) ? false
                : p.srcPort < p.dstPort
            return fromDesk
                ? (FlowKey(proto: p.proto, deskPort: p.srcPort, peer: p.dst, peerPort: p.dstPort), .fromDesk)
                : (FlowKey(proto: p.proto, deskPort: p.dstPort, peer: p.src, peerPort: p.srcPort), .toDesk)
        }
        if p.src == desk { return (FlowKey(proto: p.proto, deskPort: p.srcPort, peer: p.dst, peerPort: p.dstPort), .fromDesk) }
        if p.dst == desk { return (FlowKey(proto: p.proto, deskPort: p.dstPort, peer: p.src, peerPort: p.srcPort), .toDesk) }
        return nil
    }

    public func feed(_ p: IPPacket) -> [WireMessage] {
        guard let (flow, dir) = classify(p) else { return [] }
        if p.proto == .tcp, p.syn, dir == .toDesk { opened.insert(flow) }
        let pieces: [(Double, [UInt8])]
        if p.proto == .tcp {
            let r = tcp[flow, default: [:]][dir] ?? TCPReassembly()
            tcp[flow, default: [:]][dir] = r
            pieces = r.feed(p)
            if p.syn, framers[flow]?[dir] != nil { framers[flow]?[dir] = nil }   // a new connection on the same ports
        } else {
            pieces = [(p.time, p.payload)]
        }
        guard !pieces.isEmpty else { return [] }
        let key = ChannelKey(proto: p.proto, deskPort: flow.deskPort, direction: dir)
        let framer = framers[flow]?[dir] ?? StreamFramer(framings[key] ?? (p.proto == .tcp ? .segments : .datagram))
        framers[flow, default: [:]][dir] = framer
        var out: [WireMessage] = []
        for (t, b) in pieces {
            for m in framer.feed(b, time: t) {
                out.append(WireMessage(time: m.time, flow: flow, direction: dir, bytes: m.bytes))
            }
        }
        return out
    }

    /// Every message in a capture: framings detected per channel first (unless given), then
    /// everything split by them. Returns the framings it used too.
    public static func messages(in packets: [IPPacket], desk: IPv4,
                                framings given: [ChannelKey: Framing] = [:]) -> ([WireMessage], [ChannelKey: Framing]) {
        let probe = DeskDemux(desk: desk)
        var streams: [ChannelKey: [FlowKey: [UInt8]]] = [:]
        var segments: [ChannelKey: [[UInt8]]] = [:]
        var reassembly: [FlowKey: [Direction: TCPReassembly]] = [:]
        var syn: Set<FlowKey> = []
        for p in packets {
            guard let (flow, dir) = probe.classify(p) else { continue }
            let key = ChannelKey(proto: p.proto, deskPort: flow.deskPort, direction: dir)
            if p.proto == .tcp {
                if p.syn { syn.insert(flow) }
                let r = reassembly[flow, default: [:]][dir] ?? TCPReassembly()
                reassembly[flow, default: [:]][dir] = r
                for (_, b) in r.feed(p) { streams[key, default: [:]][flow, default: []] += b }
            }
            if !p.payload.isEmpty { segments[key, default: []].append(p.payload) }
        }
        var framings = given
        for key in Set(segments.keys) where framings[key] == nil {
            // Length fields need a stream read from its start; a flow already open when the
            // capture began starts anywhere.
            let fromStart = (streams[key] ?? [:]).filter { syn.contains($0.key) }.map(\.value)
            let any = (streams[key] ?? [:]).map(\.value)
            var f = FramingDetector.detect(proto: key.proto, streams: fromStart.isEmpty ? any : fromStart,
                                           segments: segments[key] ?? [])
            if case .lengthPrefixed = f, fromStart.isEmpty { f = .segments }
            framings[key] = f
        }
        let d = DeskDemux(desk: desk, framings: framings)
        var out: [WireMessage] = []
        for p in packets { out += d.feed(p) }
        out.sort { $0.time < $1.time }
        return (out, framings)
    }
}
