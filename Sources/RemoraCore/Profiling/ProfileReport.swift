import Foundation

/// report.md: what the wizard found, for a person, and for docs/PROTOCOL.md once it has been
/// checked on the desk.
public enum ProfileReport {
    public static func markdown(_ p: ConsoleProfile) -> String {
        var s = ""
        func line(_ t: String = "") { s += t + "\n" }
        let date = ISO8601DateFormatter().string(from: p.created)
        line("# Console profile: \(p.title.isEmpty ? p.host : p.title)")
        line()
        line("Captured from \(p.host) on \(date) by Remora \(p.remoraVersion)'s profiling wizard. Remora only listened: it sent the desk nothing.")
        line()
        line("**Summary:** " + summary(p))
        line()
        line("Everything here is inferred from one capture. Check it on the desk before relying on it, and add what holds to docs/PROTOCOL.md with the desk's firmware and the date (AGENTS.md: no new console fact without a capture).")
        line()

        line("## Selection")
        line()
        rules(p.selection, into: &s, none: "Not found.")
        line("## Cue")
        line()
        rules(p.cue, into: &s, none: p.steps.contains { $0.step.action == .cue && !$0.skipped } ? "Not found." : "Not tried.")
        line("## Names")
        line()
        if p.names.isEmpty {
            line(p.steps.contains { $0.step.action == .rename && !$0.skipped } ? "Not found." : "Not tried.")
            line()
        }
        for r in p.names {
            line("- Channel: \(r.pattern.channel)")
            line("- Pattern: `\(r.pattern.text)`")
            if let f = r.field, let m = r.maps.first {
                line("- Strip number: \(f), value = \(m.formula) for \(m.kind.title) n")
            } else {
                line("- Strip number: not found (one rename only, or it isn't in the message)")
            }
            line("- Samples:")
            for e in r.evidence { line("  - `\(e)`") }
            line()
        }

        line("## Steps")
        line()
        line("| Step | New messages | Explained by |")
        line("|---|---|---|")
        for f in p.steps {
            line("| \(f.step.instruction) | \(f.skipped ? "skipped" : String(f.newMessages)) | \(f.explained ?? (f.skipped ? "" : "—")) |")
        }
        line()

        line("## Traffic")
        line()
        line("| Flow | From the desk | To the desk | Opening seen |")
        line("|---|---|---|---|")
        for f in p.flows {
            line("| \(f.flow) | \(f.packetsFromDesk) packets, \(f.bytesFromDesk) B, \(f.messagesFromDesk) msgs | \(f.packetsToDesk) packets, \(f.bytesToDesk) B, \(f.messagesToDesk) msgs | \(f.opened ? "yes" : "no") |")
        }
        line()
        if !p.framings.isEmpty {
            line("Framing:")
            line()
            for f in p.framings { line("- \(f.channel): \(f.framing)") }
            line()
        }
        let openings = p.flows.filter { !$0.opening.isEmpty }
        if !openings.isEmpty {
            line("What each client sent first (what a client of Remora's own would have to send, each message checked against AGENTS.md's read-only rule first):")
            line()
            for f in openings {
                line("- \(f.flow):")
                for o in f.opening { line("  - `\(o)`") }
            }
            line()
        }

        if !p.alternatives.isEmpty {
            line("## Other fits")
            line()
            line("Rules that also explained the presses but scored lower. If the best one fails on the desk, one of these may be it.")
            line()
            for r in p.alternatives.prefix(8) { line("- \(ruleLine(r))") }
            line()
        }

        if !p.notes.isEmpty {
            line("## Notes")
            line()
            for n in p.notes { line("- \(n)") }
            line()
        }
        return s
    }

    public static func summary(_ p: ConsoleProfile) -> String {
        var parts: [String] = []
        if !p.selection.isEmpty {
            let kinds = p.selection.flatMap { r in r.maps.map { "\($0.kind.title) (\(r.confidence.rawValue))" } }
            parts.append("selection found for " + kinds.joined(separator: ", "))
        } else {
            parts.append("no selection")
        }
        if !p.cue.isEmpty { parts.append("cue found") }
        parts.append(p.names.isEmpty ? "no names" : "names found")
        return parts.joined(separator: "; ") + "."
    }

    static func ruleLine(_ r: FieldRule) -> String {
        let maps = r.maps.map { "\($0.kind.title) n → \($0.formula)" }.joined(separator: "; ")
        return "\(r.pattern.channel): \(r.field), \(maps) (\(r.confidence.rawValue), \(r.explained) of \(r.tried) steps) — `\(r.pattern.text)`"
    }

    static func rules(_ rs: [FieldRule], into s: inout String, none: String) {
        if rs.isEmpty { s += none + "\n\n"; return }
        for r in rs {
            s += "- **\(r.maps.map(\.kind.title).joined(separator: ", "))** (\(r.confidence.rawValue), \(r.explained) of \(r.tried) steps)\n"
            s += "  - Channel: \(r.pattern.channel)\n"
            s += "  - Pattern: `\(r.pattern.text)`\n"
            s += "  - Strip number: \(r.field); " + r.maps.map { "value = \($0.formula) for \($0.kind.title) n" }.joined(separator: "; ") + "\n"
            s += "  - Samples:\n"
            for e in r.evidence { s += "    - `\(e)`\n" }
        }
        s += "\n"
    }
}
