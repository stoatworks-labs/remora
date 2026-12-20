import Foundation

/// One run of the console profiling wizard: captures the desk's traffic while the user works
/// through the steps, then analyses it. Sends nothing to the desk, ever: it only listens.
///
/// The app's wizard and `Remora --profile` both drive it. Call everything on one thread (the main
/// thread in the app); `onChange` comes back on that thread's queue.
public final class ProfileSession {
    public let recordingTemplate: ProfileRecording
    public let steps: [ProfileStep]
    public let interface: String
    public let desk: IPv4

    public private(set) var index = 0
    public private(set) var records: [StepRecord] = []
    /// When the current step began; nil before `start()` and after the last.
    public private(set) var stepStart: Double?
    public private(set) var failure: String?
    public var onChange: (() -> Void)?

    private let platform: Platform
    private let queue = DispatchQueue(label: "remora.profile.capture")
    private let callbackQueue: DispatchQueue
    private var capture: PacketCapture?
    private let lock = NSLock()
    private var packets: [CapturedPacket] = []
    private var linkType: LinkType = .ethernet
    private var packetsFromDesk = 0
    private var lastFromDesk: Double?
    private var notify: DispatchWorkItem?
    private lazy var sides = DeskDemux(desk: desk)
    private var autoEnd: DispatchWorkItem?
    /// Keeps the capture bounded: a desk sending meters for an hour would fill memory.
    public static let maxPackets = 2_000_000

    public init(make: String, model: String, host: IPv4, interface: String, plan: ProfilePlan, platform: Platform,
                callbackQueue: DispatchQueue = .main) {
        recordingTemplate = ProfileRecording(make: make, model: model, host: host.description, interface: interface, plan: plan)
        steps = plan.steps
        self.interface = interface
        self.desk = host
        self.platform = platform
        self.callbackQueue = callbackQueue
    }

    // MARK: Capture

    /// Starts capturing, and the first step.
    public func start() throws {
        let c = try platform.packetCapture(interface: interface, host: desk, queue: queue)
        linkType = c.linkType
        c.onPacket = { [weak self] p in self?.take(p) }
        c.onFailure = { [weak self] why in
            self?.callbackQueue.async {
                self?.failure = why
                self?.onChange?()
            }
        }
        try c.start()
        capture = c
        Log.line("profiling: capturing \(desk) on \(interface) (link type \(c.linkType.rawValue)); sending nothing")
        begin()
    }

    private func take(_ p: CapturedPacket) {
        guard let ip = IPPacket.decode(p, link: linkType), let (_, dir) = sides.classify(ip) else { return }
        let fromDesk = dir == .fromDesk
        lock.lock()
        if packets.count < Self.maxPackets { packets.append(p) }
        if fromDesk {
            packetsFromDesk += 1
            lastFromDesk = p.time
        }
        lock.unlock()
        scheduleNotify()
    }

    /// At most ten updates a second, however busy the desk.
    private func scheduleNotify() {
        lock.lock()
        let pending = notify != nil
        lock.unlock()
        guard !pending else { return }
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.notify = nil
            self.lock.unlock()
            self.onChange?()
        }
        lock.lock()
        notify = w
        lock.unlock()
        callbackQueue.asyncAfter(deadline: .now() + 0.1, execute: w)
    }

    public func stop() {
        autoEnd?.cancel()
        capture?.stop()
        capture = nil
    }

    /// What has been captured so far: packets to or from the desk, and those from it.
    public var counts: (packets: Int, fromDesk: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (packets.count, packetsFromDesk)
    }

    /// Seconds since the desk last sent anything; nil if it never has.
    public var sinceDeskSpoke: Double? {
        lock.lock()
        defer { lock.unlock() }
        return lastFromDesk.map { Date().timeIntervalSince1970 - $0 }
    }

    /// Packets since the current step began, to show the user that their press was seen.
    public var packetsThisStep: Int {
        guard let s = stepStart else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        var n = 0
        for p in packets.reversed() {
            if p.time < s { break }
            n += 1
        }
        return n
    }

    // MARK: Steps

    public var current: ProfileStep? { index < steps.count ? steps[index] : nil }
    public var finished: Bool { index >= steps.count }

    private func begin() {
        autoEnd?.cancel()
        autoEnd = nil
        guard let step = current else { stepStart = nil; onChange?(); return }
        stepStart = Date().timeIntervalSince1970
        if let secs = step.seconds {
            let w = DispatchWorkItem { [weak self] in self?.done() }
            autoEnd = w
            callbackQueue.asyncAfter(deadline: .now() + secs, execute: w)
        }
        onChange?()
    }

    /// Shows step `index` as if the wizard had got there, capturing nothing: for the screenshots.
    public func showForScreenshot(step index: Int, packets: [CapturedPacket] = [], fromDesk: Int = 0) {
        self.index = min(index, steps.count)
        stepStart = Date().timeIntervalSince1970 - 3
        lock.lock()
        self.packets = packets
        packetsFromDesk = fromDesk
        lastFromDesk = Date().timeIntervalSince1970
        lock.unlock()
    }

    /// The user did what the step asked.
    public func done() { end(skipped: false) }

    /// The desk can't do it (no cue key, no matrix).
    public func skip() { end(skipped: true) }

    /// Do the current step again: its time so far is forgotten.
    public func redo() { begin() }

    /// Back to the step before, forgetting it.
    public func back() {
        guard index > 0 else { return }
        index -= 1
        records.removeAll { $0.step == steps[index] }
        begin()
    }

    private func end(skipped: Bool) {
        guard let step = current, let s = stepStart else { return }
        records.removeAll { $0.step == step }
        records.append(StepRecord(step: step, start: s, end: Date().timeIntervalSince1970, skipped: skipped))
        Log.line("profiling: \(skipped ? "skipped" : "done"): \(step.instruction)")
        index += 1
        begin()
    }

    /// Ends the steps where they are: the rest count as skipped.
    public func finishEarly() {
        if let s = stepStart, let step = current {
            records.append(StepRecord(step: step, start: s, end: Date().timeIntervalSince1970, skipped: true))
        }
        index = steps.count
        begin()
    }

    // MARK: Results

    public var recording: ProfileRecording {
        var r = recordingTemplate
        r.records = records
        return r
    }

    public var capturedPackets: (LinkType, [CapturedPacket]) {
        lock.lock()
        defer { lock.unlock() }
        return (linkType, packets)
    }

    public func analyze(remoraVersion: String) -> ConsoleProfile {
        let (link, p) = capturedPackets
        return ProfileAnalyzer.analyze(packets: p, link: link, recording: recording, remoraVersion: remoraVersion)
    }

    /// Writes the run to `dir`: capture.pcap, steps.json, profile.json and report.md. Returns the
    /// files written.
    @discardableResult
    public func save(_ profile: ConsoleProfile, to dir: URL) throws -> [URL] {
        let (link, p) = capturedPackets
        return try ProfileFiles.write(profile: profile, recording: recording, link: link, packets: p, to: dir)
    }
}

/// A profile's folder: what the wizard saves, and what `Remora --profile-analyze` reads back.
public enum ProfileFiles {
    public static let capture = "capture.pcap"
    public static let steps = "steps.json"
    public static let profile = "profile.json"
    public static let report = "report.md"

    @discardableResult
    public static func write(profile: ConsoleProfile, recording: ProfileRecording, link: LinkType,
                             packets: [CapturedPacket], to dir: URL) throws -> [URL] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let files: [(String, Data)] = [
            (capture, PcapFile.write(link, packets)),
            (steps, recording.json()),
            (Self.profile, profile.json()),
            (report, Data(ProfileReport.markdown(profile).utf8)),
        ]
        var out: [URL] = []
        for (name, data) in files {
            let u = dir.appendingPathComponent(name)
            try data.write(to: u, options: .atomic)
            out.append(u)
        }
        return out
    }

    /// Reads a folder's capture and steps and analyses them again (after Remora learns more, or
    /// with a capture made in Wireshark and a steps.json written by hand).
    public static func reanalyze(_ dir: URL, capturePath: String? = nil, remoraVersion: String) throws -> ConsoleProfile {
        let rec = try JSONDecoder().decode(ProfileRecording.self, from: Data(contentsOf: dir.appendingPathComponent(steps)))
        let pcap = capturePath.map(URL.init(fileURLWithPath:)) ?? dir.appendingPathComponent(capture)
        let (link, packets) = try PcapFile.read(Data(contentsOf: pcap))
        return ProfileAnalyzer.analyze(packets: packets, link: link, recording: rec, remoraVersion: remoraVersion)
    }

    /// A folder name for a run: "Yamaha DM3 2026-12-20 1432".
    public static func folderName(make: String, model: String, date: Date = Date()) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HHmm"
        let who = [make, model].map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
        let safe = String(who.map { "/\\:*?\"<>|".contains($0) ? "-" : $0 })
        return (safe.isEmpty ? "Console" : safe) + " " + f.string(from: date)
    }

    /// Where profiles go by default: ~/Library/Application Support/Remora/Profiles.
    public static var folder: URL { Places.settingsFolder.appendingPathComponent("Profiles", isDirectory: true) }
}
