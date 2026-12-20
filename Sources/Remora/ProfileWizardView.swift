import AppKit
import RemoraCore
import RemoraEngine
import SwiftUI

/// Console profiling (docs/ARCHITECTURE.md §13): a wizard for a desk Remora has no module for.
/// Remora listens to the desk talking to its maker's app while the user presses what each step
/// asks, then works out how the desk reports its selection, cue and names, and saves a profile
/// the "Other desk, from a profile" console reads. It sends the desk nothing.
struct ProfileWizardSheet: View {
    @ObservedObject var model: Model
    @Environment(\.dismiss) private var dismiss
    @StateObject private var run: WizardRun

    @State private var host = ""
    @State private var make: String
    @State private var deskModel: String
    @State private var interface = ""
    @State private var planName = "standard"
    @State private var interfaces: [NetworkInterface] = []

    /// `run`, `make` and `deskModel` are for the screenshots.
    init(model: Model, run: WizardRun? = nil, make: String = "", deskModel: String = "") {
        self.model = model
        _run = StateObject(wrappedValue: run ?? WizardRun())
        _make = State(initialValue: make)
        _deskModel = State(initialValue: deskModel)
    }

    static let makers = ["Allen & Heath", "Avid", "Behringer", "DiGiCo", "Lawo", "Midas", "Soundcraft", "SSL",
                         "Yamaha"]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Profile a Console (experimental)").font(.headline)
                Spacer()
                if run.session != nil, run.profile == nil { Text(progress).font(.caption).foregroundStyle(.secondary) }
            }
            if let p = run.profile {
                results(p)
            } else if let s = run.session {
                stepView(s)
            } else {
                setup
            }
        }
        .padding()
        .frame(width: 640, height: 560)
        .onAppear {
            host = model.settings.consoleHost
            interfaces = Bridge.defaultPlatform().networkInterfaces()
            pickInterface()
        }
        .onDisappear { run.cancel() }
    }

    private var progress: String {
        guard let s = run.session else { return "" }
        return "Step \(min(s.index + 1, s.steps.count)) of \(s.steps.count)"
    }

    // MARK: Setup

    private var setup: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("For a desk Remora has no module for. Remora listens to the desk talking to the maker's own app (its editor, or its remote app) while you press SEL on a few strips and rename two, then works out which messages say which strip is selected and what it is called. It sends the desk nothing.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Form {
                TextField("Console address", text: $host, prompt: Text("192.168.1.100"))
                    .onChange(of: host) { _ in pickInterface() }
                HStack {
                    TextField("Make", text: $make, prompt: Text("Yamaha"))
                    Menu("") { ForEach(Self.makers, id: \.self) { m in Button(m) { make = m } } }
                        .menuStyle(.borderlessButton).frame(width: 24)
                }
                TextField("Model", text: $deskModel, prompt: Text("TF5"))
                Picker("Listen on", selection: $interface) {
                    ForEach(interfaces) { i in Text(i.label).tag(i.name) }
                }
                Picker("Steps", selection: $planName) {
                    Text("Quick: 3 inputs, renames (about 2 minutes)").tag("quick")
                    Text("Standard: 4 inputs, 2 mixes, cue, renames").tag("standard")
                    Text("Full: every common strip kind").tag("full")
                }
            }
            .formStyle(.grouped)
            Text("Before you start: run the maker's app on this Mac and have it ready to connect to the desk (or mirror the desk's switch port to this Mac). Capturing needs permission: if Wireshark is installed with ChmodBPF, Remora has it.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let e = run.error { Text(e).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            Spacer()
            HStack {
                Button("Open a Saved Run…", action: openSaved)
                    .help("Analyse a profile folder again, or one with a capture made in Wireshark")
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Start Listening", action: start)
                    .keyboardShortcut(.defaultAction)
                    .disabled(IPv4(host) == nil || interface.isEmpty)
            }
        }
    }

    private func pickInterface() {
        if let best = NetworkInterface.best(for: IPv4(host), in: interfaces) { interface = best.name }
    }

    private var plan: ProfilePlan {
        switch planName {
        case "quick": return .quick
        case "full": return .full
        default: return ProfilePlan()
        }
    }

    private func start() {
        guard let ip = IPv4(host) else { return }
        run.start(make: make, model: deskModel, host: ip, interface: interface, plan: plan)
    }

    private func openSaved() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = ProfileFiles.folder
        panel.message = "Choose a profiling folder (it holds steps.json and capture.pcap)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run.reanalyze(url)
    }

    // MARK: Steps

    private func stepView(_ s: ProfileSession) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if let step = s.current {
                Text(step.instruction).font(.system(size: 26, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                Text(step.hint).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let secs = step.seconds, let start = s.stepStart {
                    ProgressView(value: min(secs, run.now - start), total: secs)
                }
                GroupBox {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(listening(s)).font(.callout)
                        if let warn = warning(s, step) {
                            Text(warn).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if let f = s.failure { Text(f).foregroundStyle(.red) }
            Spacer()
            HStack {
                Button("Back") { s.back() }.disabled(s.index == 0)
                Button("Redo") { s.redo() }.help("Forget this step so far and do it again")
                Spacer()
                Button("Finish Now") { s.finishEarly() }.help("Skip the rest and work out what can be")
                Button("Skip") { s.skip() }.help("The desk can't do this")
                Button("Done") { s.done() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(s.current?.seconds != nil)
            }
        }
    }

    private func listening(_ s: ProfileSession) -> String {
        let c = s.counts
        return "Listening on \(s.interface) to \(s.desk): \(c.fromDesk) packets from the desk, \(c.packets) in all. This step: \(s.packetsThisStep)."
    }

    private func warning(_ s: ProfileSession, _ step: ProfileStep) -> String? {
        let c = s.counts
        if c.fromDesk == 0 && (step.action != .connect || run.now - (s.stepStart ?? run.now) > 8) {
            return "Nothing from the desk yet. Is the maker's app connected to \(s.desk), and is it on this Mac (or is this Mac on a mirrored port)? Is the address right?"
        }
        if step.action != .connect && step.action != .baseline, let quiet = s.sinceDeskSpoke, quiet > 10 {
            return "The desk has said nothing for \(Int(quiet)) s: the maker's app may have disconnected."
        }
        return nil
    }

    // MARK: Results

    private func results(_ p: ConsoleProfile) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(ProfileReport.summary(p).capitalizedFirst).font(.title3)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    finding("Selection", p.selection.map(describe), none: "Not found.")
                    finding("Cue", p.cue.map(describe), none: "Not found, or not tried.")
                    finding("Names", p.names.map { "\($0.pattern.channel): \($0.field.map { "strip number in \($0)" } ?? "strip number not found")" },
                            none: "Not found, or not tried.")
                    if !p.notes.isEmpty {
                        Text("Notes").font(.headline)
                        ForEach(p.notes, id: \.self) { n in
                            Text("• " + n).font(.caption).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Text("Everything here is inferred from one capture. Check it on the desk before a show depends on it. The report has the messages it was read from.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let saved = run.saved {
                Text("Saved to \(saved.path)").font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            if let e = run.error { Text(e).font(.caption).foregroundStyle(.red) }
            HStack {
                Button("Start Over") { run.reset() }
                Button("Show Report") { run.showReport() }.disabled(run.saved == nil)
                Spacer()
                Button("Close") { dismiss() }
                Button("Use This Profile") {
                    guard let dir = run.saved ?? run.save() else { return }
                    let path = dir.appendingPathComponent(ProfileFiles.profile).path
                    model.edit {
                        $0.console = "profile.capture"
                        $0.consoleProfile = path
                        if $0.consoleHost.isEmpty || IPv4($0.consoleHost) == nil { $0.consoleHost = p.host }
                    }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!p.follows && p.names.isEmpty)
                .help("Follow this desk with the profile: the Console tab switches to “Other desk, from a profile”")
            }
        }
    }

    private func describe(_ r: FieldRule) -> String {
        "\(r.maps.map(\.kind.title).joined(separator: ", ")) — \(r.pattern.channel), \(r.field) (\(r.confidence.rawValue), \(r.explained) of \(r.tried) steps)"
    }

    @ViewBuilder
    private func finding(_ title: String, _ lines: [String], none: String) -> some View {
        Text(title).font(.headline)
        if lines.isEmpty {
            Text(none).font(.callout).foregroundStyle(.secondary)
        } else {
            ForEach(lines, id: \.self) { Text($0).font(.callout).textSelection(.enabled) }
        }
    }
}

/// The wizard's state: the session while it runs, the profile once analysed, and where it went.
final class WizardRun: ObservableObject {
    @Published var session: ProfileSession?
    @Published var profile: ConsoleProfile?
    @Published var saved: URL?
    @Published var error: String?
    @Published var now = Date().timeIntervalSince1970
    private var ticker: Timer?
    /// A saved run being looked at again: its files, not a live session's.
    private var reopened: URL?

    init() {}

    /// For the screenshots: a run already at a step, or already finished.
    init(session: ProfileSession?, profile: ConsoleProfile?, saved: URL?) {
        self.session = session
        self.profile = profile
        self.saved = saved
    }

    func start(make: String, model: String, host: IPv4, interface: String, plan: ProfilePlan) {
        error = nil
        let s = ProfileSession(make: make, model: model, host: host, interface: interface, plan: plan,
                               platform: Bridge.defaultPlatform())
        s.onChange = { [weak self, weak s] in
            guard let self, let s else { return }
            self.objectWillChange.send()
            if s.finished, self.profile == nil { self.finish(s) }
        }
        do {
            try s.start()
            session = s
            ticker = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                self?.now = Date().timeIntervalSince1970
            }
        } catch {
            self.error = "\(error)"
        }
    }

    private func finish(_ s: ProfileSession) {
        s.stop()
        ticker?.invalidate()
        profile = s.analyze(remoraVersion: appVersion)
        saved = save()
    }

    /// Saves to Remora's Profiles folder; returns the folder.
    @discardableResult
    func save() -> URL? {
        if let reopened { return reopened }
        guard let s = session, let p = profile else { return nil }
        let dir = ProfileFiles.folder.appendingPathComponent(ProfileFiles.folderName(make: p.make, model: p.model))
        do {
            try s.save(p, to: dir)
            Log.line("profiling: saved \(p.title) to \(dir.path)")
            saved = dir
            return dir
        } catch {
            self.error = "Couldn't save: \(error)"
            return nil
        }
    }

    func reanalyze(_ dir: URL) {
        do {
            let p = try ProfileFiles.reanalyze(dir, remoraVersion: appVersion)
            try p.json().write(to: dir.appendingPathComponent(ProfileFiles.profile), options: .atomic)
            try Data(ProfileReport.markdown(p).utf8).write(to: dir.appendingPathComponent(ProfileFiles.report), options: .atomic)
            reopened = dir
            profile = p
            saved = dir
        } catch {
            self.error = "Couldn't read \(dir.lastPathComponent): \(error)"
        }
    }

    func showReport() {
        guard let d = saved else { return }
        NSWorkspace.shared.open(d.appendingPathComponent(ProfileFiles.report))
    }

    func reset() {
        cancel()
        session = nil
        profile = nil
        saved = nil
        reopened = nil
        error = nil
    }

    func cancel() {
        ticker?.invalidate()
        session?.stop()
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
