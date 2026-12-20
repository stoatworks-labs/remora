import Foundation

// Console profiling (docs/ARCHITECTURE.md §13): what is captured off the wire, and how it is read.
// Everything here is plain Swift, so a capture made anywhere (Remora's own, or Wireshark's .pcap)
// is analysed the same way on every system. Capturing live is the platform's
// (`Platform.packetCapture`).

/// The link layer a capture's packets start with: pcap's LINKTYPE numbers.
public enum LinkType: UInt32, Codable {
    /// BSD loopback: a 4-byte address family in the capturing machine's byte order (lo0).
    case null = 0
    case ethernet = 1
    /// A bare IP packet.
    case raw = 101
    /// OpenBSD loopback: the family in network byte order.
    case loop = 108
    /// Linux "cooked" capture (any).
    case linuxSLL = 113
}

/// One packet as it was captured.
public struct CapturedPacket: Equatable {
    /// Seconds since 1970.
    public var time: Double
    public var data: [UInt8]

    public init(time: Double, data: [UInt8]) {
        self.time = time
        self.data = data
    }
}

/// A classic pcap file (not pcapng): what Remora saves with a profile, and what Wireshark and
/// tcpdump write with `-F pcap`.
public enum PcapFile {
    public enum Failure: Error, CustomStringConvertible {
        case notPcap
        case truncated
        case unknownLinkType(UInt32)

        public var description: String {
            switch self {
            case .notPcap: return "not a pcap file (pcapng isn't read: save it from Wireshark as pcap)"
            case .truncated: return "the pcap file is cut short"
            case .unknownLinkType(let t): return "the capture's link type (\(t)) isn't one Remora reads"
            }
        }
    }

    public static func read(_ data: Data) throws -> (LinkType, [CapturedPacket]) {
        let b = [UInt8](data)
        guard b.count >= 24 else { throw Failure.notPcap }
        let magicLE = u32le(b, 0)
        let little: Bool
        let nanos: Bool
        switch magicLE {
        case 0xA1B2_C3D4: little = true; nanos = false
        case 0xA1B2_3C4D: little = true; nanos = true
        case 0xD4C3_B2A1: little = false; nanos = false
        case 0x4D3C_B2A1: little = false; nanos = true
        default: throw Failure.notPcap
        }
        func u32(_ o: Int) -> UInt32 { little ? u32le(b, o) : u32be(b, o) }
        let lt = u32(20) & 0x0FFF_FFFF
        guard let link = LinkType(rawValue: lt) else { throw Failure.unknownLinkType(lt) }
        var out: [CapturedPacket] = []
        var o = 24
        while o + 16 <= b.count {
            let sec = Double(u32(o)), frac = Double(u32(o + 4)), incl = Int(u32(o + 8))
            o += 16
            guard o + incl <= b.count else { throw Failure.truncated }
            out.append(CapturedPacket(time: sec + frac / (nanos ? 1e9 : 1e6), data: Array(b[o..<o + incl])))
            o += incl
        }
        return (link, out)
    }

    /// Microsecond timestamps, little-endian, as tcpdump writes on this Mac.
    public static func write(_ link: LinkType, _ packets: [CapturedPacket]) -> Data {
        var b: [UInt8] = []
        b.reserveCapacity(24 + packets.reduce(0) { $0 + 16 + $1.data.count })
        put32(&b, 0xA1B2_C3D4)
        b += [2, 0, 4, 0]                  // version 2.4
        put32(&b, 0)                       // thiszone
        put32(&b, 0)                       // sigfigs
        put32(&b, 262_144)                 // snaplen
        put32(&b, link.rawValue)
        for p in packets {
            let sec = p.time.rounded(.down)
            put32(&b, UInt32(max(0, sec)))
            put32(&b, UInt32(min(999_999, max(0, ((p.time - sec) * 1e6).rounded()))))
            put32(&b, UInt32(p.data.count))
            put32(&b, UInt32(p.data.count))
            b += p.data
        }
        return Data(b)
    }

    private static func put32(_ b: inout [UInt8], _ v: UInt32) {
        b += [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 24)]
    }
}

func u32le(_ b: [UInt8], _ o: Int) -> UInt32 {
    UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
}

func u32be(_ b: [UInt8], _ o: Int) -> UInt32 {
    UInt32(b[o]) << 24 | UInt32(b[o + 1]) << 16 | UInt32(b[o + 2]) << 8 | UInt32(b[o + 3])
}

func u16be(_ b: [UInt8], _ o: Int) -> UInt16 { UInt16(b[o]) << 8 | UInt16(b[o + 1]) }

public enum TransportProtocol: String, Codable, Hashable {
    case tcp, udp
}

/// An IPv4 address as a number, network order. Desks on show networks are IPv4.
public struct IPv4: Hashable, Codable, Comparable, CustomStringConvertible {
    public var value: UInt32

    public init(_ value: UInt32) { self.value = value }

    /// "192.168.0.5"; nil for anything else (a hostname, IPv6).
    public init?(_ text: String) {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var v: UInt32 = 0
        for p in parts {
            guard let n = UInt8(p) else { return nil }
            v = v << 8 | UInt32(n)
        }
        value = v
    }

    public var description: String {
        "\(value >> 24).\(value >> 16 & 0xFF).\(value >> 8 & 0xFF).\(value & 0xFF)"
    }

    public static func < (a: IPv4, b: IPv4) -> Bool { a.value < b.value }
}

/// A TCP segment or UDP datagram, with what profiling needs of its headers.
public struct IPPacket: Equatable {
    public var time: Double
    public var proto: TransportProtocol
    public var src: IPv4
    public var dst: IPv4
    public var srcPort: UInt16
    public var dstPort: UInt16
    public var payload: [UInt8]
    /// TCP only.
    public var seq: UInt32 = 0
    public var syn = false
    public var ack = false
    public var fin = false
    public var rst = false

    public init(time: Double, proto: TransportProtocol, src: IPv4, dst: IPv4, srcPort: UInt16, dstPort: UInt16,
                payload: [UInt8]) {
        self.time = time
        self.proto = proto
        self.src = src
        self.dst = dst
        self.srcPort = srcPort
        self.dstPort = dstPort
        self.payload = payload
    }

    /// The link layer off, IPv4 read, TCP or UDP read. Nil for anything else (ARP, IPv6, ICMP,
    /// fragments after the first).
    public static func decode(_ p: CapturedPacket, link: LinkType) -> IPPacket? {
        let d = p.data
        var o: Int
        switch link {
        case .ethernet:
            guard d.count >= 14 else { return nil }
            var type = u16be(d, 12)
            o = 14
            while type == 0x8100 || type == 0x88A8 {          // VLAN tags
                guard d.count >= o + 4 else { return nil }
                type = u16be(d, o + 2)
                o += 4
            }
            guard type == 0x0800 else { return nil }
        case .null, .loop:
            guard d.count >= 4 else { return nil }
            // AF_INET is 2 everywhere; the 4 bytes are in either order.
            guard u32le(d, 0) == 2 || u32be(d, 0) == 2 else { return nil }
            o = 4
        case .raw:
            o = 0
        case .linuxSLL:
            guard d.count >= 16, u16be(d, 14) == 0x0800 else { return nil }
            o = 16
        }
        guard d.count >= o + 20, d[o] >> 4 == 4 else { return nil }
        let ihl = Int(d[o] & 0x0F) * 4
        let total = Int(u16be(d, o + 2))
        let fragOffset = u16be(d, o + 6) & 0x1FFF
        guard ihl >= 20, fragOffset == 0 else { return nil }
        let end = min(d.count, o + max(total, ihl))
        let src = IPv4(u32be(d, o + 12)), dst = IPv4(u32be(d, o + 16))
        let t = o + ihl
        switch d[o + 9] {
        case 6:
            guard end >= t + 20 else { return nil }
            let off = Int(d[t + 12] >> 4) * 4
            guard off >= 20, end >= t + off else { return nil }
            var pk = IPPacket(time: p.time, proto: .tcp, src: src, dst: dst, srcPort: u16be(d, t),
                              dstPort: u16be(d, t + 2), payload: Array(d[(t + off)..<end]))
            pk.seq = u32be(d, t + 4)
            let flags = d[t + 13]
            pk.fin = flags & 0x01 != 0
            pk.syn = flags & 0x02 != 0
            pk.ack = flags & 0x10 != 0
            pk.rst = flags & 0x04 != 0
            return pk
        case 17:
            guard end >= t + 8 else { return nil }
            return IPPacket(time: p.time, proto: .udp, src: src, dst: dst, srcPort: u16be(d, t),
                            dstPort: u16be(d, t + 2), payload: Array(d[(t + 8)..<end]))
        default:
            return nil
        }
    }
}

/// Builds Ethernet frames for tests and fixtures: what a capture of a desk would hold.
public enum PacketBuilder {
    public static func ethernet(proto: TransportProtocol, src: IPv4, dst: IPv4, srcPort: UInt16, dstPort: UInt16,
                                payload: [UInt8], seq: UInt32 = 0, syn: Bool = false) -> [UInt8] {
        var f: [UInt8] = [0x02, 0, 0, 0, 0, 1, 0x02, 0, 0, 0, 0, 2, 0x08, 0x00]
        let l4: [UInt8]
        if proto == .tcp {
            var h: [UInt8] = []
            h += be16(srcPort) + be16(dstPort) + be32(seq) + be32(0)
            h += [0x50, syn ? 0x02 : 0x18] + be16(65535) + [0, 0, 0, 0]
            l4 = h + payload
        } else {
            l4 = be16(srcPort) + be16(dstPort) + be16(UInt16(8 + payload.count)) + [0, 0] + payload
        }
        var ip: [UInt8] = [0x45, 0] + be16(UInt16(20 + l4.count)) + [0, 0, 0x40, 0, 64, proto == .tcp ? 6 : 17, 0, 0]
        ip += be32(src.value) + be32(dst.value)
        f += ip + l4
        return f
    }

    static func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
    static func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
}
