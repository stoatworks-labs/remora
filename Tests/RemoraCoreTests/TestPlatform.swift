import Foundation
#if canImport(RemoraApple)
@testable import RemoraApple
#endif
@testable import RemoraConsoles
@testable import RemoraCore
@testable import RemoraEngine
@testable import RemoraHosts

/// A platform that never connects: links made with it are fed by hand (`receiveForTesting`), and
/// what they would send is kept.
final class TestPlatform: Platform {
    private(set) var streams: [TestStream] = []
    private(set) var listeners: [TestListener] = []
    private(set) var udps: [TestUDP] = []
    /// The first OSC receiver it hands out (the engine's), so a test can play messages into the
    /// engine. Every later one (a host's, for its answers) is new, and kept in `oscs`.
    let osc = TestOSC()
    private(set) var oscs: [TestOSC] = []
    /// Called with each new stream as it is made, so a test's server can take it: connect on
    /// start (`connectsOnStart`) and answer what it is sent (`onSend`).
    var configureStream: ((TestStream) -> Void)?

    func tcp(host: String, port: UInt16, queue: DispatchQueue) -> TCPStream {
        let s = TestStream(host: host, port: port)
        configureStream?(s)
        streams.append(s)
        return s
    }

    func tcpListener(port: UInt16, queue: DispatchQueue) -> TCPListener {
        let l = TestListener(port: port, queue: queue)
        listeners.append(l)
        return l
    }

    func udp(host: String, port: UInt16, queue: DispatchQueue) -> UDPLink {
        let u = TestUDP(host: host, port: port, queue: queue)
        udps.append(u)
        return u
    }

    func midi(name: String) -> MIDILink? { nil }

    func oscReceiver() -> OSCReceiver {
        let r = oscs.isEmpty ? osc : TestOSC()
        oscs.append(r)
        return r
    }

    /// Every hold the engine took, with its reason.
    private(set) var awake: [TestAwake] = []

    /// Packet captures handed out (console profiling), fed by hand with `play`.
    private(set) var captures: [TestCapture] = []
    var interfaces = [NetworkInterface(name: "en0", addresses: [IPv4("192.168.0.69")!], netmasks: [IPv4("255.255.255.0")!])]

    func networkInterfaces() -> [NetworkInterface] { interfaces }

    func packetCapture(interface: String, host: IPv4, queue: DispatchQueue) throws -> PacketCapture {
        let c = TestCapture(interface: interface, host: host, queue: queue)
        captures.append(c)
        return c
    }

    func stayAwake(reason: String) -> AwakeHold? {
        let h = TestAwake(reason: reason)
        awake.append(h)
        return h
    }
}

/// A `Platform.stayAwake` hold that says whether it has ended.
final class TestAwake: AwakeHold {
    let reason: String
    private(set) var ended = false
    init(reason: String) { self.reason = reason }
    func end() { ended = true }
}

/// A UDP link that keeps what it would send, and takes datagrams by hand (`receive`).
final class TestUDP: UDPLink {
    let host: String
    let port: UInt16
    let queue: DispatchQueue
    var state: StreamState = .stopped
    var onState: ((StreamState) -> Void)?
    var onDatagram: (([UInt8]) -> Void)?
    private(set) var sent: [[UInt8]] = []

    init(host: String, port: UInt16, queue: DispatchQueue) {
        self.host = host
        self.port = port
        self.queue = queue
    }

    /// Ready at once, as a UDP socket is.
    func start() {
        state = .connected
        onState?(.connected)
    }
    func stop() { state = .stopped }
    func send(_ bytes: [UInt8]) { sent.append(bytes) }
    /// A datagram from the desk, on the link's queue.
    func receive(_ bytes: [UInt8]) { queue.sync { onDatagram?(bytes) } }
}

final class TestStream: TCPStream {
    let host: String
    let port: UInt16
    var state: StreamState = .stopped
    var onState: ((StreamState) -> Void)?
    var onData: (([UInt8]) -> Void)?
    private(set) var sent: [[UInt8]] = []
    /// Connects as soon as it is started, as a stream to a server that is there does.
    var connectsOnStart = false
    /// What is sent, as it is sent: a test's server answers with `receive`.
    var onSend: (([UInt8]) -> Void)?
    private(set) var started = false
    private(set) var stopped = false

    init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    func start() {
        started = true
        guard connectsOnStart else { return }
        state = .connected
        onState?(.connected)
    }
    func stop() { stopped = true }
    func reconnect(after delay: TimeInterval, reason: String) {}
    func send(_ bytes: [UInt8]) {
        sent.append(bytes)
        onSend?(bytes)
    }
    /// Bytes from the server.
    func receive(_ bytes: [UInt8]) { onData?(bytes) }
    /// The server closes, as `TCPLink` reports it.
    func closeFromServer() {
        state = .failed(StreamState.closedByPeer)
        onState?(state)
    }
    /// Nothing listening: refused before it connected, as `TCPLink` reports it.
    func refuse() {
        state = .failed("connection refused")
        onState?(state)
    }
}

final class TestOSC: OSCReceiver {
    var onMessage: ((OSC.Message) -> Void)?
    /// The port it was started on, nil while stopped.
    private(set) var port: UInt16?
    /// What `start` does: listen, or throw as a port in use would.
    var failure: Error?
    func start(port: UInt16) throws {
        if let failure { throw failure }
        self.port = port
    }
    func stop() { port = nil }
}

/// A listener a test dials by hand (`dial`). It listens as soon as it is started.
final class TestListener: TCPListener {
    let port: UInt16
    let queue: DispatchQueue
    var onState: ((ListenerState) -> Void)?
    var onConnection: ((TCPConnection) -> Void)?
    var state: ListenerState = .stopped {
        didSet { if state != oldValue { onState?(state) } }
    }
    /// What `start` does: listen, or fail as a port in use would.
    var failure: String?

    init(port: UInt16, queue: DispatchQueue) {
        self.port = port
        self.queue = queue
    }

    func start() { state = failure.map { .failed($0) } ?? .listening(port) }
    func stop() { state = .stopped }

    /// A peer connects; what it does next goes through the connection, on the listener's queue.
    func dial(from peer: String = "127.0.0.1:50100") -> TestConnection {
        let c = TestConnection(peer: peer, queue: queue)
        queue.sync { onConnection?(c) }
        return c
    }
}

/// The far end of a `TestListener`'s connection: what the near end sent, and the peer's moves.
final class TestConnection: TCPConnection {
    let peer: String
    let queue: DispatchQueue
    var onData: (([UInt8]) -> Void)?
    var onClose: ((String?) -> Void)?
    private(set) var started = false
    private(set) var closed = false
    /// Every send, and a close's bytes, in order. Read on the queue (`frames` does).
    private(set) var sent: [[UInt8]] = []

    init(peer: String, queue: DispatchQueue) {
        self.peer = peer
        self.queue = queue
    }

    /// Each send and a close's bytes as they go, on the queue: the far end's ears.
    var onSend: (([UInt8]) -> Void)?

    func start() { started = true }
    func send(_ bytes: [UInt8]) {
        guard !closed else { return }
        sent.append(bytes)
        onSend?(bytes)
    }
    func close(after bytes: [UInt8]) {
        guard !closed else { return }
        if !bytes.isEmpty {
            sent.append(bytes)
            onSend?(bytes)
        }
        closed = true
    }

    /// The peer sends these bytes.
    func receive(_ bytes: [UInt8]) { queue.sync { onData?(bytes) } }

    /// The peer hangs up: nil for a clean close, or why the network ended it.
    func hangUp(_ why: String? = nil) { queue.sync { onClose?(why) } }

    /// Every frame sent so far.
    var frames: [ProLinkWire.Frame] {
        queue.sync {
            var p = ProLinkWire.Parser()
            return (try? p.feed(sent.flatMap { $0 })) ?? []
        }
    }

    /// The OSC messages among them.
    var messages: [ProLinkOSC.Message] {
        frames.compactMap { f in
            if case .osc(let b) = f { return ProLinkOSC.decode(b) } else { return nil }
        }
    }

    var isClosed: Bool { queue.sync { closed } }
}

/// A capture that hands on the packets a test plays into it, on its queue.
final class TestCapture: PacketCapture {
    let interface: String
    let host: IPv4
    let queue: DispatchQueue
    var linkType: LinkType = .ethernet
    var onPacket: ((CapturedPacket) -> Void)?
    var onFailure: ((String) -> Void)?
    private(set) var running = false

    init(interface: String, host: IPv4, queue: DispatchQueue) {
        self.interface = interface
        self.host = host
        self.queue = queue
    }

    func start() throws { running = true }
    func stop() { running = false }

    func play(_ packets: [CapturedPacket]) {
        queue.async { for p in packets { self.onPacket?(p) } }
    }
}
