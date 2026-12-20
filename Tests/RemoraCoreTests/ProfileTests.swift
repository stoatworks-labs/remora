@testable import RemoraConsoles
import RemoraCore
import XCTest

/// Console profiling (docs/ARCHITECTURE.md §13): synthetic captures shaped like protocols already
/// captured on real desks (a DM3's editor port, RCP text, a binary UDP push with meters), run
/// through the wizard's steps, must give back the rules that read them.
final class ProfileTests: XCTestCase {
    static let desk = IPv4("192.168.0.2")!
    static let editor = IPv4("192.168.0.69")!

    /// A capture being made up: a TCP conversation (or UDP datagrams) with the desk.
    struct Wire {
        var packets: [CapturedPacket] = []
        var deskSeq: [UInt16: UInt32] = [:]
        var appSeq: [UInt16: UInt32] = [:]
        let appPort: UInt16 = 53001

        mutating func open(_ port: UInt16, at t: Double) {
            appSeq[port] = 1000
            deskSeq[port] = 9000
            packets.append(.init(time: t, data: PacketBuilder.ethernet(proto: .tcp, src: ProfileTests.editor, dst: ProfileTests.desk,
                                                                     srcPort: appPort, dstPort: port, payload: [], seq: 999, syn: true)))
            packets.append(.init(time: t, data: PacketBuilder.ethernet(proto: .tcp, src: ProfileTests.desk, dst: ProfileTests.editor,
                                                                     srcPort: port, dstPort: appPort, payload: [], seq: 8999, syn: true)))
        }

        mutating func desk(_ port: UInt16, _ b: [UInt8], at t: Double) {
            let s = deskSeq[port] ?? 0
            packets.append(.init(time: t, data: PacketBuilder.ethernet(proto: .tcp, src: ProfileTests.desk, dst: ProfileTests.editor,
                                                                     srcPort: port, dstPort: appPort, payload: b, seq: s)))
            deskSeq[port] = s &+ UInt32(b.count)
        }

        mutating func app(_ port: UInt16, _ b: [UInt8], at t: Double) {
            let s = appSeq[port] ?? 0
            packets.append(.init(time: t, data: PacketBuilder.ethernet(proto: .tcp, src: ProfileTests.editor, dst: ProfileTests.desk,
                                                                     srcPort: appPort, dstPort: port, payload: b, seq: s)))
            appSeq[port] = s &+ UInt32(b.count)
        }

        mutating func udp(_ port: UInt16, _ b: [UInt8], at t: Double) {
            packets.append(.init(time: t, data: PacketBuilder.ethernet(proto: .udp, src: ProfileTests.desk, dst: ProfileTests.editor,
                                                                     srcPort: port, dstPort: appPort, payload: b)))
        }

        var sorted: [CapturedPacket] { packets.enumerated().sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }.map(\.element) }
    }

    /// The wizard's steps at fixed times: quiet 0–10 s, then one step every 2 s.
    static func recording(_ plan: ProfilePlan) -> (ProfileRecording, [String: Double]) {
        var rec = ProfileRecording(make: "Test", model: "Desk", host: desk.description, plan: plan)
        var when: [String: Double] = [:]
        var t = 0.0
        for step in plan.steps {
            switch step.action {
            case .connect: rec.records.append(StepRecord(step: step, start: -2, end: -0.5))
            case .baseline:
                rec.records.append(StepRecord(step: step, start: 0, end: 10))
                t = 10
            default:
                rec.records.append(StepRecord(step: step, start: t + 0.2, end: t + 1.8))
                when[step.id] = t + 1
                t += 2
            }
        }
        return (rec, when)
    }

    // MARK: A DM3-like editor port: MMS frames, the strip as a decimal in text

    static func eevt(_ name: String, _ arg: String, ack: Bool = false) -> [UInt8] {
        func be32(_ v: Int) -> [UInt8] { [UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
        var body: [UInt8] = [0x11] + be32(4) + (ack ? [3, 1, 0x10, 4] : [3, 1, 1, 4])
        for _ in 0..<2 { body += [0x14] + be32(1) + be32(0) }
        body += [0x31] + be32(name.utf8.count + 1) + Array(name.utf8) + [0]
        body += [0x31] + be32(arg.utf8.count + 1) + Array(arg.utf8) + [0]
        return Array("EEVT".utf8) + be32(body.count) + body
    }

    static let inBase = 0x0C03_16C9, mixBase = 0x2402_80BC

    func dm3Capture(_ plan: ProfilePlan) -> ([CapturedPacket], ProfileRecording) {
        let (rec, when) = Self.recording(plan)
        var w = Wire()
        let port: UInt16 = 50368
        w.open(port, at: -1.5)
        w.app(port, Self.eevt("RequestSelectedCH", ""), at: -1.4)
        w.desk(port, Self.eevt("ChangeSelectedCH", "CHINFO:\(Self.inBase + (4 << 20))"), at: -1.3)
        var meter: UInt8 = 0
        for i in 0..<Int(10 + Double(plan.steps.count) * 2) * 20 {
            let t = Double(i) / 20 - 1
            meter &+= 37
            w.desk(port, Array("MTRS".utf8) + [0, 0, 0, 8] + [meter, meter &+ 1, 3, 4, 5, 6, 7, meter], at: t)
            if i % 20 == 0 {
                w.desk(port, Self.eevt("KeepAlive", ""), at: t + 0.01)
                w.app(port, Self.eevt("KeepAlive", "", ack: true), at: t + 0.02)
            }
        }
        for r in rec.records {
            guard let t = when[r.step.id], let n = r.step.number else { continue }
            switch (r.step.action, r.step.strip) {
            case (.select, .input?):
                w.desk(port, Self.eevt("ChangeSelectedCH", "CHINFO:\(Self.inBase + ((n - 1) << 20))"), at: t)
                w.app(port, Self.eevt("ChangeSelectedCH", "CHINFO:\(Self.inBase + ((n - 1) << 20))", ack: true), at: t + 0.01)
            case (.select, .mix?):
                w.desk(port, Self.eevt("ChangeSelectedCH", "CHINFO:\(Self.mixBase + ((n - 1) << 20))"), at: t)
            case (.rename, _):
                w.desk(port, Self.eevt("ChangeChName", "InCh/\(n - 1)/Name=\(r.step.marker!)"), at: t)
            default: break
            }
        }
        return (w.sorted, rec)
    }

    func testAnEditorPortWithMMSFramesAndDecimalStrips() throws {
        var plan = ProfilePlan()
        plan.cue = false
        let (packets, rec) = dm3Capture(plan)
        let p = ProfileAnalyzer.analyze(packets: packets, link: .ethernet, recording: rec, remoraVersion: "test")

        let key = ChannelKey(proto: .tcp, deskPort: 50368, direction: .fromDesk)
        guard case .lengthPrefixed(let lf)? = p.framingMap[key] else { return XCTFail("framing: \(String(describing: p.framingMap[key]))") }
        XCTAssertEqual(lf.offset, 4)
        XCTAssertEqual(lf.width, 4)
        XCTAssertEqual(lf.adjust, 8)

        let input = try XCTUnwrap(p.selection.first { $0.maps.contains { $0.kind == .input } }, ProfileReport.markdown(p))
        XCTAssertEqual(input.confidence, .confirmed)
        XCTAssertEqual(input.field.encoding, .decimal)
        XCTAssertEqual(input.maps.first?.scale, 1 << 20)
        XCTAssertEqual(input.pattern.channel.direction, .fromDesk)
        XCTAssertTrue(p.selection.contains { $0.maps.contains { $0.kind == .mix } })

        // Strips the wizard never pressed read too.
        func msg(_ b: [UInt8]) -> WireMessage {
            WireMessage(time: 0, flow: FlowKey(proto: .tcp, deskPort: 50368, peer: Self.editor, peerPort: 53001), direction: .fromDesk, bytes: b)
        }
        XCTAssertEqual(p.read(msg(Self.eevt("ChangeSelectedCH", "CHINFO:\(Self.inBase + (15 << 20))"))), .selected(.input(16)))
        XCTAssertEqual(p.read(msg(Self.eevt("ChangeSelectedCH", "CHINFO:\(Self.mixBase + (5 << 20))"))), .selected(.mix(6)))
        XCTAssertNil(p.read(msg(Self.eevt("KeepAlive", ""))))

        let names = try XCTUnwrap(p.names.first, ProfileReport.markdown(p))
        XCTAssertEqual(names.field?.encoding, .decimal)
        XCTAssertEqual(p.read(msg(Self.eevt("ChangeChName", "InCh/6/Name=Kick In"))), .name(.input(7), "Kick In"))

        XCTAssertTrue(p.steps.filter { $0.step.action == .select }.allSatisfy { $0.explained != nil }, ProfileReport.markdown(p))
        XCTAssertTrue(p.flows.first?.opened ?? false)
    }

    // MARK: RCP-like text

    func testTextLines() throws {
        let plan = ProfilePlan()
        let (rec, when) = Self.recording(plan)
        var w = Wire()
        let port: UInt16 = 49280
        w.open(port, at: -1.5)
        w.app(port, Array("devinfo productname\n".utf8), at: -1.4)
        w.desk(port, Array("OK devinfo productname \"TESTDESK\"\n".utf8), at: -1.3)
        for i in 0..<60 {
            // A level that changes every half second: noise by its rate.
            w.desk(port, Array("NOTIFY set MIXER:Current/InCh/Fader/Level 4 0 \(-1000 + i * 7)\n".utf8), at: Double(i) / 2)
        }
        for r in rec.records {
            guard let t = when[r.step.id], let n = r.step.number else { continue }
            switch (r.step.action, r.step.strip) {
            case (.select, .input?):
                w.desk(port, Array("NOTIFY sscurrent_ex MIXER:Current/SelectedChannel 0 0 \(n - 1)\n".utf8), at: t)
            case (.select, .mix?):
                w.desk(port, Array("NOTIFY sscurrent_ex MIXER:Current/SelectedChannel 0 0 \(n + 287)\n".utf8), at: t)
            case (.cue, _):
                w.desk(port, Array("NOTIFY set MIXER:Current/Cue/InCh/On \(n - 1) 0 1\n".utf8), at: t)
                w.desk(port, Array("NOTIFY set MIXER:Current/Cue/InCh/On \(n - 1) 0 0\n".utf8), at: t + 0.4)
            case (.rename, _):
                w.desk(port, Array("NOTIFY set MIXER:Current/InCh/Label/Name \(n - 1) 0 \"\(r.step.marker!)\"\n".utf8), at: t)
            default: break
            }
        }
        let p = ProfileAnalyzer.analyze(packets: w.sorted, link: .ethernet, recording: rec, remoraVersion: "test")
        XCTAssertEqual(p.framingMap[ChannelKey(proto: .tcp, deskPort: port, direction: .fromDesk)], .lines)
        func msg(_ s: String) -> WireMessage {
            WireMessage(time: 0, flow: FlowKey(proto: .tcp, deskPort: port, peer: Self.editor, peerPort: 53001),
                        direction: .fromDesk, bytes: Array(s.utf8))
        }
        XCTAssertEqual(p.read(msg("NOTIFY sscurrent_ex MIXER:Current/SelectedChannel 0 0 40")), .selected(.input(41)),
                       ProfileReport.markdown(p))
        XCTAssertEqual(p.read(msg("NOTIFY sscurrent_ex MIXER:Current/SelectedChannel 0 0 290")), .selected(.mix(3)))
        XCTAssertEqual(p.read(msg("NOTIFY set MIXER:Current/Cue/InCh/On 11 0 1")), .cue(.input(12)), ProfileReport.markdown(p))
        XCTAssertEqual(p.read(msg("NOTIFY set MIXER:Current/InCh/Label/Name 8 0 \"lec 2\"")), .name(.input(9), "lec 2"),
                       ProfileReport.markdown(p))
        XCTAssertNil(p.read(msg("NOTIFY set MIXER:Current/InCh/Fader/Level 4 0 -300")))
    }

    // MARK: Binary datagrams, the strip in a byte, the kind in another

    func testBinaryDatagramsWithMeters() throws {
        var plan = ProfilePlan()
        plan.rename = false
        plan.cue = false
        let (rec, when) = Self.recording(plan)
        var w = Wire()
        let port: UInt16 = 51326
        for i in 0..<(30 * 40) {
            let v = UInt8(i % 251)
            w.udp(port, [0xF7, 0x20, v, v &+ 3, 0x00, v], at: Double(i) / 30 - 1)
        }
        for r in rec.records {
            guard let t = when[r.step.id], let n = r.step.number, r.step.action == .select else { continue }
            w.udp(port, [0xF7, 0x12, r.step.strip == .mix ? 0x04 : 0x01, UInt8(n - 1), 0x00], at: t)
        }
        let p = ProfileAnalyzer.analyze(packets: w.sorted, link: .ethernet, recording: rec, remoraVersion: "test")
        let input = try XCTUnwrap(p.selection.first { $0.maps.contains { $0.kind == .input } }, ProfileReport.markdown(p))
        XCTAssertEqual(input.field.encoding, .u8)
        XCTAssertEqual(input.field.offset, 3)
        func msg(_ b: [UInt8]) -> WireMessage {
            WireMessage(time: 0, flow: FlowKey(proto: .udp, deskPort: port, peer: Self.editor, peerPort: 53001), direction: .fromDesk, bytes: b)
        }
        XCTAssertEqual(p.read(msg([0xF7, 0x12, 0x01, 31, 0x00])), .selected(.input(32)))
        XCTAssertEqual(p.read(msg([0xF7, 0x12, 0x04, 5, 0x00])), .selected(.mix(6)))
        XCTAssertNil(p.read(msg([0xF7, 0x20, 1, 4, 0x00, 1])))
    }

    /// Seen on this Mac's loopback (2026-12-20): another app's UDP with a counter that went up by
    /// one between steps fitted "value = n + 173" when the inputs were pressed 1, 2, 3.
    func testACounterIsNotTheSelection() throws {
        var plan = ProfilePlan()
        plan.inputs = [1, 2, 3]
        plan.others = [:]
        plan.cue = false
        plan.rename = false
        let (rec, when) = Self.recording(plan)
        var w = Wire()
        for i in 0..<20 {
            // One every 2 s from the quiet step on: a step's worth of counting each step.
            w.udp(55576, [0x01, 0x02, 0x00, 0x18, 0xCE, UInt8(0xA0 + i), 0x80, 0x00], at: Double(i) * 2 + 0.5)
        }
        for r in rec.records {
            guard let t = when[r.step.id], let n = r.step.number else { continue }
            w.udp(51326, [0xF7, 0x12, 0x01, UInt8(n - 1), 0x00], at: t)
        }
        let p = ProfileAnalyzer.analyze(packets: w.sorted, link: .ethernet, recording: rec, remoraVersion: "test")
        XCTAssertEqual(p.selection.first?.pattern.channel.deskPort, 51326, ProfileReport.markdown(p))
        XCTAssertFalse(p.selection.contains { $0.pattern.channel.deskPort == 55576 })
        XCTAssertFalse(p.alternatives.contains { $0.pattern.channel.deskPort == 55576 })
    }

    // MARK: Pieces

    func testPcapRoundTrip() throws {
        let packets = [CapturedPacket(time: 1_766_000_000.25, data: [1, 2, 3]), CapturedPacket(time: 1_766_000_001.5, data: [4])]
        let (link, back) = try PcapFile.read(PcapFile.write(.null, packets))
        XCTAssertEqual(link, .null)
        XCTAssertEqual(back.map(\.data), packets.map(\.data))
        XCTAssertEqual(back[0].time, packets[0].time, accuracy: 1e-6)
        XCTAssertThrowsError(try PcapFile.read(Data([0x0A, 0x0D, 0x0D, 0x0A] + [UInt8](repeating: 0, count: 40))))
    }

    func testLoopbackPacketsDecode() {
        let eth = PacketBuilder.ethernet(proto: .udp, src: Self.desk, dst: Self.editor, srcPort: 10023, dstPort: 5000, payload: [9, 8])
        let null: [UInt8] = [2, 0, 0, 0] + eth.dropFirst(14)
        let p = IPPacket.decode(CapturedPacket(time: 0, data: null), link: .null)
        XCTAssertEqual(p?.payload, [9, 8])
        XCTAssertEqual(p?.srcPort, 10023)
    }

    func testFramersSplitAcrossPieces() {
        let f = StreamFramer(.midi)
        XCTAssertEqual(f.feed([0xF0, 0x43, 0x10], time: 1).count, 0)
        let out = f.feed([0x3E, 0xF7, 0xB0, 0x14, 0x7F, 0x15, 0x00], time: 2)
        XCTAssertEqual(out.map(\.bytes), [[0xF0, 0x43, 0x10, 0x3E, 0xF7], [0xB0, 0x14, 0x7F], [0x15, 0x00]])
        XCTAssertEqual(out.first?.time, 1)

        let l = StreamFramer(.lengthPrefixed(LengthField(offset: 4, width: 4, bigEndian: true, adjust: 8, magic: Array("EEVT".utf8))))
        let frame = Self.eevt("KeepAlive", "")
        XCTAssertEqual(l.feed([0xAA] + Array(frame.prefix(10)), time: 1).count, 0)
        XCTAssertEqual(l.feed(Array(frame.dropFirst(10)) + frame, time: 2).map(\.bytes), [frame, frame])
    }

    func testStepsAndPlans() {
        let s = ProfilePlan().steps
        XCTAssertEqual(s.first?.action, .connect)
        XCTAssertEqual(s[1].action, .baseline)
        XCTAssertEqual(s.filter { $0.action == .select && $0.strip == .input }.map(\.number), [2, 1, 3, 10])
        XCTAssertEqual(Set(s.map(\.id)).count, s.count, "step ids must be unique")
        XCTAssertEqual(Set(s.compactMap(\.marker)), ["ZQX1", "ZQX2"])
        XCTAssertTrue(ProfilePlan.quick.steps.count < s.count)
    }

    func testTheBestInterface() {
        let en = NetworkInterface(name: "en0", addresses: [IPv4("192.168.0.69")!], netmasks: [IPv4("255.255.255.0")!])
        let lo = NetworkInterface(name: "lo0", addresses: [IPv4("127.0.0.1")!], netmasks: [IPv4("255.0.0.0")!])
        let other = NetworkInterface(name: "en7", addresses: [IPv4("10.0.0.5")!], netmasks: [IPv4("255.255.0.0")!])
        XCTAssertEqual(NetworkInterface.best(for: IPv4("192.168.0.2"), in: [lo, other, en])?.name, "en0")
        XCTAssertEqual(NetworkInterface.best(for: IPv4("127.0.0.1"), in: [en, lo])?.name, "lo0")
        XCTAssertEqual(NetworkInterface.best(for: IPv4("192.168.0.69"), in: [en, lo])?.name, "lo0")
        XCTAssertEqual(NetworkInterface.best(for: IPv4("172.16.0.1"), in: [lo, other])?.name, "en7")
    }

    func testSavedFoldersAnalyseAgain() throws {
        var plan = ProfilePlan()
        plan.cue = false
        let (packets, rec) = dm3Capture(plan)
        let p = ProfileAnalyzer.analyze(packets: packets, link: .ethernet, recording: rec, remoraVersion: "test")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("remora-profile-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try ProfileFiles.write(profile: p, recording: rec, link: .ethernet, packets: packets, to: dir)
        let again = try ProfileFiles.reanalyze(dir, remoraVersion: "test")
        XCTAssertEqual(again.selection, p.selection)
        XCTAssertEqual(try ConsoleProfile.load(from: dir.appendingPathComponent(ProfileFiles.profile)).selection, p.selection)
        XCTAssertTrue(try String(contentsOf: dir.appendingPathComponent(ProfileFiles.report), encoding: .utf8).contains("## Selection"))
    }

    // MARK: The follower

    /// "Other desk, from a profile": the DM3-like profile, then the desk's own traffic with the
    /// app, played into a capture. It reads strips the wizard never pressed, and names, and it
    /// makes no connection to the desk.
    func testTheProfiledConsoleFollowsByListening() throws {
        var plan = ProfilePlan()
        plan.cue = false
        let (packets, rec) = dm3Capture(plan)
        let profile = ProfileAnalyzer.analyze(packets: packets, link: .ethernet, recording: rec, remoraVersion: "test")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("remora-follow-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try ProfileFiles.write(profile: profile, recording: rec, link: .ethernet, packets: [], to: dir)

        let platform = TestPlatform()
        let console = ProfiledConsole(host: Self.desk.description,
                                      profilePath: dir.appendingPathComponent(ProfileFiles.profile).path, platform: platform)
        var events: [ConsoleEvent] = []
        let got = expectation(description: "selected and named")
        console.onEvent = { e in
            events.append(e)
            if case .names(let n) = e, n[.input(5)] == "Kick" { got.fulfill() }
        }
        console.start()
        let deadline = Date().addingTimeInterval(2)
        while platform.captures.isEmpty && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        let capture = try XCTUnwrap(platform.captures.first)
        XCTAssertEqual(capture.interface, "en0")
        XCTAssertEqual(capture.host, Self.desk)

        var w = Wire()
        let port: UInt16 = 50368
        w.open(port, at: 100)
        w.app(port, Self.eevt("RequestSelectedCH", ""), at: 100.1)
        w.desk(port, Self.eevt("ChangeSelectedCH", "CHINFO:\(Self.inBase + (11 << 20))"), at: 100.2)
        w.desk(port, Self.eevt("ChangeSelectedCH", "CHINFO:\(Self.mixBase + (2 << 20))"), at: 100.3)
        w.desk(port, Self.eevt("ChangeChName", "InCh/4/Name=Kick"), at: 100.4)
        capture.play(w.sorted)
        wait(for: [got], timeout: 2)

        XCTAssertTrue(events.contains(.link(.live)))
        let selected: [ConsoleChannel] = events.compactMap { e -> ConsoleChannel? in
            if case .selected(let c) = e { return c }
            return nil
        }
        XCTAssertEqual(selected, [.input(12), .mix(3)])
        XCTAssertTrue(platform.streams.isEmpty && platform.udps.isEmpty, "it must not connect to the desk")
        console.stop()
    }

    func testTheProfiledConsoleSaysWhenThereIsNoProfile() {
        let console = ProfiledConsole(host: "192.168.0.2", profilePath: nil, platform: TestPlatform())
        let failed = expectation(description: "failed")
        console.onEvent = { e in if case .link(.failed(let why)) = e, why.contains("no profile") { failed.fulfill() } }
        console.start()
        wait(for: [failed], timeout: 2)
    }
}
