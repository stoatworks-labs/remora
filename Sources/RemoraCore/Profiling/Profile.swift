import Foundation

/// The kinds of strip a profile maps, as the wizard asks for them.
public enum StripKind: String, Codable, CaseIterable, Hashable {
    case input, stereoIn, fxReturn, group, aux, mix, matrix, main

    public var title: String {
        switch self {
        case .input: return "Input"
        case .stereoIn: return "Stereo In"
        case .fxReturn: return "FX Return"
        case .group: return "Group"
        case .aux: return "Aux"
        case .mix: return "Mix"
        case .matrix: return "Matrix"
        case .main: return "Main"
        }
    }

    public func channel(_ n: Int) -> ConsoleChannel {
        switch self {
        case .input: return .input(n)
        case .stereoIn: return .stereo(n)
        case .fxReturn: return .fxReturn(n)
        case .group: return .group(n)
        case .aux: return .aux(n)
        case .mix: return .mix(n)
        case .matrix: return .matrix(n)
        case .main: return .main(n)
        }
    }
}

// MARK: Patterns

/// A message split into what it says in text (decimal numbers) and everything else (bytes).
enum Token: Equatable {
    case bytes([UInt8])
    case number(Int, digits: Int)

    /// Digit runs count as numbers only with printable text around them, so a byte that happens
    /// to be "3" in a binary header stays a byte.
    static func split(_ b: [UInt8]) -> [Token] {
        var out: [Token] = []
        var chunk: [UInt8] = []
        var i = 0
        func printable(_ x: UInt8) -> Bool { x >= 0x20 && x < 0x7F }
        func digit(_ x: UInt8) -> Bool { x >= 0x30 && x <= 0x39 }
        while i < b.count {
            if digit(b[i]) {
                var j = i
                while j < b.count, digit(b[j]) { j += 1 }
                let before = i == 0 || (printable(b[i - 1]) && !digit(b[i - 1]))
                let after = j == b.count || (printable(b[j]) || b[j] == 0 || b[j] == 0x0A || b[j] == 0x0D)
                let textAround = (i > 0 && printable(b[i - 1])) || (j < b.count && printable(b[j]))
                if before && after && textAround && j - i <= 18, let v = Int(String(decoding: b[i..<j], as: UTF8.self)) {
                    if !chunk.isEmpty { out.append(.bytes(chunk)); chunk = [] }
                    out.append(.number(v, digits: j - i))
                    i = j
                    continue
                }
                chunk += b[i..<j]
                i = j
                continue
            }
            chunk.append(b[i])
            i += 1
        }
        if !chunk.isEmpty { out.append(.bytes(chunk)) }
        return out
    }

    /// What two messages of one kind share: token kinds and the lengths of their byte runs.
    static func structure(_ t: [Token]) -> String {
        t.map { if case .bytes(let b) = $0 { return "b\(b.count)" } else { return "n" } }.joined(separator: ",")
    }
}

/// One piece of a message pattern.
public enum PatternPart: Codable, Hashable {
    /// Bytes in order; nil for a byte that varies.
    case bytes([UInt8?])
    /// A run of decimal digits.
    case number
    /// A name: up to `terminator` (excluded), or `width` bytes, or to the end. Padding (spaces,
    /// NULs) is trimmed.
    case name(terminator: UInt8?, width: Int?)
}

/// What a message of one kind looks like.
public struct MessagePattern: Codable, Hashable {
    public var channel: ChannelKey
    public var parts: [PatternPart]
    /// Whether the message must end where the pattern does (a name pattern reads its prefix only).
    public var whole: Bool

    public struct Match: Equatable {
        /// The bytes each `.bytes` part matched, by part index.
        public var chunks: [Int: [UInt8]] = [:]
        /// Each `.number` part's value, by part index.
        public var numbers: [Int: Int] = [:]
        public var name: String?
    }

    public func match(_ m: WireMessage) -> Match? {
        guard m.channel == channel else { return nil }
        return match(m.bytes)
    }

    public func match(_ b: [UInt8]) -> Match? {
        var r = Match()
        var i = 0
        for (k, part) in parts.enumerated() {
            switch part {
            case .bytes(let want):
                guard b.count - i >= want.count else { return nil }
                for (j, w) in want.enumerated() where w != nil && b[i + j] != w! { return nil }
                r.chunks[k] = Array(b[i..<(i + want.count)])
                i += want.count
            case .number:
                var j = i
                while j < b.count, b[j] >= 0x30, b[j] <= 0x39 { j += 1 }
                guard j > i, j - i <= 18, let v = Int(String(decoding: b[i..<j], as: UTF8.self)) else { return nil }
                r.numbers[k] = v
                i = j
            case .name(let term, let width):
                var j: Int
                if let width { j = min(b.count, i + width) }
                else if let term { j = b[i...].firstIndex(of: term) ?? b.count }
                else { j = b.count }
                let raw = b[i..<j].prefix { $0 != 0 }
                r.name = String(decoding: raw, as: UTF8.self).trimmingCharacters(in: .whitespaces)
                i = j
            }
        }
        if whole && i != b.count { return nil }
        return r
    }

    /// For the report: "45 45 56 54 ?? ?? 00 #… «name»".
    public var text: String {
        parts.map { p -> String in
            switch p {
            case .bytes(let b):
                return Self.show(b)
            case .number: return "#"
            case .name(let t, let w):
                if let w { return "«name: \(w) bytes»" }
                return t.map { String(format: "«name up to %02X»", $0) } ?? "«name»"
            }
        }.joined(separator: " ")
    }

    /// Bytes as text where they are text, hex where they aren't; "??" for a byte that varies.
    static func show(_ b: [UInt8?]) -> String {
        var out: [String] = []
        var text = ""
        func flush() { if !text.isEmpty { out.append("\"\(text)\""); text = "" } }
        for x in b {
            if let x, x >= 0x20, x < 0x7F, x != 0x22 { text.append(Character(UnicodeScalar(x))); continue }
            flush()
            out.append(x.map { String(format: "%02X", $0) } ?? "??")
        }
        flush()
        return out.joined(separator: " ")
    }
}

/// Where in a matched message a number is, and how it is written.
public struct FieldRef: Codable, Hashable, CustomStringConvertible {
    public enum Encoding: String, Codable, CaseIterable {
        /// A `.number` part: decimal text.
        case decimal
        case u8
        /// The low 7 bits (MIDI data).
        case low7
        /// The low 4 bits (a MIDI channel in a status byte).
        case lowNibble
        case u16be, u16le, u32be, u32le

        var width: Int {
            switch self {
            case .decimal: return 0
            case .u8, .low7, .lowNibble: return 1
            case .u16be, .u16le: return 2
            case .u32be, .u32le: return 4
            }
        }
    }

    public var encoding: Encoding
    /// The pattern part the field is in.
    public var part: Int
    /// For a binary field, its first byte within the part.
    public var offset: Int

    public init(encoding: Encoding, part: Int, offset: Int = 0) {
        self.encoding = encoding
        self.part = part
        self.offset = offset
    }

    public func value(_ m: MessagePattern.Match) -> Int? {
        if encoding == .decimal { return m.numbers[part] }
        guard let c = m.chunks[part], offset + encoding.width <= c.count else { return nil }
        return Self.decode(c, at: offset, encoding)
    }

    static func decode(_ c: [UInt8], at o: Int, _ e: Encoding) -> Int {
        switch e {
        case .decimal: return 0
        case .u8: return Int(c[o])
        case .low7: return Int(c[o] & 0x7F)
        case .lowNibble: return Int(c[o] & 0x0F)
        case .u16be: return Int(c[o]) << 8 | Int(c[o + 1])
        case .u16le: return Int(c[o + 1]) << 8 | Int(c[o])
        case .u32be: return Int(u32be(c, o))
        case .u32le: return Int(u32le(c, o))
        }
    }

    public var description: String {
        let piece = part == 0 ? "" : " of piece \(part + 1)"
        switch encoding {
        case .decimal: return "the decimal number in piece \(part + 1)"
        case .u8: return "byte \(offset)\(piece)"
        case .low7: return "byte \(offset)\(piece), low 7 bits"
        case .lowNibble: return "byte \(offset)\(piece), low 4 bits"
        default:
            let w = encoding.width
            return "bytes \(offset)–\(offset + w - 1)\(piece) (\(w * 8)-bit, \(encoding.rawValue.hasSuffix("be") ? "big" : "little")-endian)"
        }
    }
}

/// How a field's value gives a strip of one kind: value = scale × number + offset, numbers from 1.
public struct ChannelMap: Codable, Hashable {
    public var kind: StripKind
    public var scale: Int
    public var offset: Int
    /// The highest number of this kind, where kinds share one run of values (inputs, then mixes):
    /// the next kind starts after it. Nil: up to 512.
    public var limit: Int?

    public init(kind: StripKind, scale: Int, offset: Int, limit: Int? = nil) {
        self.kind = kind
        self.scale = scale
        self.offset = offset
        self.limit = limit
    }

    /// The strip's number, if the value is one of this kind's (1–512, or 1–`limit`).
    public func number(for value: Int) -> Int? {
        guard scale != 0 else { return nil }
        let d = value - offset
        guard d % scale == 0 else { return nil }
        let n = d / scale
        return (1...max(1, limit ?? 512)).contains(n) ? n : nil
    }

    public var formula: String {
        let s = scale == 1 ? "n" : (abs(scale) >= 4096 && scale > 0 && scale & (scale - 1) == 0
            ? "(n << \(scale.trailingZeroBitCount))" : "\(scale)·n")
        if offset == 0 { return s }
        return offset > 0 ? "\(s) + \(Self.num(offset))" : "\(s) − \(Self.num(-offset))"
    }

    static func num(_ v: Int) -> String { v >= 4096 ? String(format: "0x%X", v) : "\(v)" }
}

public enum Confidence: String, Codable, Comparable {
    /// Two samples: a line through two points always fits.
    case likely
    /// Three samples or more, all on one line.
    case confirmed

    public static func < (a: Confidence, b: Confidence) -> Bool { a == .likely && b == .confirmed }
}

/// A kind of message that says which strip: the selection or the cue.
public struct FieldRule: Codable, Hashable {
    public var pattern: MessagePattern
    public var field: FieldRef
    public var maps: [ChannelMap]
    public var confidence: Confidence
    /// How many steps it explained, of how many it was tried on.
    public var explained: Int
    public var tried: Int
    /// The messages it was read from, as hex, for the report.
    public var evidence: [String]

    /// The strip a message names, if it is this kind of message.
    public func channel(in m: WireMessage) -> ConsoleChannel? {
        guard let match = pattern.match(m), let v = field.value(match) else { return nil }
        for map in maps { if let n = map.number(for: v) { return map.kind.channel(n) } }
        return nil
    }
}

/// A kind of message that carries a strip's name.
public struct NameRule: Codable, Hashable {
    public var pattern: MessagePattern
    /// Where the strip's number is, if the samples said; nil when they didn't (one sample).
    public var field: FieldRef?
    public var maps: [ChannelMap]
    public var confidence: Confidence
    public var evidence: [String]

    public func name(in m: WireMessage) -> (ConsoleChannel?, String)? {
        guard let match = pattern.match(m), let name = match.name else { return nil }
        var ch: ConsoleChannel?
        if let field, let v = field.value(match) {
            for map in maps { if let n = map.number(for: v) { ch = map.kind.channel(n); break } }
            if ch == nil { return nil }
        }
        return (ch, name)
    }
}

/// What the capture showed of one flow.
public struct FlowSummary: Codable, Hashable {
    public var flow: FlowKey
    public var packetsFromDesk: Int
    public var packetsToDesk: Int
    public var bytesFromDesk: Int
    public var bytesToDesk: Int
    public var messagesFromDesk: Int
    public var messagesToDesk: Int
    /// Whether its opening was captured (the editor connected during the capture).
    public var opened: Bool
    /// The first messages the peer sent, as hex: what a client would have to say to be answered.
    public var opening: [String]
}

/// What one step of the wizard showed.
public struct StepFinding: Codable, Hashable {
    public var step: ProfileStep
    public var skipped: Bool
    /// Messages in the step that the quiet step never had.
    public var newMessages: Int
    /// What explains it, in words: "selection: Input 3", "nothing new".
    public var explained: String?
}

/// Framing as the profile file keeps it (a dictionary keyed by a struct is an array in JSON).
public struct ChannelFraming: Codable, Hashable {
    public var channel: ChannelKey
    public var framing: Framing
}

/// What console profiling found out about a desk: how to read its selection, cue and names off
/// the wire. Saved as profile.json beside the capture it came from.
public struct ConsoleProfile: Codable, Equatable {
    public static let currentFormat = 1

    public var format = ConsoleProfile.currentFormat
    public var make: String
    public var model: String
    public var host: String
    public var created: Date
    public var remoraVersion: String
    public var framings: [ChannelFraming]
    /// Best first. Each rule covers the strip kinds its maps list.
    public var selection: [FieldRule]
    public var cue: [FieldRule]
    public var names: [NameRule]
    /// Rules that fitted but lost to a better one, for the report.
    public var alternatives: [FieldRule]
    public var flows: [FlowSummary]
    public var steps: [StepFinding]
    public var notes: [String]

    public init(make: String, model: String, host: String, created: Date, remoraVersion: String) {
        self.make = make
        self.model = model
        self.host = host
        self.created = created
        self.remoraVersion = remoraVersion
        framings = []
        selection = []
        cue = []
        names = []
        alternatives = []
        flows = []
        steps = []
        notes = []
    }

    public var title: String { [make, model].filter { !$0.isEmpty }.joined(separator: " ") }

    public var framingMap: [ChannelKey: Framing] {
        Dictionary(framings.map { ($0.channel, $0.framing) }, uniquingKeysWith: { a, _ in a })
    }

    /// Whether Remora could follow the desk with it.
    public var follows: Bool { !selection.isEmpty || !cue.isEmpty }

    public static func load(from url: URL) throws -> ConsoleProfile {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try d.decode(ConsoleProfile.self, from: Data(contentsOf: url))
    }

    public func json() -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return (try? e.encode(self)) ?? Data()
    }

    /// What a message says, by this profile: the selection, the cue, or a name.
    public enum Reading: Equatable {
        case selected(ConsoleChannel)
        case cue(ConsoleChannel)
        case name(ConsoleChannel, String)
    }

    public func read(_ m: WireMessage) -> Reading? {
        for r in selection { if let ch = r.channel(in: m) { return .selected(ch) } }
        for r in cue { if let ch = r.channel(in: m) { return .cue(ch) } }
        for r in names { if let (ch, n) = r.name(in: m), let ch { return .name(ch, n) } }
        return nil
    }
}

extension Array where Element == UInt8 {
    /// "45 45 56 54 …", at most `limit` bytes.
    func hex(limit: Int = 64) -> String {
        let s = prefix(limit).map { String(format: "%02X", $0) }.joined(separator: " ")
        return count > limit ? s + " … (\(count) bytes)" : s
    }
}
