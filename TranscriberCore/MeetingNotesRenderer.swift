import Foundation

/// Text from a model, made safe for one Markdown line (zero-setup summaries §4.4): whitespace runs and
/// line breaks become one space, and what would open a heading, a quote, a list, a code fence or an HTML
/// comment at its start is dropped, so transcript content repeated by the model can never forge a section
/// or a banner, or swallow the rest of the file.
enum NotesText {
    static func oneLine(_ text: String) -> String {
        var s = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        while true {
            if s.hasPrefix(">") {
                s = String(s.dropFirst())
            } else if s.hasPrefix("```") || s.hasPrefix("~~~") {
                // A fence would turn the rest of the file into code.
                s = String(s.drop(while: { $0 == "`" || $0 == "~" }))
            } else if s.hasPrefix("<!--") {
                // An HTML comment would hide the rest of the file.
                s = String(s.dropFirst(4))
            } else if let marker = s.first, "#-*+".contains(marker) {
                // A `#` run, or a list marker, opens a block only when a space or the end follows it.
                let run = marker == "#" ? s.prefix(while: { $0 == "#" }) : s.prefix(1)
                let rest = s.dropFirst(run.count)
                guard rest.isEmpty || rest.first == " " else { break }
                s = String(rest)
            } else {
                break
            }
            s = s.trimmingCharacters(in: .whitespaces)
        }
        return s
    }

    /// `hh:mm:ss`, or `--:--:--` for a time no recording has (never a trap on a corrupt value).
    static func timestamp(_ seconds: Double) -> String? {
        guard seconds.isFinite, seconds >= 0, seconds < 3_153_600_000 else { return nil }
        let total = Int(seconds)
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

    static let unknownTime = "--:--:--"
}

/// The on-device route's Markdown body (zero-setup summaries §2.2): the banners Parley writes itself, the
/// suggested title, a byline, then the sections in the endpoint prompt's order. Every decision, action
/// item and open question ends with its first cited line's time. The capture banner and the source line
/// are `MeetingSummarizer`'s, around this body, as on the endpoint route.
public enum MeetingNotesRenderer {
    public struct Byline: Equatable, Sendable {
        public let modelName: String
        public let durationSeconds: Double
        public let speakers: [String]

        public init(modelName: String, durationSeconds: Double, speakers: [String]) {
            self.modelName = modelName
            self.durationSeconds = durationSeconds
            self.speakers = speakers
        }
    }

    static let overviewFailedBanner = "> ⚠️ The overview could not be written.\n\n"

    static func partialBanner(_ ranges: [SummaryTimeRange]) -> String {
        let spans = ranges.map { "\(time($0.start))–\(time($0.end))" }.joined(separator: ", ")
        return "> ⚠️ Part of this meeting could not be summarised: \(spans).\n\n"
    }

    public static func render(_ notes: MeetingNotes, byline: Byline) -> String {
        var out = ""
        if notes.partial { out += partialBanner(notes.failedRanges) }
        if notes.overviewFailed { out += overviewFailedBanner }

        let title = notes.overview.map { NotesText.oneLine($0.title) } ?? ""
        if !title.isEmpty { out += "# \(title)\n" }
        var facts = ["Summary written on this Mac (\(NotesText.oneLine(byline.modelName)))", duration(byline.durationSeconds)]
        let people = byline.speakers.map(NotesText.oneLine).filter { !$0.isEmpty }
        if !people.isEmpty { facts.append(people.joined(separator: ", ")) }
        out += "*\(facts.joined(separator: " · "))*\n"

        func section(_ heading: String, _ body: [String]) {
            guard !body.isEmpty else { return }
            out += "\n### \(heading)\n" + body.map { $0 + "\n" }.joined()
        }

        let summary = notes.overview.map { NotesText.oneLine($0.summary) } ?? ""
        if !summary.isEmpty {
            section("Summary", [summary])
        } else if notes.chunksTotal == 0 {
            section("Summary", ["Nothing was said in this recording."])
        } else if notes.nothingToNote {
            section("Summary", ["Nothing to note: no decisions, action items or open questions."])
        } else {
            section("Summary", notes.gists.map { "- \(NotesText.oneLine($0))" })
        }

        section("Decisions", notes.decisions.map { item in
            "- **Decision:** \(NotesText.oneLine(item.text))\(peopleSuffix(item.people)) [\(time(of: item.lines, in: notes))]"
        })
        section("Action Items", notes.actions.map { item in
            let owner = item.owner.map(NotesText.oneLine).flatMap { $0.isEmpty ? nil : $0 } ?? "Unassigned"
            let deadline = item.deadline.map(NotesText.oneLine).flatMap { $0.isEmpty ? nil : " — by \($0)" } ?? ""
            return "- [ ] **\(owner)** to \(NotesText.oneLine(item.task))\(deadline) [\(time(of: item.lines, in: notes))]"
        })
        section("Discussion", (notes.overview?.topics ?? []).map(NotesText.oneLine).filter { !$0.isEmpty }.map { "- \($0)" })
        section("Open Questions", notes.openQuestions.map { item in
            "- \(NotesText.oneLine(item.text)) [\(time(of: item.lines, in: notes))]"
        })
        return out
    }

    private static func peopleSuffix(_ people: [String]) -> String {
        let names = people.map(NotesText.oneLine).filter { !$0.isEmpty }
        return names.isEmpty ? "" : " (\(names.joined(separator: ", ")))"
    }

    /// The time of the first cited line that has a usable one.
    private static func time(of lines: [Int], in notes: MeetingNotes) -> String {
        for line in lines {
            if let start = notes.lineStarts[line], let stamp = NotesText.timestamp(start) { return stamp }
        }
        return NotesText.unknownTime
    }

    private static func time(_ seconds: Double) -> String { NotesText.timestamp(seconds) ?? NotesText.unknownTime }

    /// "48 min", "1 h 15 min", "under 1 min"; "?" for a duration no recording has.
    static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < 3_153_600_000 else { return "?" }
        let minutes = Int((seconds / 60).rounded())
        if seconds < 60 { return "under 1 min" }
        if minutes < 60 { return "\(minutes) min" }
        return minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
    }
}
