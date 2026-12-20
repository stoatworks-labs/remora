import Foundation

/// One thing the wizard asks the user to do on the desk.
public struct ProfileStep: Codable, Hashable, Identifiable {
    public enum Action: String, Codable {
        /// Connect (or reconnect) the maker's own app, so its opening is captured.
        case connect
        /// Touch nothing: what the desk sends anyway (meters, keepalives) is learned as noise.
        case baseline
        /// Press SEL on a strip.
        case select
        /// Put a strip on cue (PFL/AFL/PAFL), then take it off.
        case cue
        /// Rename a strip to `marker`.
        case rename
    }

    public var id: String
    public var action: Action
    public var strip: StripKind?
    public var number: Int?
    public var marker: String?
    /// A step that ends by itself after this long (the quiet step).
    public var seconds: Double?

    public init(action: Action, strip: StripKind? = nil, number: Int? = nil, marker: String? = nil, seconds: Double? = nil) {
        self.action = action
        self.strip = strip
        self.number = number
        self.marker = marker
        self.seconds = seconds
        id = [action.rawValue, strip?.rawValue, number.map(String.init)].compactMap { $0 }.joined(separator: ".")
    }

    public var stripName: String { [strip?.title, number.map(String.init)].compactMap { $0 }.joined(separator: " ") }

    /// What the wizard shows, big.
    public var instruction: String {
        switch action {
        case .connect: return "Connect the desk's own editor or remote app"
        case .baseline: return "Touch nothing for \(Int(seconds ?? 10)) seconds"
        case .select: return "Press SEL on \(stripName)"
        case .cue: return "Put \(stripName) on cue, then take it off"
        case .rename: return "Rename \(stripName) to \(marker ?? "")"
        }
    }

    /// What the wizard shows under it.
    public var hint: String {
        switch action {
        case .connect:
            return "Remora listens; it sends the desk nothing. Start the maker's app on this computer (or one whose traffic this computer can see) and connect it to the desk now. If it is already connected, disconnect and reconnect it, so the start of the conversation is captured. Then press Done."
        case .baseline:
            return "Remora learns what the desk sends by itself (meters, keepalives), so it can ignore it later. Don't touch the desk or the app."
        case .select:
            return "On the desk itself, not in the app. If it is already selected, select another strip first, then this one. Then press Done."
        case .cue:
            return "Press its CUE (PFL, AFL or PAFL) key, then press it again. If the desk has no cue, press Skip."
        case .rename:
            return "On the desk, give \(stripName) the name \(marker ?? "") exactly, then press Done. Put its old name back after the wizard."
        }
    }
}

/// Which steps the wizard runs.
public struct ProfilePlan: Codable, Hashable {
    /// Inputs pressed for SEL, in this order: three or more give a confirmed rule, one far from the
    /// others shows how the number grows, and the order goes back once, so a counter or a clock
    /// that only climbs (a sequence number, a timestamp) can't pass for the strip number.
    public var inputs = [2, 1, 3, 10]
    /// Other strips pressed for SEL, two each.
    public var others: [StripKind: [Int]] = [.mix: [2, 1]]
    public var cue = true
    public var rename = true
    public var baselineSeconds = 10.0

    public init() {}

    /// A short run: three inputs, no other strips, no cue.
    public static var quick: ProfilePlan {
        var p = ProfilePlan()
        p.inputs = [2, 1, 3]
        p.others = [:]
        p.cue = false
        return p
    }

    /// A long run: more inputs and every common strip kind.
    public static var full: ProfilePlan {
        var p = ProfilePlan()
        p.inputs = [2, 1, 3, 10, 16]
        p.others = [.stereoIn: [2, 1], .fxReturn: [2, 1], .mix: [2, 1], .matrix: [2, 1], .main: [1]]
        return p
    }

    /// The name the rename step asks for: short, upper case, and unlike any real name.
    public static func marker(_ n: Int) -> String { "ZQX\(n)" }

    public var steps: [ProfileStep] {
        var s: [ProfileStep] = [ProfileStep(action: .connect), ProfileStep(action: .baseline, seconds: baselineSeconds)]
        s += inputs.map { ProfileStep(action: .select, strip: .input, number: $0) }
        for kind in StripKind.allCases where kind != .input {
            s += (others[kind] ?? []).map { ProfileStep(action: .select, strip: kind, number: $0) }
        }
        if cue { s += inputs.prefix(3).map { ProfileStep(action: .cue, strip: .input, number: $0) } }
        if rename {
            s += inputs.prefix(2).map { ProfileStep(action: .rename, strip: .input, number: $0, marker: Self.marker($0)) }
        }
        return s
    }
}

/// When each step ran: what the analysis cuts the capture by. Saved as steps.json.
public struct StepRecord: Codable, Hashable {
    public var step: ProfileStep
    /// Seconds since 1970, on the capture's clock.
    public var start: Double
    public var end: Double
    public var skipped: Bool

    public init(step: ProfileStep, start: Double, end: Double, skipped: Bool = false) {
        self.step = step
        self.start = start
        self.end = end
        self.skipped = skipped
    }
}

/// A wizard run: who the desk is, and when each step was done.
public struct ProfileRecording: Codable, Equatable {
    public var make: String
    public var model: String
    public var host: String
    public var interface: String?
    public var plan: ProfilePlan
    public var records: [StepRecord]

    public init(make: String, model: String, host: String, interface: String? = nil, plan: ProfilePlan = ProfilePlan(),
                records: [StepRecord] = []) {
        self.make = make
        self.model = model
        self.host = host
        self.interface = interface
        self.plan = plan
        self.records = records
    }

    public func json() -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? e.encode(self)) ?? Data()
    }
}
