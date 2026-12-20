import Foundation
import RemoraCore

/// A desk Remora has no module for, followed by a profile the profiling wizard made
/// (docs/ARCHITECTURE.md §13). It sends the desk nothing at all: it captures the desk's own
/// conversation with the maker's app (which must stay connected) and reads the selection, cue
/// and names out of it with the profile's rules.
public final class ProfiledConsole: ConsoleModule {
    public var onEvent: ((ConsoleEvent) -> Void)?

    private let host: String
    private let profilePath: String?
    private let platform: Platform
    private let queue = DispatchQueue(label: "remora.console.profile")
    private var capture: PacketCapture?
    private var profile: ConsoleProfile?
    private var demux: DeskDemux?
    private var names: [ConsoleChannel: String] = [:]
    private var selected: ConsoleChannel?
    private var lastFromDesk: Double?
    private var live = false
    private var watchdog: DispatchSourceTimer?
    private var retry: DispatchWorkItem?

    /// How long the desk may say nothing before the link counts as down (the maker's app quit).
    static let quietLimit = 10.0

    public init(host: String, profilePath: String?, platform: Platform) {
        self.host = host
        self.profilePath = profilePath
        self.platform = platform
    }

    public func start() {
        queue.async { self.open() }
    }

    public func stop() {
        queue.async {
            self.retry?.cancel()
            self.watchdog?.cancel()
            self.watchdog = nil
            self.capture?.stop()
            self.capture = nil
        }
    }

    private func emit(_ e: ConsoleEvent) { onEvent?(e) }

    private func open() {
        guard let path = profilePath, !path.isEmpty else {
            emit(.link(.failed("no profile chosen: make one with Profile a Console…, or choose one")))
            return
        }
        let p: ConsoleProfile
        do { p = try ConsoleProfile.load(from: URL(fileURLWithPath: path)) } catch {
            emit(.link(.failed("can't read the profile at \(path): \(error.localizedDescription)")))
            return
        }
        profile = p
        guard let ip = IPv4(host.isEmpty ? p.host : host) else {
            emit(.link(.failed("the console's address must be an IPv4 address to capture it")))
            return
        }
        guard let iface = NetworkInterface.best(for: ip, in: platform.networkInterfaces())?.name else {
            emit(.link(.failed("no network interface reaches \(ip)")))
            return
        }
        emit(.model(p.title.isEmpty ? "profiled desk" : p.title))
        if !p.follows { Log.line("profile \(p.title): no selection or cue rule, so only names can be read") }
        demux = DeskDemux(desk: ip, framings: p.framingMap)
        emit(.link(.connecting))
        do {
            let c = try platform.packetCapture(interface: iface, host: ip, queue: queue)
            c.onPacket = { [weak self] pk in self?.take(pk, link: c.linkType) }
            c.onFailure = { [weak self] why in self?.failed(why) }
            try c.start()
            capture = c
            Log.line("profile \(p.title): listening for \(ip) on \(iface); sending nothing")
            emit(.link(.waitingForDesk))
            startWatchdog()
        } catch {
            failed("\(error)")
        }
    }

    private func failed(_ why: String) {
        capture?.stop()
        capture = nil
        live = false
        emit(.link(.failed(why)))
        let w = DispatchWorkItem { [weak self] in self?.open() }
        retry = w
        queue.asyncAfter(deadline: .now() + 5, execute: w)
    }

    private func startWatchdog() {
        watchdog?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in
            guard let self, self.live, let last = self.lastFromDesk else { return }
            if Date().timeIntervalSince1970 - last > Self.quietLimit {
                self.live = false
                self.emit(.link(.waitingForDesk))
                Log.line("profile: the desk has said nothing for \(Int(Self.quietLimit)) s: is the maker's app still connected?")
            }
        }
        t.resume()
        watchdog = t
    }

    private func take(_ pk: CapturedPacket, link: LinkType) {
        guard let p = profile, let d = demux, let ip = IPPacket.decode(pk, link: link) else { return }
        for m in d.feed(ip) {
            if m.direction == .fromDesk {
                lastFromDesk = m.time
                if !live {
                    live = true
                    emit(.link(.live))
                    emit(.namesLink(!p.names.isEmpty))
                }
            }
            switch p.read(m) {
            case .selected(let ch)?:
                if ch != selected { selected = ch; emit(.selected(ch)) }
            case .cue(let ch)?:
                // As on a DM7: with no selection rule, the channel last put on cue is followed.
                if p.selection.isEmpty, ch != selected { selected = ch; emit(.selected(ch)) }
            case .name(let ch, let n)?:
                if names[ch] != n { names[ch] = n; emit(.names(names)) }
            case nil:
                break
            }
        }
    }
}
