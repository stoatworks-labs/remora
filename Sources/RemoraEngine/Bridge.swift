import Foundation
import RemoraConsoles
import RemoraCore
import RemoraHosts

/// The engine. It ties a console module to a plug-in host module: the desk's selection shows that
/// channel's rack, learned console and MIDI controls drive the host, and OSC lets Companion do
/// both. It knows no protocol: the modules do. Main thread only; modules report on their own
/// queues and their events hop here.
public final class Bridge {
    public struct Status: Equatable {
        public var console: ConsoleState = .stopped
        public var namesConnected = false
        public var model: String?
        public var selected: YamahaChannel?
        public var selectedName: String?
        /// The rack the selection maps to, if any.
        public var mappedRack: Rack?
        /// How it was found.
        public var mappedBy: MappingSource?
        /// Where the host is and how Remora knows it, nil when it doesn't.
        public var position: RackPosition?
        public var racks: [Rack] = []
        public var sessionError: String?
        public var midiReady = false
        public var learning: UUID?
        public var namedChannels = 0
        public var pluginWindows = PluginWindowStatus()
        /// The host module's own link to the host, for one that has one (SuperRack over ProLink).
        public var hostLink: HostLink?
        /// Showing a rack on this host loads it, which changes the sound, and the user hasn't
        /// ticked that they understand: nothing goes to the host.
        public var hostGated = false
    }

    public private(set) var settings: Settings
    public private(set) var status = Status() {
        didSet {
            guard status != oldValue else { return }
            onStatus?(status)
            sendState(full: false)
        }
    }
    public var onStatus: ((Status) -> Void)?
    /// Called when a control learns a source or widens its range: save the settings.
    public var onSettingsChanged: ((Settings) -> Void)?

    public private(set) var names: [YamahaChannel: String] = [:]
    /// Each channel's own ports as the desk patches them, while routing is on.
    public private(set) var routes: [ConsoleChannel: [AudioPort]] = [:]
    /// Every link routing knows: the imported Dante preset and the declared runs.
    public private(set) var graph = PatchGraph([])

    public let registry: ModuleRegistry
    private let platform: Platform
    private var console: ConsoleModule?
    private var host: HostModule?
    /// The host module's description; nil when settings name a host this build does not have.
    public private(set) var hostInfo: ModuleInfo?
    private let midi: MIDILink?
    /// Where host modules send MIDI: the test sink, or Remora's port.
    private let midiOut: CCSink?
    private let osc: OSCReceiver
    private var started = false
    /// Keeps the computer awake and Remora's timers whole while the engine runs (`Platform.stayAwake`).
    /// On macOS it keeps App Nap off: a napping menu-bar app gets its timers stretched, and a 2 ms
    /// rack step became ~66 ms under background throttling (taskpolicy -b) in a test. On Windows
    /// it keeps the system from sleeping and Remora from being power throttled (§8).
    private var awake: AwakeHold?
    // Learning: parameters heard just before Learn was pressed are noise (meters, clocks).
    private var recentlyHeard: [ControlSource: Date] = [:]
    private var learnStarted = Date.distantPast

    /// `sink` stands in for Remora's MIDI port (tests, dry runs): no port is made.
    public init(settings: Settings, sink: CCSink? = nil, registry: ModuleRegistry = .standard,
                platform: Platform = Bridge.defaultPlatform()) {
        self.settings = settings
        self.registry = registry
        self.platform = platform
        graph = PatchGraph(settings.routingSettings.links)
        if let sink {
            midi = nil
            midiOut = sink
        } else {
            midi = platform.midi(name: settings.midiPortName)
            midiOut = midi
        }
        osc = platform.oscReceiver()
        makeHost()
        midi?.onEvent = { [weak self] e in DispatchQueue.main.async { self?.midiEvent(e) } }
        osc.onMessage = { [weak self] m in DispatchQueue.main.async { self?.oscMessage(m) } }
        status.midiReady = midi != nil || sink != nil
    }

    public func start() {
        if awake == nil { awake = platform.stayAwake(reason: "Following the console and driving SuperRack") }
        started = true
        host?.start()
        connectConsole()
        startOSC()
        startStateFeed()
        let port: String
        if midi != nil {
            port = "MIDI port \"\(settings.midiPortName)\" up"
        } else if midiOut != nil {
            port = "a test sink (no MIDI port)"
        } else {
            port = "no MIDI port (\(platform.midiUnavailable ?? "the system would not make \"\(settings.midiPortName)\""))"
        }
        Log.line("Remora: \(port), channel \(settings.midiChannel), CC \(settings.ccBase)–\(settings.ccBase + 5)")
    }

    public func stop() {
        awake?.end()
        awake = nil
        started = false
        console?.stop()
        osc.stop()
        stopStateFeed()
        host?.stop()
    }

    public func update(_ new: Settings) {
        let old = settings
        settings = new
        if new.pluginHost != old.pluginHost {
            makeHost()
            if started { host?.start() }
        } else {
            host?.update(new)
            updateGate()
        }
        let routingChanged = new.routingSettings != old.routingSettings
        if routingChanged { graph = PatchGraph(new.routingSettings.links) }
        // Routing on or off starts or stops reading the patch, on a desk that reports one.
        let patchReading = new.routingSettings.enabled != old.routingSettings.enabled
            && registry.console(new.console)?.info.capabilities.contains(.routing) == true
        if new.consoleHost != old.consoleHost || new.console != old.console || new.consoleProfile != old.consoleProfile
            || new.consoleMIDIChannel != old.consoleMIDIChannel || patchReading { connectConsole() }
        if new.oscEnabled != old.oscEnabled || new.oscPort != old.oscPort { startOSC() }
        if new.overrides != old.overrides || routingChanged, let ch = status.selected { remap(ch) }
        if new.midiPortName != old.midiPortName {
            Log.line("Remora: the MIDI port name takes effect at the next launch")
        }
        if new.stateFeedSettings != old.stateFeedSettings {
            startStateFeed()
        } else {
            // Follow lives in the settings, not the status.
            sendState(full: false)
        }
    }

    // MARK: The plug-in host

    /// Every command for the host goes through here. A host whose only way to show a rack loads
    /// something gets nothing until the user has ticked that they understand
    /// (docs/ARCHITECTURE.md §2.3).
    private func hostPerform(_ c: HostCommand) {
        guard let host else { return }
        guard !status.hostGated else {
            if !gateLogged {
                gateLogged = true
                Log.line("\(hostInfo?.product ?? "Plug-in host"): nothing sent. Showing a rack there loads it, which changes the sound; tick that you understand on the Plug-in Host tab")
            }
            return
        }
        host.perform(c)
    }

    /// The gate's line has been logged since it last closed.
    private var gateLogged = false

    private func updateGate() {
        let gated = hostInfo.map {
            $0.capabilities.contains(.showChangesSound) && !settings.host($0.id).showChangesSoundAccepted
        } ?? false
        guard gated != status.hostGated else { return }
        status.hostGated = gated
        gateLogged = false
        if !gated, hostInfo?.capabilities.contains(.showChangesSound) == true {
            Log.line("\(hostInfo?.product ?? "Plug-in host"): showing a rack loads it, as ticked")
        }
    }

    public func select(rack: Int) { hostPerform(.show(rack)) }
    /// Forgets where the host is and finds out again, then goes back to the selected channel's rack
    /// if following.
    public func resync() {
        hostPerform(.resync)
        let product = hostInfo?.product ?? "Plug-in host"
        if settings.follow, let ch = status.selected, let r = rack(for: ch) {
            Log.line("\(product): resync, then rack \(r.label) for \(ch)")
            hostPerform(.show(r.index))
        } else {
            Log.line("\(product): resync")
        }
    }
    public func send(_ c: NavCommand) { hostPerform(c.hostCommand) }
    public func sendCC(_ number: Int, value: Int) { hostPerform(.cc(number: number, value: value)) }

    /// Sends a control's CC once so SuperRack's MIDI Learn can pick it up.
    public func sendForLearn(_ m: ControlMapping) { hostPerform(.cc(number: m.cc, value: 127)) }

    private func makeHost() {
        host?.stop()
        host = nil
        hostInfo = nil
        status.racks = []
        status.position = nil
        status.mappedRack = nil
        status.mappedBy = nil
        status.pluginWindows = PluginWindowStatus()
        status.sessionError = nil
        status.hostLink = nil
        status.hostGated = false
        gateLogged = false
        guard let entry = registry.host(settings.pluginHost) else {
            let why = "\(settings.pluginHost) is not in this version of Remora"
            Log.line("Plug-in host: \(why)")
            status.sessionError = why
            return
        }
        // A module that needs another system (Logic and MainStage are macOS apps) is never made
        // here, except with a stand-in for the MIDI port (tests, --dry-run): then it needs nothing
        // of the system, and its MIDI goes to the stand-in.
        if let why = entry.info.unavailableHere {
            guard midi == nil, midiOut != nil else {
                Log.line("Plug-in host: \(why)")
                status.sessionError = why
                return
            }
            Log.line("Plug-in host: \(why); made for a dry run, with no MIDI port")
        }
        let h = entry.make(ModuleContext(settings: settings, platform: platform, midiOut: midiOut))
        h.onEvent = { [weak self] e in
            if Thread.isMainThread { self?.hostEvent(e) } else { DispatchQueue.main.async { self?.hostEvent(e) } }
        }
        host = h
        hostInfo = entry.info
        if entry.info.experimental {
            Log.line("Plug-in host: \(entry.info.title) is experimental: \(entry.info.experimentalWhy)")
        }
        updateGate()
    }

    private func hostEvent(_ e: HostEvent) {
        switch e {
        case .racks(let r):
            status.racks = r
            if let ch = status.selected { remap(ch) }
        case .position(let p): status.position = p
        case .windows(let w): status.pluginWindows = w
        case .problem(let p): status.sessionError = p
        case .link(let l):
            if l != status.hostLink { Log.line("Plug-in host: \(Self.logLine(l))") }
            status.hostLink = l
        }
    }

    /// A host's link, for the log, as the console's state is logged.
    static func logLine(_ l: HostLink) -> String {
        switch l {
        case .listening(let port): return "listening on port \(port)"
        case .connecting(let peer): return "connecting to \(peer)"
        case .connected(let name, let peer): return "connected to \(name) at \(peer)"
        case .failed(let why): return "not connected: \(why)"
        }
    }

    // MARK: Console

    private func connectConsole() {
        console?.stop()
        console = nil
        status.console = .stopped
        status.namesConnected = false
        status.selected = nil
        status.model = nil
        names = [:]
        routes = [:]
        let host = settings.consoleHost.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { return }
        guard let entry = registry.console(settings.console) else {
            let why = "\(settings.console) is not in this version of Remora"
            Log.line("Console: \(why)")
            status.console = .failed(why)
            return
        }
        if let why = entry.info.unavailableHere {
            Log.line("Console: \(why)")
            status.console = .failed(why)
            return
        }
        let c = entry.make(ModuleContext(settings: settings, platform: platform, midiOut: midiOut))
        // Always later on the main queue, even from a link that reports inside `stop()`.
        c.onEvent = { [weak self] e in DispatchQueue.main.async { self?.consoleEvent(e, host: host) } }
        console = c
        if entry.info.experimental {
            Log.line("Console: \(entry.info.title) is experimental: \(entry.info.experimentalWhy)")
        }
        c.start()
    }

    private func consoleEvent(_ e: ConsoleEvent, host: String) {
        switch e {
        case .link(let st):
            if st != status.console { Log.line("Console: \(st)") }
            status.console = st
        case .namesLink(let up): status.namesConnected = up
        case .model(let m):
            Log.line("Console: \(m) at \(host)")
            status.model = m
        case .names(let n): namesArrived(n)
        case .selected(let ch): selected(ch)
        case .control(let src, let v): consoleControl(src, value: v)
        case .routes(let r): routesArrived(r)
        }
    }

    private func namesArrived(_ n: [YamahaChannel: String]) {
        let first = names.isEmpty
        names = n
        status.namedChannels = n.count
        guard let ch = status.selected else { return }
        status.selectedName = n[ch]
        let before = status.mappedRack
        remap(ch)
        // The selection arrived before its name: follow it now.
        if first || before != status.mappedRack { follow(ch) }
    }

    private func routesArrived(_ r: [ConsoleChannel: [AudioPort]]) {
        routes = r
        guard let ch = status.selected else { return }
        let before = status.mappedRack
        remap(ch)
        if before != status.mappedRack { follow(ch) }
    }

    private func remap(_ ch: ConsoleChannel) {
        let m = mapping(for: ch)
        status.mappedRack = m.rack
        status.mappedBy = m.source
    }

    /// The rack for a channel (docs/ARCHITECTURE.md §4).
    public func rack(for ch: YamahaChannel) -> Rack? { mapping(for: ch).rack }

    /// The rack for a channel, how it was found, and what routing and names each say: the
    /// override if there is one, then routing while it is on, then the name. A ST IN's right half
    /// takes its left half's override when it has none of its own.
    public func mapping(for ch: ConsoleChannel) -> ChannelMapping {
        var m = ChannelMapping()
        m.byName = automaticRack(for: ch)
        if settings.routingSettings.enabled { m.routing = routingAnswer(for: ch) }
        var o = settings.overrides[ch.key]
        if o == nil, case .stereoIn(let n, true) = ch {
            o = settings.overrides[YamahaChannel.stereoIn(n, right: false).key]
        }
        if let o {
            m.rack = status.racks.first { $0.index == o }
            m.source = .override
        } else if case .rack(let i, let path)? = m.routing, let r = status.racks.first(where: { $0.index == i }) {
            m.rack = r
            m.source = .routing(path)
        } else if let r = m.byName {
            m.rack = r
            m.source = .name
        }
        return m
    }

    /// What the links say about a channel, from its own ports: its patch as the desk reports it,
    /// and an input channel's own signal (`desk channel out n`).
    public func routingAnswer(for ch: ConsoleChannel) -> RoutingAnswer {
        var own = routes[ch] ?? []
        if case .input(let n) = ch { own.append(.deskChannel(n)) }
        let racks = Dictionary(status.racks.filter { !$0.inputs.isEmpty }.map { ($0.index, $0.inputs.map(AudioPort.hostInput)) },
                               uniquingKeysWith: { a, _ in a })
        return graph.rack(from: own, racks: racks)
    }

    /// For tests: patches as the desk would report them.
    public func setRoutesForTesting(_ r: [ConsoleChannel: [AudioPort]]) { routesArrived(r) }

    /// The match by name, ignoring overrides. A ST IN half also tries its name without the
    /// trailing L or R, so "PB L" and "PB R" both find "PB".
    public func automaticRack(for ch: YamahaChannel) -> Rack? {
        guard let name = names[ch] else { return nil }
        if let r = RackMatcher.match(name, in: status.racks) { return r }
        guard case .stereoIn = ch, let last = name.last, "LRlr".contains(last) else { return nil }
        return RackMatcher.match(String(name.dropLast()), in: status.racks)
    }

    /// For tests: names as RCP would deliver them.
    public func setNamesForTesting(_ n: [YamahaChannel: String]) { namesArrived(n) }
    /// For tests: a change as the CL/QL editor port would deliver it.
    public func consoleChangeForTesting(_ c: YamahaSysEx.Change) {
        switch YamahaCLQLConsole.interpret(c) {
        case .selected(let ch): selected(ch)
        case .control(let src, let v): consoleControl(src, value: v)
        case .none: break
        }
    }
    /// For tests: a control as a desk would report it.
    public func controlForTesting(_ source: ControlSource, value: Int32) { consoleControl(source, value: value) }
    /// For tests: a selection as any desk would report it.
    public func selectionForTesting(_ ch: ConsoleChannel) { selected(ch) }
    /// For tests: racks as SuperRack's session would give them.
    public func setRacksForTesting(_ r: [Rack]) { superRack?.setRacksForTesting(r) }
    public var driverForTesting: SuperRackDriver {
        guard let s = superRack else { preconditionFailure("the testing hooks drive SuperRack MIDI") }
        return s.driver
    }
    /// For tests: stands in for SuperRack's window. Nil: counting only, as without Accessibility.
    public func setRackReaderForTesting(_ r: RackNameReader?) { superRack?.driver.reader = r }
    private var superRack: SuperRackMIDIModule? { host as? SuperRackMIDIModule }

    private func selected(_ ch: ConsoleChannel) {
        guard ch != status.selected else { return }
        status.selected = ch
        status.selectedName = names[ch]
        remap(ch)
        // Names not in yet: namesArrived follows this selection when they are, unless
        // an override already says where it goes.
        if names.isEmpty, console != nil, settings.overrides[ch.key] == nil { return }
        follow(ch)
    }

    private func consoleControl(_ source: ControlSource, value: Int32) {
        // A desk's MIDI (A&H) is a press only when it is on, as from any MIDI source; every
        // CL/QL change is one.
        var isPress = true
        if case .midi = source { isPress = value > 0 }
        if let id = status.learning, isPress, Date().timeIntervalSince(learnStarted) > 0.3,
           (recentlyHeard[source].map { learnStarted.timeIntervalSince($0) > 2 } ?? true) {
            learned(id, source, value: value)
            return
        }
        recentlyHeard[source] = Date()
        run(source, value: value, isPress: isPress)
    }

    private func follow(_ ch: YamahaChannel) {
        let name = names[ch].map { " \"\($0)\"" } ?? ""
        guard settings.follow else {
            Log.line("Console: selected \(ch)\(name) (follow is off)")
            return
        }
        let m = mapping(for: ch)
        if let r = m.rack {
            var how = ""
            if case .routing(let path)? = m.source { how = " (by routing: \(MappingSource.describe(path)))" }
            Log.line("Console: selected \(ch)\(name) → rack \(r.label)\(how)")
            hostPerform(.show(r.index))
        } else {
            Log.line("Console: selected \(ch)\(name) → no rack")
            if settings.noRack == .overview { hostPerform(.overview) }
        }
    }

    public func setFollow(_ on: Bool) {
        var s = settings
        s.follow = on
        update(s)
        onSettingsChanged?(s)
        Log.line("Follow \(on ? "on" : "off")")
        if on, let ch = status.selected { follow(ch) }
    }

    // MARK: Controls

    public func startLearning(_ id: UUID) {
        learnStarted = Date()
        status.learning = id
    }

    public func stopLearning() { status.learning = nil }

    private func learned(_ id: UUID, _ source: ControlSource, value: Int32) {
        status.learning = nil
        guard let i = settings.controls.firstIndex(where: { $0.id == id }) else { return }
        var s = settings
        s.controls[i].source = source
        s.controls[i].low = nil
        s.controls[i].high = nil
        s.controls[i].observe(value)
        Log.line("Learned \(source) for \"\(s.controls[i].name)\"")
        update(s)
        onSettingsChanged?(s)
    }

    private func midiEvent(_ e: MIDIEvent) {
        let source = ControlSource.midi(source: e.source, kind: e.kind, channel: e.channel, number: e.number)
        if let id = status.learning, e.value > 0 {
            learned(id, source, value: Int32(e.value))
            return
        }
        run(source, value: Int32(e.value), isPress: e.value > 0)
    }

    private func run(_ source: ControlSource, value: Int32, isPress: Bool) {
        var changed = false
        for i in settings.controls.indices where settings.controls[i].source == source {
            let m = settings.controls[i]
            switch m.action {
            case .sendCC:
                if m.mode == .value, settings.controls[i].observe(value) { changed = true }
                if m.mode == .trigger && !isPress { continue }
                hostPerform(.cc(number: m.cc, value: settings.controls[i].ccValue(for: value)))
            default:
                guard isPress else { continue }
                if let c = m.action.command { hostPerform(c) }
                if m.action == .resync { resync() }
                if m.action == .toggleFollow { setFollow(!settings.follow) }
                if m.action == .goToRack {
                    Log.line("Control \"\(m.name)\" → rack \(m.rack + 1)")
                    hostPerform(.show(m.rack))
                }
            }
        }
        if changed { onSettingsChanged?(settings) }
    }

    // MARK: OSC

    private func startOSC() {
        osc.stop()
        guard settings.oscEnabled else { return }
        do {
            try osc.start(port: settings.oscPort)
            Log.line("OSC: listening on UDP \(settings.oscPort)")
        } catch {
            Log.line("OSC: cannot listen on \(settings.oscPort): \(error)")
        }
    }

    /// /remora/rack/next, /prev, /select <n or name>, /resync, /open, /overview,
    /// /remora/plugin/next, /prev, /remora/follow <0|1>, /remora/follow/toggle,
    /// /remora/cc <number> <value>, and /remora/state/query, which sends the state target
    /// everything again.
    private func oscMessage(_ m: OSC.Message) {
        let a = m.address.lowercased()
        let first = m.args.first
        switch a {
        case "/remora/rack/next": hostPerform(.step(1))
        case "/remora/rack/prev", "/remora/rack/previous": hostPerform(.step(-1))
        case "/remora/rack/open": hostPerform(.openRack)
        case "/remora/overview", "/remora/rack/overview": hostPerform(.overview)
        case "/remora/plugin/next": hostPerform(.stepPlugin(1))
        case "/remora/plugin/prev", "/remora/plugin/previous": hostPerform(.stepPlugin(-1))
        case "/remora/rack/resync", "/remora/resync": resync()
        case "/remora/rack/select":
            if case .string(let s)? = first, Int(s) == nil {
                if let r = RackMatcher.match(s, in: status.racks) { hostPerform(.show(r.index)) }
                else { Log.line("OSC: no rack called \"\(s)\"") }
            } else if let n = first?.number {
                hostPerform(.show(Int(n) - 1))
            }
        case "/remora/follow":
            if let n = first?.number { setFollow(n != 0) }
        case "/remora/follow/toggle": setFollow(!settings.follow)
        case "/remora/cc":
            if m.args.count >= 2, let n = m.args[0].number, let v = m.args[1].number {
                hostPerform(.cc(number: Int(n), value: Int(v)))
            }
        case StateFeed.query:
            if stateLink == nil {
                Log.line("OSC: \(m.address): no state target is set (Settings › Companion), so nothing is sent")
                return
            }
            sendState(full: true)
        default:
            Log.line("OSC: unknown address \(m.address)")
            return
        }
        Log.line("OSC: \(m.address) \(m.args.map(\.text).joined(separator: " "))")
    }

    // MARK: State feed

    /// The state target's socket, while one is set (docs/ARCHITECTURE.md §3.1).
    private var stateLink: UDPLink?
    private let stateQueue = DispatchQueue(label: "remora.state")
    /// What the target was last sent, by address: a change sends only what differs.
    private var stateSent: [String: OSC.Message] = [:]

    private func startStateFeed() {
        stopStateFeed()
        let t = settings.stateFeedSettings
        guard started, t.sends else { return }
        let link = platform.udp(host: t.trimmedHost, port: t.port, queue: stateQueue)
        // All of it each time the socket opens: at the start, and whenever one that failed opens
        // again. Nothing listening is not a failure (on loopback, 2026-11-21, a listener that came
        // up later heard nothing until it sent /remora/state/query), so Companion asks when it
        // starts.
        link.onState = { [weak self, weak link] st in
            guard st == .connected else { return }
            DispatchQueue.main.async {
                guard let self, let link, self.stateLink === link else { return }
                self.sendState(full: true)
            }
        }
        stateLink = link
        stateQueue.async { link.start() }
        Log.line("State: sending to \(t.trimmedHost) on UDP \(t.port)")
    }

    private func stopStateFeed() {
        guard let link = stateLink else { return }
        stateLink = nil
        stateSent = [:]
        stateQueue.async { link.stop() }
    }

    /// Sends the state target what changed since it was last sent anything, or all of it.
    private func sendState(full: Bool) {
        guard let link = stateLink else { return }
        let all = StateFeed.messages(status, hostID: settings.pluginHost, product: hostInfo?.product,
                                     follow: settings.follow)
        let out = full ? all : all.filter { stateSent[$0.address] != $0 }
        guard !out.isEmpty else { return }
        for m in out { stateSent[m.address] = m }
        let datagrams = out.map(OSC.encode)
        stateQueue.async { datagrams.forEach(link.send) }
    }
}
