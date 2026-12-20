import CPcap
import Darwin
import Foundation
import RemoraCore

/// Console profiling's live capture on macOS (docs/ARCHITECTURE.md §13): libpcap on one interface,
/// filtered in the kernel to one host. It only reads: nothing is ever injected. Opening /dev/bpf*
/// needs the access_bpf group, which Wireshark's ChmodBPF sets up.
final class PcapCapture: PacketCapture {
    let linkType: LinkType
    var onPacket: ((CapturedPacket) -> Void)?
    var onFailure: ((String) -> Void)?

    private let handle: OpaquePointer
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var running = false
    private var stopped = false

    init(interface: String, host: IPv4, queue: DispatchQueue) throws {
        self.queue = queue
        var err = [CChar](repeating: 0, count: Int(PCAP_ERRBUF_SIZE))
        guard let h = pcap_create(interface, &err) else {
            throw CaptureUnavailable(why: "can't capture on \(interface): \(String(cString: err))")
        }
        pcap_set_snaplen(h, 262_144)
        pcap_set_promisc(h, 0)
        pcap_set_timeout(h, 100)
        pcap_set_immediate_mode(h, 1)
        pcap_set_buffer_size(h, 8 << 20)
        let r = pcap_activate(h)
        if r < 0 {
            let why = String(cString: pcap_geterr(h))
            pcap_close(h)
            if r == PCAP_ERROR_PERM_DENIED || why.contains("Permission denied") {
                throw CaptureUnavailable(why: "no permission to capture on \(interface). Install Wireshark's ChmodBPF (it comes with Wireshark), or add yourself to the access_bpf group, then try again. (\(why))")
            }
            throw CaptureUnavailable(why: "can't capture on \(interface): \(why)")
        }
        switch pcap_datalink(h) {
        case DLT_NULL: linkType = .null
        case DLT_EN10MB: linkType = .ethernet
        case DLT_RAW, 101: linkType = .raw
        case 108: linkType = .loop
        case let other:
            pcap_close(h)
            throw CaptureUnavailable(why: "\(interface)'s link type (\(other)) isn't one Remora reads")
        }
        var prog = bpf_program()
        if pcap_compile(h, &prog, "host \(host)", 1, PCAP_NETMASK_UNKNOWN) == 0 {
            pcap_setfilter(h, &prog)
            pcap_freecode(&prog)
        }
        handle = h
    }

    func start() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !running, !stopped else { return }
        running = true
        let me = Unmanaged.passRetained(self)
        let t = Thread {
            let h = me.takeUnretainedValue().handle
            while true {
                let n = pcap_dispatch(h, -1, { user, header, bytes in
                    guard let user, let header, let bytes else { return }
                    let c = Unmanaged<PcapCapture>.fromOpaque(UnsafeRawPointer(user)).takeUnretainedValue()
                    let hd = header.pointee
                    let p = CapturedPacket(time: Double(hd.ts.tv_sec) + Double(hd.ts.tv_usec) / 1e6,
                                           data: Array(UnsafeBufferPointer(start: bytes, count: Int(hd.caplen))))
                    c.queue.async { c.onPacket?(p) }
                }, UnsafeMutableRawPointer(me.toOpaque()).assumingMemoryBound(to: u_char.self))
                let c = me.takeUnretainedValue()
                c.lock.lock()
                let go = c.running
                c.lock.unlock()
                if !go || n == PCAP_ERROR_BREAK { break }
                if n == PCAP_ERROR {
                    let why = String(cString: pcap_geterr(h))
                    c.queue.async { c.onFailure?("capture stopped: \(why)") }
                    break
                }
            }
            pcap_close(h)
            me.release()
        }
        t.name = "remora.pcap"
        t.qualityOfService = .userInitiated
        t.start()
    }

    func stop() {
        lock.lock()
        let wasRunning = running
        running = false
        stopped = true
        lock.unlock()
        if wasRunning { pcap_breakloop(handle) } else { pcap_close(handle) }
    }
}

extension ApplePlatform {
    public func packetCapture(interface: String, host: IPv4, queue: DispatchQueue) throws -> PacketCapture {
        try PcapCapture(interface: interface, host: host, queue: queue)
    }

    public func networkInterfaces() -> [NetworkInterface] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var byName: [String: NetworkInterface] = [:]
        var order: [String] = []
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let a = p.pointee
            guard let addr = a.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  a.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let name = String(cString: a.ifa_name)
            func v4(_ s: UnsafeMutablePointer<sockaddr>?) -> IPv4? {
                guard let s else { return nil }
                return s.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { IPv4(UInt32(bigEndian: $0.pointee.sin_addr.s_addr)) }
            }
            guard let ip = v4(addr) else { continue }
            if byName[name] == nil { order.append(name); byName[name] = NetworkInterface(name: name, addresses: [], netmasks: []) }
            byName[name]!.addresses.append(ip)
            byName[name]!.netmasks.append(v4(a.ifa_netmask) ?? IPv4(0xFFFF_FFFF))
        }
        return order.compactMap { byName[$0] }
    }
}
