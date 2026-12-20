import Foundation

extension StripKind: CodingKeyRepresentable {}

/// Works out a desk's profile from a capture and the wizard's steps (docs/ARCHITECTURE.md §13).
///
/// 1. Packets to and from the desk become messages (`DeskDemux`), framed per channel.
/// 2. The quiet step says what is noise: every message it saw, and every kind of message it saw
///    more than once a second (meters).
/// 3. Each step's new messages are what the press caused.
/// 4. Across the SEL steps of one strip kind, the messages of one shape that every step has are
///    lined up, and each number in them (decimal text, or bytes read 8, 16 or 32 bits either way)
///    is tried against the strip numbers: value = scale × n + offset, exactly, for every step.
/// 5. The rename steps' marker is looked for in every message, and the bytes before it become the
///    pattern of a name message.
public enum ProfileAnalyzer {
    public static func analyze(packets: [CapturedPacket], link: LinkType, recording: ProfileRecording,
                               remoraVersion: String, created: Date = Date()) -> ConsoleProfile {
        var profile = ConsoleProfile(make: recording.make, model: recording.model, host: recording.host,
                                     created: created, remoraVersion: remoraVersion)
        guard let desk = IPv4(recording.host) else {
            profile.notes.append("\(recording.host) isn't an IPv4 address, so nothing could be picked out of the capture.")
            return profile
        }
        let ip = packets.compactMap { IPPacket.decode($0, link: link) }
        let (messages, framings) = DeskDemux.messages(in: ip, desk: desk)
        profile.framings = framings.map { ChannelFraming(channel: $0.key, framing: $0.value) }.sorted { $0.channel < $1.channel }
        profile.flows = flows(ip, messages, desk: desk)
        if messages.isEmpty {
            profile.notes.append(ip.contains(where: { $0.src == desk || $0.dst == desk })
                ? "The desk's packets carried no data."
                : "Nothing to or from \(desk) was captured. Is the maker's app connected to the desk, and is this computer on the path between them (the app on this computer, or a mirrored switch port)?")
        }

        let records = recording.records
        let quietSteps = records.filter { $0.step.action == .baseline && !$0.skipped }
        let noise = Noise(messages: messages, quiet: quietSteps)
        let quiet = messages.filter { m in quietSteps.contains { m.time >= $0.start && m.time <= $0.end } }
        if noise.seconds == 0 {
            profile.notes.append("There was no quiet step, so nothing could be told apart as noise: meters may have been taken for presses.")
        }
        var fresh: [String: [WireMessage]] = [:]
        for r in records where !r.skipped && r.step.action != .baseline && r.step.action != .connect {
            fresh[r.step.id] = messages.filter { $0.time >= r.start && $0.time <= r.end + 0.25 && !noise.isNoise($0) }
        }

        // Selection and cue.
        var explained: [String: String] = [:]
        for action in [ProfileStep.Action.select, .cue] {
            var rules: [FieldRule] = []
            for kind in StripKind.allCases {
                let rs = records.filter { $0.step.action == action && $0.step.strip == kind && !$0.skipped && $0.step.number != nil }
                var found = fit(rs.map { ($0.step.number!, fresh[$0.step.id] ?? []) }, kind: kind)
                    .filter { !changesWhileQuiet($0, quiet) }
                // Two samples alone prove nothing: keep a two-sample kind (the mixes) only where it
                // reads the same field of the same message as a confirmed rule.
                found = found.filter { f in
                    f.confidence == .confirmed || rules.contains { $0.confidence == .confirmed && sameShape($0, f) }
                }
                guard let best = found.first else { continue }
                rules.append(best)
                profile.alternatives += found.dropFirst().prefix(3)
            }
            rules = merge(rules)
            rules.sort { ($0.confidence, $0.explained, $0.pattern.channel.direction == .fromDesk ? 1 : 0)
                > ($1.confidence, $1.explained, $1.pattern.channel.direction == .fromDesk ? 1 : 0) }
            if action == .select { profile.selection = rules } else { profile.cue = rules }
            for r in records where r.step.action == action {
                if let ch = (fresh[r.step.id] ?? []).lazy.compactMap({ m in rules.lazy.compactMap { $0.channel(in: m) }.first }).first {
                    explained[r.step.id] = "\(action == .select ? "selection" : "cue"): \(ch)"
                }
            }
        }

        // Names.
        let renames = records.filter { $0.step.action == .rename && !$0.skipped && $0.step.marker != nil }
        if let rule = nameRule(renames, messages: messages) {
            profile.names = [rule]
            for r in renames {
                let hit = messages.lazy.filter { $0.time >= r.start && $0.time <= r.end + 1 }
                    .compactMap { rule.name(in: $0) }.first { $0.1 == r.step.marker }
                if let (ch, n) = hit { explained[r.step.id] = "name: \(ch.map(String.init(describing:)) ?? "a strip") is \"\(n)\"" }
            }
        }

        profile.steps = records.map { r in
            StepFinding(step: r.step, skipped: r.skipped, newMessages: fresh[r.step.id]?.count ?? 0,
                        explained: explained[r.step.id])
        }
        profile.notes += notes(profile, records: records, fresh: fresh)
        return profile
    }

    // MARK: Noise

    /// What the desk and app say when nobody touches anything.
    struct Noise {
        var exact: Set<Key> = []
        var shapes: [ShapeKey: Int] = [:]
        var seconds = 0.0

        struct Key: Hashable { var channel: ChannelKey; var bytes: [UInt8] }
        struct ShapeKey: Hashable { var channel: ChannelKey; var shape: String }

        init(messages: [WireMessage], quiet: [StepRecord]) {
            for q in quiet {
                seconds += max(0, q.end - q.start)
                for m in messages where m.time >= q.start && m.time <= q.end {
                    exact.insert(Key(channel: m.channel, bytes: m.bytes))
                    shapes[Self.shape(m), default: 0] += 1
                }
            }
        }

        /// A message's kind, roughly: where it went, its structure, and how it starts.
        static func shape(_ m: WireMessage) -> ShapeKey {
            let t = Token.split(m.bytes)
            var head = ""
            if case .bytes(let b)? = t.first { head = b.prefix(4).map { String(format: "%02X", $0) }.joined() }
            return ShapeKey(channel: m.channel, shape: Token.structure(t) + "/" + head)
        }

        /// Seen while quiet, or of a kind that came more than once a second while quiet.
        func isNoise(_ m: WireMessage) -> Bool {
            if exact.contains(Key(channel: m.channel, bytes: m.bytes)) { return true }
            guard seconds > 0 else { return false }
            return Double(shapes[Self.shape(m)] ?? 0) / seconds > 1.0
        }
    }

    // MARK: Fitting

    struct Sample {
        var number: Int
        var message: WireMessage
        var tokens: [Token]
    }

    /// Two rules read the same field of the same kind of message (their fixed bytes may differ:
    /// a kind byte).
    static func sameShape(_ a: FieldRule, _ b: FieldRule) -> Bool {
        guard a.pattern.channel == b.pattern.channel, a.field == b.field,
              a.pattern.parts.count == b.pattern.parts.count else { return false }
        return zip(a.pattern.parts, b.pattern.parts).allSatisfy { x, y in
            switch (x, y) {
            case (.bytes(let p), .bytes(let q)): return p.count == q.count
            case (.number, .number): return true
            default: return false
            }
        }
    }

    /// A field that took two values or more while nobody touched anything is a counter or a clock,
    /// not the selection. (One value is fine: an app that polls is told the same selection each
    /// time.)
    static func changesWhileQuiet(_ r: FieldRule, _ quiet: [WireMessage]) -> Bool {
        var seen: Set<Int> = []
        for m in quiet {
            guard let match = r.pattern.match(m), let v = r.field.value(match) else { continue }
            seen.insert(v)
            if seen.count > 1 { return true }
        }
        return false
    }

    /// Kinds read from one field of one pattern are one rule, each kind's numbers ending where the
    /// next kind's start: RCP numbers inputs and mixes in one run, so an input rule alone would read
    /// Mix 3 as Input 291.
    static func merge(_ rules: [FieldRule]) -> [FieldRule] {
        var out: [FieldRule] = []
        for r in rules {
            if let i = out.firstIndex(where: { $0.pattern == r.pattern && $0.field == r.field }) {
                out[i].maps += r.maps
                out[i].explained += r.explained
                out[i].tried += r.tried
                out[i].evidence += r.evidence
                out[i].confidence = max(out[i].confidence, r.confidence)
            } else {
                out.append(r)
            }
        }
        for i in out.indices where out[i].maps.count > 1 {
            var maps = out[i].maps.sorted { $0.scale + $0.offset < $1.scale + $1.offset }
            for k in maps.indices where k + 1 < maps.count && maps[k].scale > 0 {
                let next = maps[k + 1].scale + maps[k + 1].offset
                maps[k].limit = max(1, (next - maps[k].offset - 1) / maps[k].scale)
            }
            out[i].maps = maps
        }
        return out
    }

    /// Where in a message a length sits that reaches its end (a frame's length, a string's): those
    /// bytes change with what follows, so a pattern leaves them open. 1, 2 or 4 bytes, either way
    /// round, counting the bytes after the field, or the whole message.
    static func lengthPositions(_ b: [UInt8]) -> Set<Int> {
        var out = Set<Int>()
        for i in 0..<b.count {
            for (w, e) in [(1, FieldRef.Encoding.u8), (2, .u16be), (2, .u16le), (4, .u32be), (4, .u32le)] where i + w <= b.count {
                let bytes = b[i..<(i + w)]
                if w == 1 { guard b[i] < 0x20 else { continue } }
                else { guard bytes.contains(0) else { continue } }
                let v = FieldRef.decode(Array(bytes), at: 0, e)
                let rest = b.count - (i + w)
                guard v > 0, v == rest || v == b.count else { continue }
                for j in i..<(i + w) { out.insert(j) }
            }
        }
        return out
    }

    /// Opens the length bytes `lens` (positions in the message) in a pattern built from its tokens.
    static func open(_ parts: [PatternPart], tokens: [Token], lens: Set<Int>, upTo end: Int? = nil) -> [PatternPart] {
        var parts = parts
        var at = 0
        for (k, t) in tokens.enumerated() {
            switch t {
            case .number(_, let digits): at += digits
            case .bytes(let b):
                if case .bytes(var mask) = parts[k] {
                    for i in 0..<b.count where lens.contains(at + i) && (end == nil || at + i < end!) { mask[i] = nil }
                    parts[k] = .bytes(mask)
                }
                at += b.count
            }
        }
        return parts
    }

    /// The rules that explain these steps (strip number, the step's new messages), best first.
    static func fit(_ steps: [(Int, [WireMessage])], kind: StripKind) -> [FieldRule] {
        let numbers = Set(steps.map(\.0))
        guard numbers.count >= 2 else { return [] }
        // Each step's first message of each kind (channel and structure).
        var byKey: [String: [Sample]] = [:]
        for (n, ms) in steps {
            var seen: Set<String> = []
            for m in ms {
                let t = Token.split(m.bytes)
                let key = "\(m.channel.proto.rawValue) \(m.channel.deskPort) \(m.channel.direction.rawValue) \(Token.structure(t))"
                if seen.insert(key).inserted { byKey[key, default: []].append(Sample(number: n, message: m, tokens: t)) }
            }
        }
        // Any two points make a line, so with three steps or more a rule must explain three: two
        // can be a counter, a clock or a meter that happened to differ.
        let need = steps.count >= 3 ? max(3, steps.count - 1) : 2
        var rules: [FieldRule] = []
        for (_, samples) in byKey where samples.count >= need && Set(samples.map(\.number)).count >= min(3, numbers.count) {
            rules += hypotheses(samples, kind: kind, tried: steps.count)
        }
        return rules.sorted(by: better)
    }

    static func better(_ a: FieldRule, _ b: FieldRule) -> Bool {
        func score(_ r: FieldRule) -> Int {
            var s = r.explained * 100 + (r.confidence == .confirmed ? 50 : 0)
            if r.pattern.channel.direction == .fromDesk { s += 20 }
            if let m = r.maps.first, abs(m.scale) == 1 { s += 10 }
            if r.field.encoding == .decimal || r.field.encoding == .u8 { s += 5 }
            if r.field.encoding == .low7 || r.field.encoding == .lowNibble { s -= 3 }
            return s
        }
        // Ties: the narrower field (a byte that a wider read only repeats), then the earlier one.
        return (score(a), -a.field.encoding.width, -a.field.part, -a.field.offset)
            > (score(b), -b.field.encoding.width, -b.field.part, -b.field.offset)
    }

    /// Every field of the samples' shared shape whose value is a line in the strip number.
    static func hypotheses(_ samples: [Sample], kind: StripKind, tried: Int) -> [FieldRule] {
        let first = samples[0]
        var parts: [PatternPart] = []
        var fields: [(FieldRef, [Int])] = []
        for (k, tok) in first.tokens.enumerated() {
            switch tok {
            case .number:
                parts.append(.number)
                let vs = samples.compactMap { s -> Int? in
                    if case .number(let v, _) = s.tokens[k] { return v } else { return nil }
                }
                fields.append((FieldRef(encoding: .decimal, part: k), vs))
            case .bytes(let b):
                let chunks = samples.compactMap { s -> [UInt8]? in
                    if case .bytes(let c) = s.tokens[k] { return c } else { return nil }
                }
                var mask: [UInt8?] = b
                var varying: [Int] = []
                for i in 0..<b.count where chunks.contains(where: { $0[i] != b[i] }) {
                    mask[i] = nil
                    varying.append(i)
                }
                parts.append(.bytes(mask))
                var tried: Set<FieldRef> = []
                for p in varying {
                    for e in FieldRef.Encoding.allCases where e != .decimal {
                        // Every start whose bytes cover p.
                        for start in max(0, p - e.width + 1)...p where start + e.width <= b.count {
                            let f = FieldRef(encoding: e, part: k, offset: start)
                            guard tried.insert(f).inserted else { continue }
                            fields.append((f, chunks.map { FieldRef.decode($0, at: start, e) }))
                        }
                    }
                }
            }
        }
        // A length is one in every sample: a strip index of 1 can look like one in a single message.
        let lens = samples.dropFirst().reduce(lengthPositions(first.message.bytes)) { $0.intersection(lengthPositions($1.message.bytes)) }
        parts = open(parts, tokens: first.tokens, lens: lens)
        let ns = samples.map(\.number)
        var out: [FieldRule] = []
        for (f, vs) in fields where vs.count == ns.count {
            guard let (scale, offset) = line(ns, vs) else { continue }
            // A wide field whose varying byte a narrower one explains adds nothing.
            var p = MessagePattern(channel: first.message.channel, parts: parts, whole: true)
            p = widen(p, around: f)
            out.append(FieldRule(pattern: p, field: f, maps: [ChannelMap(kind: kind, scale: scale, offset: offset)],
                                 confidence: Set(ns).count >= 3 ? .confirmed : .likely,
                                 explained: samples.count, tried: tried,
                                 evidence: samples.map { "\($0.number): " + $0.message.bytes.hex() }))
        }
        return out
    }

    /// The field's bytes in the pattern become "any byte": a byte that happened to match in every
    /// sample (a high byte that stays 0 for small numbers) must not stop a larger number matching.
    static func widen(_ p: MessagePattern, around f: FieldRef) -> MessagePattern {
        guard f.encoding != .decimal, case .bytes(var mask) = p.parts[f.part] else { return p }
        for i in f.offset..<min(mask.count, f.offset + f.encoding.width) {
            if f.encoding != .low7 && f.encoding != .lowNibble { mask[i] = nil }
        }
        var q = p
        q.parts[f.part] = .bytes(mask)
        return q
    }

    /// value = scale × n + offset for every pair, scale a whole number other than 0.
    static func line(_ ns: [Int], _ vs: [Int]) -> (Int, Int)? {
        guard ns.count == vs.count, ns.count >= 2 else { return nil }
        let pairs = Array(zip(ns, vs))
        guard let a = pairs.first, let b = pairs.first(where: { $0.0 != a.0 }) else { return nil }
        let dv = b.1 - a.1, dn = b.0 - a.0
        guard dv != 0, dv % dn == 0 else { return nil }
        let scale = dv / dn, offset = a.1 - scale * a.0
        // Two strips with one value, or values that don't sit on the line, and it isn't this field.
        guard pairs.allSatisfy({ $0.1 == scale * $0.0 + offset }) else { return nil }
        return (scale, offset)
    }

    // MARK: Names

    static func nameRule(_ renames: [StepRecord], messages: [WireMessage]) -> NameRule? {
        struct Hit { var number: Int; var message: WireMessage; var at: Int; var length: Int }
        var hits: [Hit] = []
        for r in renames {
            guard let marker = r.step.marker, let n = r.step.number else { continue }
            let window = messages.filter { $0.time >= r.start && $0.time <= r.end + 1 }
            let forms = [Array(marker.utf8), Array(marker.lowercased().utf8)]
            var found = false
            for m in window {
                for f in forms {
                    if let at = find(f, in: m.bytes) {
                        hits.append(Hit(number: n, message: m, at: at, length: f.count))
                        found = true
                        break
                    }
                }
                if found { break }      // the first (the desk's report; the app's echo comes later)
            }
        }
        guard !hits.isEmpty else { return nil }
        // Prefer what the desk sent.
        let fromDesk = hits.filter { $0.message.direction == .fromDesk }
        let use = fromDesk.isEmpty ? hits : fromDesk
        let first = use[0]
        let after = first.at + first.length
        var terminator: UInt8?
        var width: Int?
        if after < first.message.bytes.count {
            let t = first.message.bytes[after]
            if [0x00, 0x22, 0x27, 0x0A, 0x0D, 0x2C, 0x3B, 0x09].contains(t) { terminator = t }
            // Padding to a fixed width: two pad bytes or more, then more of the message.
            var j = after
            let b = first.message.bytes
            while j < b.count, b[j] == t, t == 0x20 || t == 0x00 { j += 1 }
            if (t == 0x20 || t == 0x00), j - after >= 2, j < b.count { width = j - first.at }
            if t == 0x20 && width == nil { terminator = nil }
        }
        // The prefix, shaped as the selection's patterns are.
        let prefixes = use.map { Array($0.message.bytes[0..<$0.at]) }
        let tokens = prefixes.map(Token.split)
        let sameShape = tokens.allSatisfy { Token.structure($0) == Token.structure(tokens[0]) }
            && use.allSatisfy { $0.message.channel == first.message.channel }
        let group = sameShape ? Array(zip(use, tokens)) : [(first, tokens[0])]
        var parts: [PatternPart] = []
        var fields: [(FieldRef, [Int])] = []
        for (k, tok) in group[0].1.enumerated() {
            switch tok {
            case .number:
                parts.append(.number)
                fields.append((FieldRef(encoding: .decimal, part: k), group.compactMap {
                    if case .number(let v, _) = $0.1[k] { return v } else { return nil }
                }))
            case .bytes(let b):
                let chunks = group.compactMap { g -> [UInt8]? in if case .bytes(let c) = g.1[k] { return c } else { return nil } }
                var mask: [UInt8?] = b
                for i in 0..<b.count where chunks.contains(where: { $0[i] != b[i] }) { mask[i] = nil }
                // Length fields grow with the name: only the bytes that matched in every sample
                // and aren't a length stay fixed. With one sample there is no telling, so the
                // last 4 bytes before the name stay open too.
                parts.append(.bytes(mask))
                for i in 0..<b.count where mask[i] == nil {
                    for e in [FieldRef.Encoding.u8, .u16be, .u16le] where i + e.width <= b.count {
                        fields.append((FieldRef(encoding: e, part: k, offset: i), chunks.map { FieldRef.decode($0, at: i, e) }))
                    }
                }
            }
        }
        // Frame and string lengths grow with the name: the marker names are all one length, so
        // they matched in every sample. Leave them open.
        let lens = group.dropFirst().reduce(lengthPositions(group[0].0.message.bytes).filter { $0 < group[0].0.at }) {
            $0.intersection(lengthPositions($1.0.message.bytes))
        }
        parts = open(parts, tokens: group[0].1, lens: lens)
        parts.append(.name(terminator: terminator, width: width))
        var field: FieldRef?
        var maps: [ChannelMap] = []
        let ns = group.map(\.0.number)
        if Set(ns).count >= 2 {
            for (f, vs) in fields where vs.count == ns.count {
                if let (s, o) = line(ns, vs) {
                    field = f
                    maps = [ChannelMap(kind: .input, scale: s, offset: o)]
                    break
                }
            }
        }
        let pattern = MessagePattern(channel: first.message.channel, parts: parts, whole: false)
        return NameRule(pattern: pattern, field: field, maps: maps,
                        confidence: Set(ns).count >= 3 && field != nil ? .confirmed : .likely,
                        evidence: use.map { "\($0.number): " + $0.message.bytes.hex(limit: 96) })
    }

    static func find(_ needle: [UInt8], in hay: [UInt8]) -> Int? {
        guard !needle.isEmpty, hay.count >= needle.count else { return nil }
        for i in 0...(hay.count - needle.count) where hay[i] == needle[0] {
            if hay[i..<(i + needle.count)].elementsEqual(needle) { return i }
        }
        return nil
    }

    // MARK: Summary

    static func flows(_ packets: [IPPacket], _ messages: [WireMessage], desk: IPv4) -> [FlowSummary] {
        let d = DeskDemux(desk: desk)
        var acc: [FlowKey: FlowSummary] = [:]
        for p in packets {
            guard let (f, dir) = d.classify(p) else { continue }
            var s = acc[f] ?? FlowSummary(flow: f, packetsFromDesk: 0, packetsToDesk: 0, bytesFromDesk: 0, bytesToDesk: 0,
                                          messagesFromDesk: 0, messagesToDesk: 0, opened: false, opening: [])
            if dir == .fromDesk { s.packetsFromDesk += 1; s.bytesFromDesk += p.payload.count }
            else { s.packetsToDesk += 1; s.bytesToDesk += p.payload.count }
            if p.syn && dir == .toDesk { s.opened = true }
            acc[f] = s
        }
        for m in messages {
            if m.direction == .fromDesk { acc[m.flow]?.messagesFromDesk += 1 }
            else {
                acc[m.flow]?.messagesToDesk += 1
                if acc[m.flow]?.opened == true, (acc[m.flow]?.opening.count ?? 9) < 5 { acc[m.flow]?.opening.append(m.bytes.hex()) }
            }
        }
        return acc.values.sorted { $0.flow < $1.flow }
    }

    static func notes(_ p: ConsoleProfile, records: [StepRecord], fresh: [String: [WireMessage]]) -> [String] {
        var n: [String] = []
        let selects = records.filter { $0.step.action == .select && !$0.skipped }
        if !selects.isEmpty && p.selection.isEmpty {
            let quiet = selects.filter { (fresh[$0.step.id] ?? []).isEmpty }.count
            n.append(quiet == selects.count
                ? "No SEL press changed what the desk sent. The desk may not report its selection to this app, or the app wasn't connected: try the cue steps, or another of the maker's apps."
                : "SEL presses changed what was sent, but no number in it followed the strip numbers. The messages are in the report: look for the strip in a form the wizard doesn't read (a bit mask, a name).")
        }
        if let r = p.selection.first, r.confidence == .likely {
            n.append("The selection rule rests on two strips only: run the wizard again with three or more inputs to confirm it.")
        }
        if records.contains(where: { $0.step.action == .rename && !$0.skipped }) && p.names.isEmpty {
            n.append("The new names weren't found in anything the desk or app sent. Names may be sent only when the app connects, or in a form other than ASCII text.")
        }
        if !p.flows.contains(where: \.opened) && p.flows.contains(where: { $0.flow.proto == .tcp }) {
            n.append("No connection was seen opening, so framing was guessed from packets. Reconnect the app during the Connect step to capture its start.")
        }
        for f in p.flows where f.opened && !f.opening.isEmpty && f.packetsFromDesk > 0 {
            n.append("To be answered on \(f.flow.proto.rawValue.uppercased()) \(f.flow.deskPort), the app first sent \(f.opening.count) message\(f.opening.count == 1 ? "" : "s") (in the report). Remora's follower only listens; a client of its own would have to send them, and Remora's read-only rule (AGENTS.md) would need each one checked first.")
            break
        }
        return n
    }
}
