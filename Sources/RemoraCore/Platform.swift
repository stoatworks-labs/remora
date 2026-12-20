import Foundation

/// What the engine and the modules need from the operating system. The core, the consoles and the
/// hosts reach the OS only through these, so they build anywhere Foundation does; RemoraApple's
/// `ApplePlatform` is macOS's.
public protocol Platform: AnyObject {
    /// A TCP connection to `host` that keeps reconnecting until stopped. Everything runs on `queue`.
    func tcp(host: String, port: UInt16, queue: DispatchQueue) -> TCPStream
    /// A TCP listener on `port` (0: any free port) that keeps trying to listen until stopped, for a
    /// host that dials Remora (SuperRack's ProLink). Everything runs on `queue`.
    func tcpListener(port: UInt16, queue: DispatchQueue) -> TCPListener
    /// Datagrams to `host` and `port`, and the ones that come back from there, for a desk that
    /// answers OSC over UDP (X32, Wing). Keeps trying until stopped. Everything runs on `queue`.
    func udp(host: String, port: UInt16, queue: DispatchQueue) -> UDPLink
    /// Remora's MIDI: a port other apps listen to, and an input that hears every other source. On
    /// macOS Remora makes the port (a virtual source); on Windows it opens the loopback port the
    /// user made under that name (docs/ARCHITECTURE.md §8). Nil if there is none.
    func midi(name: String) -> MIDILink?
    /// Why `midi(name:)` made no port, for the log ("no MIDI output named …"); nil where it makes
    /// one, or the system says nothing more than that it failed.
    var midiUnavailable: String? { get }
    /// An OSC listener on UDP, not yet listening.
    func oscReceiver() -> OSCReceiver
    /// Keeps the computer awake and Remora's timers unthrottled while the engine runs: a
    /// `ProcessInfo` activity on macOS, `SetThreadExecutionState` and no power throttling on
    /// Windows. Nil where the platform has nothing to hold. Make it and end it on one thread (the
    /// engine's, the main thread): Windows ties the state to the thread that set it.
    func stayAwake(reason: String) -> AwakeHold?
    /// The network interfaces with an IPv4 address, for console profiling to pick the one that
    /// reaches the desk. Empty where the platform can't say.
    func networkInterfaces() -> [NetworkInterface]
    /// Captures, without sending anything, every packet on `interface` to or from `host`, for
    /// console profiling (docs/ARCHITECTURE.md §13): libpcap on macOS, which needs read access to
    /// /dev/bpf* (Wireshark's ChmodBPF gives it). Throws `CaptureUnavailable` where the platform
    /// can't, or the system refuses.
    func packetCapture(interface: String, host: IPv4, queue: DispatchQueue) throws -> PacketCapture
}

extension Platform {
    public var midiUnavailable: String? { nil }
    public func stayAwake(reason: String) -> AwakeHold? { nil }
    public func networkInterfaces() -> [NetworkInterface] { [] }
    public func packetCapture(interface: String, host: IPv4, queue: DispatchQueue) throws -> PacketCapture {
        throw CaptureUnavailable(why: "capturing packets isn't built for this system yet: capture with Wireshark and open the .pcap instead")
    }
}

/// Why packets can't be captured: "no permission to capture on en0 …".
public struct CaptureUnavailable: Error, CustomStringConvertible {
    public var why: String
    public init(why: String) { self.why = why }
    public var description: String { why }
}

/// A network interface and its IPv4 addresses.
public struct NetworkInterface: Hashable, Identifiable {
    public var name: String
    public var addresses: [IPv4]
    public var netmasks: [IPv4]
    public var id: String { name }

    public init(name: String, addresses: [IPv4], netmasks: [IPv4]) {
        self.name = name
        self.addresses = addresses
        self.netmasks = netmasks
    }

    /// Whether `host` is on one of the interface's subnets.
    public func reaches(_ host: IPv4) -> Bool {
        zip(addresses, netmasks).contains { a, m in a.value & m.value == host.value & m.value }
    }

    public var label: String {
        addresses.isEmpty ? name : "\(name) (\(addresses.map(\.description).joined(separator: ", ")))"
    }

    /// The interface for `host`: the one whose subnet has it, else the loopback for this computer's
    /// own addresses, else the first Ethernet or Wi-Fi interface (en…), else any but the loopback.
    public static func best(for host: IPv4?, in all: [NetworkInterface]) -> NetworkInterface? {
        if let host {
            if host.value >> 24 == 127 || all.contains(where: { $0.addresses.contains(host) }) {
                if let lo = all.first(where: { $0.addresses.contains { $0.value >> 24 == 127 } }) { return lo }
            }
            if let i = all.first(where: { $0.reaches(host) }) { return i }
        }
        let real = all.filter { !$0.addresses.contains { $0.value >> 24 == 127 } }
        return real.first { $0.name.hasPrefix("en") } ?? real.first ?? all.first
    }
}

/// Packets as they are captured, until stopped. Sends nothing.
public protocol PacketCapture: AnyObject {
    var linkType: LinkType { get }
    /// Called on the capture's queue.
    var onPacket: ((CapturedPacket) -> Void)? { get set }
    /// The capture failed after starting (the interface went away). Called on the queue.
    var onFailure: ((String) -> Void)? { get set }
    func start() throws
    func stop()
}

/// What `Platform.stayAwake` holds, until `end()`.
public protocol AwakeHold: AnyObject {
    func end()
}

public enum StreamState: Equatable {
    case stopped
    case connecting
    case connected
    case failed(String)

    /// What a stream fails with when the other end closes it. It is worded for a desk, so a host
    /// module says it in its own words.
    public static let closedByPeer = "closed by the desk"
}

/// A TCP connection that keeps reconnecting until stopped.
public protocol TCPStream: AnyObject {
    var state: StreamState { get }
    var onState: ((StreamState) -> Void)? { get set }
    var onData: (([UInt8]) -> Void)? { get set }
    /// Call on the stream's queue.
    func start()
    /// Call on the stream's queue.
    func stop()
    /// Drops the connection and tries again after `delay`. Call on the stream's queue.
    func reconnect(after delay: TimeInterval, reason: String)
    func send(_ bytes: [UInt8])
}

extension TCPStream {
    /// Drops the connection and tries again in two seconds. Call on the stream's queue.
    public func reconnect(reason: String) { reconnect(after: 2, reason: reason) }
}

public enum ListenerState: Equatable {
    case stopped
    /// Listening on this port: the one asked for, or the one picked for 0.
    case listening(UInt16)
    /// Not listening, and trying again every two seconds: "TCP 50002 is in use by another program".
    case failed(String)
}

/// Takes TCP connections on one port, and keeps trying to listen until stopped.
public protocol TCPListener: AnyObject {
    var state: ListenerState { get }
    var onState: ((ListenerState) -> Void)? { get set }
    /// A peer connected. The handler owns the connection: it starts it, or closes it.
    var onConnection: ((TCPConnection) -> Void)? { get set }
    /// Call on the listener's queue.
    func start()
    /// Stops listening. Connections already handed over stay as they are. Call on the queue.
    func stop()
}

/// One connection a `TCPListener` took. Everything runs on the listener's queue.
public protocol TCPConnection: AnyObject {
    /// Where it came from, for logs: "169.254.136.158:52116".
    var peer: String { get }
    var onData: (([UInt8]) -> Void)? { get set }
    /// Called once when the peer or the network ends it: nil when the peer closed it, else why.
    /// Not called for a `close`.
    var onClose: ((String?) -> Void)? { get set }
    func start()
    func send(_ bytes: [UInt8])
    /// Sends `bytes`, if any, then closes.
    func close(after bytes: [UInt8])
}

/// Datagrams to one host and port, and the ones it sends back. UDP has no connection, so
/// `connected` only means the socket is ready: whether anything answers is the module's to judge.
public protocol UDPLink: AnyObject {
    var state: StreamState { get }
    var onState: ((StreamState) -> Void)? { get set }
    var onDatagram: (([UInt8]) -> Void)? { get set }
    /// Call on the link's queue.
    func start()
    /// Call on the link's queue.
    func stop()
    func send(_ bytes: [UInt8])
}

/// Where control changes go. The app's is a CoreMIDI virtual source; tests use a recorder.
public protocol CCSink: AnyObject {
    /// `channel` is 1–16.
    func sendCC(channel: Int, number: Int, value: Int)
    /// `channel` is 1–16, `program` 0–127: what MainStage selects a patch by.
    func sendProgramChange(channel: Int, program: Int)
}

/// Remora's MIDI port: CCs out to the host, and every MIDI event heard from other sources in.
public protocol MIDILink: CCSink {
    var name: String { get }
    /// Called on CoreMIDI's thread (or the platform's equivalent).
    var onEvent: ((MIDIEvent) -> Void)? { get set }
}

/// A MIDI 1.0 channel message from any source, for learning and running console/MIDI controls.
public struct MIDIEvent: Equatable {
    public enum Kind: String, Codable { case cc, note }
    public var source: String
    public var kind: Kind
    /// 1–16.
    public var channel: Int
    public var number: Int
    public var value: Int

    public init(source: String, kind: Kind, channel: Int, number: Int, value: Int) {
        self.source = source
        self.kind = kind
        self.channel = channel
        self.number = number
        self.value = value
    }
}

/// Listens for OSC over UDP.
public protocol OSCReceiver: AnyObject {
    /// Called on the receiver's own queue.
    var onMessage: ((OSC.Message) -> Void)? { get set }
    func start(port: UInt16) throws
    func stop()
}

/// A sink that drops everything: SuperRack's driver when there is no MIDI port.
public final class NullSink: CCSink {
    public init() {}
    public func sendCC(channel: Int, number: Int, value: Int) {}
    public func sendProgramChange(channel: Int, program: Int) {}
}
