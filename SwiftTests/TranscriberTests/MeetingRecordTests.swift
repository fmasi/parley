import Testing
import Foundation
@testable import TranscriberCore

/// The library's read model (#152): what a person sees of a transcript — its visible lines, under the speaker the summary
/// shows, and the people who attended. It must never disagree with the summarizer, which already decides that for the
/// prompt (#269): one test holds the two to the same answer over a matrix of fixtures. Synthetic lines only, never a real
/// recording.
@Suite struct MeetingRecordTests {

    private let you = "Local Speaker 1", echo = "Local Speaker 2", them = "Remote Speaker 1"
    private let transcript = URL(fileURLWithPath: "/r/2026-01-05/100000-weekly.json")

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func line(_ speaker: String, _ source: String, _ text: String, at start: Double, for seconds: Double = 2,
                      _ flags: [String: Any] = [:]) -> [String: Any] {
        var segment: [String: Any] = ["start": start, "end": start + seconds, "speaker": speaker, "text": text]
        if !source.isEmpty { segment["source"] = source }
        return segment.merging(flags) { $1 }
    }

    /// One `metadata.echo_clusters` entry, as `EchoDeduplicator.ClusterVerdict.metadataDictionary` writes it.
    private func cluster(_ label: String, _ verdict: String = "echo") -> [String: Any] {
        ["label": label, "verdict": verdict, "track": "local", "chunk": 0, "segments": 2, "matched_segments": 1,
         "seconds": 7.0, "matched_seconds": 4.0, "matched_remote": [them: 4.0]]
    }

    /// A speaker-mode call: the user, the other side, and the other side's voice found as a second speaker on the
    /// microphone — one of its lines matched and flagged, one left visible.
    private func call(echoSpeaker: String? = nil) -> [[String: Any]] {
        let voice = echoSpeaker ?? echo
        return [
            line(them, "remote", "the budget is approved", at: 0, for: 4),
            line(voice, "local", "the budget is approved", at: 0.5, for: 4, ["echo": true]),
            line(you, "local", "good news", at: 5, for: 3),
            line(voice, "local", "half of both voices", at: 9, for: 3),
        ]
    }

    private func json(_ segments: [[String: Any]], _ metadata: [String: Any] = [:]) -> [String: Any] {
        ["metadata": metadata.merging(["recorded_at": "2026-01-05T10:00:00Z"]) { mine, _ in mine }, "segments": segments]
    }

    private func make(_ json: [String: Any], transcript: URL? = nil,
                      fileExists: (String) -> Bool = { _ in true }) throws -> MeetingRecord {
        try MeetingRecord.make(json: json, transcript: transcript ?? self.transcript, fileExists: fileExists, calendar: utc)
    }

    // MARK: - Identity

    @Test func theKeyAndNameComeFromTheTranscriptsPath() throws {
        let record = try make(json([line("Alice", "", "hi", at: 0)]))
        #expect(record.key.rawValue == "2026-01-05/100000-weekly")
        #expect(record.name == "weekly")
        #expect(record.title == "weekly")
        let unnamed = try make(json([line("Alice", "", "hi", at: 0)]), transcript: URL(fileURLWithPath: "/r/2026-01-05/100000.json"))
        #expect(unnamed.name == "")
        #expect(unnamed.title == "Unnamed recording")
    }

    @Test(arguments: ["/r/2026-01-05/session.json", "/r/elsewhere/100000.json", "/r/2026-01-05/100000.diag.coverage.json",
                      "/tmp/meeting.json"])
    func aFileThatIsNotARecordingsTranscriptIsRefused(_ path: String) {
        #expect(throws: MeetingRecord.ReadError.notARecording) {
            try make(json([line("Alice", "", "hi", at: 0)]), transcript: URL(fileURLWithPath: path))
        }
    }

    @Test func aDocumentWithoutASegmentListIsNotATranscript() {
        for document: [String: Any] in [["metadata": [:]], ["segments": "nope"], ["segments": [["start": 0.0], "a line"]],
                                        ["segments": NSNull()]] {
            #expect(throws: MeetingRecord.ReadError.notATranscript) { try make(document) }
        }
    }

    // MARK: - Visible lines

    /// Flagged lines — noise (`filtered`), echo, repeats (`duplicate`), and a line with no usable time — are kept in
    /// the record but are not what anybody said: they are counted, never shown.
    @Test func flaggedAndUntimedLinesAreHiddenAndCounted() throws {
        let segments: [[String: Any]] = [
            line("Alice", "", "kept one", at: 0),
            line("Alice", "", "noise", at: 2, ["filtered": true]),
            line("Bob", "", "echoed", at: 4, ["echo": true]),
            line("Bob", "", "repeat", at: 6, ["duplicate": true]),
            line("Bob", "", "no time", at: 8, ["time_unknown": true]),
            ["start": NSNull(), "end": NSNull(), "speaker": "Bob", "text": "null time", "time_unknown": true],
            ["start": "0", "end": 1.0, "speaker": "Bob", "text": "a string time"],
            line("Bob", "", "kept two", at: 10),
        ]
        let record = try make(json(segments))
        #expect(record.lines.map(\.text) == ["kept one", "kept two"])
        #expect(record.lines.map(\.ordinal) == [0, 7], "the ordinal is the line's index in the JSON, hidden lines included")
        #expect(record.hiddenLineCount == 6)
    }

    @Test func aLineCarriesItsTimesSourceAndText() throws {
        let record = try make(json([line(them, "remote", "hello there", at: 3.5, for: 1.25), ["start": 6.0, "end": 7.0, "speaker": "Ana"]]))
        #expect(record.lines == [
            MeetingRecord.Line(ordinal: 0, start: 3.5, end: 4.75, speaker: them, source: "remote", text: "hello there"),
            MeetingRecord.Line(ordinal: 1, start: 6, end: 7, speaker: "Ana", source: "", text: ""),
        ])
    }

    /// The echo voice's visible lines mix both people's words: they are shown under the channel's unattributed label.
    @Test func anEchoVoicesVisibleLineIsShownUnattributed() throws {
        let record = try make(json(call(), ["echo_clusters": [cluster(echo)]]))
        #expect(record.lines.map(\.speaker) == [them, you, "Local Unknown"])
        #expect(record.hiddenLineCount == 1)
    }

    @Test func theDurationIsTheLatestEndOfAnyLineFlaggedOrNot() throws {
        let record = try make(json([line("A", "", "a", at: 0, for: 5), line("A", "", "late noise", at: 60, for: 4, ["filtered": true]),
                                    ["start": NSNull(), "end": NSNull(), "speaker": "A", "text": "x", "time_unknown": true]]))
        #expect(record.durationSeconds == 64)
        #expect(try make(json([])).durationSeconds == 0)
        // Handed a dictionary, not parsed text: a non-finite end is hidden and says nothing about the duration.
        let infinite = try make(json([line("A", "", "a", at: 0, for: 5), ["start": 6.0, "end": Double.infinity, "speaker": "A", "text": "x"]]))
        #expect(infinite.durationSeconds == 5)
        #expect(infinite.hiddenLineCount == 1)
    }

    // MARK: - People

    @Test func peopleAreNeverUnattributedOrAnEchoVoice() throws {
        let segments = call() + [line("Local Unknown", "local", "mm-hm", at: 20), line("Remote Unknown", "remote", "sorry", at: 23),
                                 line("Unknown", "", "hm", at: 26), line("", "", "no speaker", at: 29)]
        let record = try make(json(segments, ["echo_clusters": [cluster(echo)]]))
        #expect(record.people.map(\.label) == [them, you])
    }

    @Test func aPersonsSecondsAddUpOverTheirVisibleLinesOnly() throws {
        let segments = [line("Ana", "remote", "one", at: 0, for: 2), line("Ana", "remote", "hidden", at: 3, for: 50, ["echo": true]),
                        line("Ana", "remote", "two", at: 10, for: 3.5), line("Marc", "local", "three", at: 20, for: 1)]
        let record = try make(json(segments))
        #expect(record.people == [
            MeetingRecord.Person(label: "Ana", isNamed: true, source: "remote", seconds: 5.5),
            MeetingRecord.Person(label: "Marc", isNamed: true, source: "local", seconds: 1),
        ])
    }

    /// A name the user gave speakers on both channels is one person, heard on both: no one channel is theirs.
    @Test func aPersonHeardOnBothChannelsHasNoSingleSource() throws {
        let record = try make(json([line("Robin", "local", "a", at: 0), line("Robin", "remote", "b", at: 3)]))
        #expect(record.people == [MeetingRecord.Person(label: "Robin", isNamed: true, source: "", seconds: 4)])
    }

    /// A pipeline label ("Remote Speaker 2") is somebody, not a name anybody gave.
    @Test func aPipelineLabelIsAPersonButNotANamedOne() throws {
        let record = try make(json([line(them, "remote", "a", at: 0), line("Speaker 3", "", "b", at: 3), line("Ana", "local", "c", at: 6)]))
        #expect(record.people.map(\.isNamed) == [false, false, true])
    }

    @Test func aBackwardsLineAddsNoNegativeTime() throws {
        let record = try make(json([["start": 5.0, "end": 3.0, "speaker": "Ana", "text": "odd"]]))
        #expect(record.people.first?.seconds == 0)
    }

    // MARK: - Date

    @Test func theStartIsTheRecordedTimeFractionalOrPlain() throws {
        let plain = try make(["metadata": ["recorded_at": "2026-01-05T09:30:00Z"], "segments": []])
        #expect(plain.startedAt == Date(timeIntervalSince1970: 1_767_605_400))
        let fractional = try make(["metadata": ["recorded_at": "2026-01-05T09:30:00.250Z"], "segments": []])
        #expect(fractional.startedAt == Date(timeIntervalSince1970: 1_767_605_400.25))
    }

    /// An older transcript without `recorded_at`: the day folder and the timestamp in its name, never the file's date or
    /// "now".
    @Test func withoutARecordedTimeTheStartComesFromTheDayAndTimestamp() throws {
        for metadata: [String: Any] in [[:], ["recorded_at": "yesterday"], ["recorded_at": 42]] {
            let record = try make(["metadata": metadata, "segments": []])
            #expect(record.startedAt == Date(timeIntervalSince1970: 1_767_607_200), "2026-01-05 10:00:00 UTC")
        }
        let noMetadata = try make(["segments": []])
        #expect(noMetadata.startedAt == Date(timeIntervalSince1970: 1_767_607_200))
    }

    @Test func aDayThatDoesNotExistHasNoStartRatherThanNow() throws {
        let record = try make(["segments": []], transcript: URL(fileURLWithPath: "/r/2026-02-30/100000.json"))
        #expect(record.startedAt == nil)
    }

    // MARK: - Metadata

    @Test func theLanguageIsTheTranscriptsWhenItStatesOne() throws {
        #expect(try make(["metadata": ["language": "de"], "segments": []]).language == "de")
        #expect(try make(["metadata": ["language": ""], "segments": []]).language == nil)
        #expect(try make(["segments": []]).language == nil)
    }

    @Test func theDisclosureIsTheBlockAsStoredWithEveryKey() throws {
        let assembled = TranscriptAssembler.assemble(
            segments: [LabeledSegment(start: 0, end: 1, speaker: "A", text: "hi", source: "")], audioPaths: [], outputFormat: "json",
            language: "en", numSpeakers: nil, diarization: false, dualStream: false)
        #expect(try make(assembled).disclosure
                == #"{"summary_generated":false,"transcript_transmitted":false,"transcript_transmitted_to":[]}"#)
        var metadata = assembled["metadata"] as? [String: Any] ?? [:]
        metadata["disclosure"] = ["transcript_transmitted": true, "agent_access": ["clients": ["Claude Desktop", "a/b"]]]
        #expect(try make(["metadata": metadata, "segments": []]).disclosure
                == #"{"agent_access":{"clients":["Claude Desktop","a/b"]},"transcript_transmitted":true}"#)
        #expect(try make(["metadata": ["disclosure": "yes"], "segments": []]).disclosure == nil)
        #expect(try make(["metadata": ["disclosure": ["airgapped"]], "segments": []]).disclosure == nil, "a list is not the block")
        // A block no JSON can hold (only a dictionary handed in can) is left out, never a crash.
        #expect(try make(["metadata": ["disclosure": ["at": Date()]], "segments": []]).disclosure == nil)
        #expect(try make(["segments": []]).disclosure == nil)
    }

    @Test func theAudioIsAskedOfTheInjectedFileCheckOnly() throws {
        let metadata: [String: Any] = ["audio_paths": ["/r/2026-01-05/100000-weekly.m4a"]]
        var asked: [String] = []
        let missing = try make(["metadata": metadata, "segments": []], fileExists: { asked.append($0); return false })
        #expect(missing.audio.status == .missing(all: true))
        #expect(asked.contains("/r/2026-01-05/100000-weekly.m4a"))
        #expect(try make(["metadata": metadata, "segments": []]).audio.status == .available)
        #expect(try make(["segments": []]).audio.status == .notListed)
    }

    @Test func theQualityLineIsTheCompletionNoticesForTheSameJSON() throws {
        let clean = json([line("A", "", "hi", at: 0)], ["capture_provenance": ["quality_anomaly_count": 0]])
        #expect(try make(clean).qualityLine == nil)
        #expect(try make(json([line("A", "", "hi", at: 0)])).qualityLine == "Capture quality not recorded",
                "no capture record is not a clean one")
        let compromised = json([line("A", "", "hi", at: 0)], [
            "capture_provenance": ["quality_anomaly_count": 2, "remote_coverage": ["status": "compromised"]]])
        let record = try make(compromised)
        #expect(record.qualityLine == CaptureQualityNotice.qualityLine(json: compromised))
        #expect(record.qualityLine == "Remote audio partly captured; 2 capture anomalies recorded; audio may be affected")
    }

    // MARK: - Pinned to the summarizer

    /// The fixture matrix both pins below read: every rule of `make`, each in a document of its own. A fixture without
    /// `recorded_at` is dated by the summarizer from the file instead, so the equivalence test leaves its date out.
    private var matrix: [(String, [String: Any])] {
        let provenance: [String: Any] = ["quality_anomaly_count": 0, "remote_coverage": ["status": "healthy"],
                                         "local_coverage": ["status": "healthy"]]
        return [
            ("single stream", json([line("Alice", "", "ship it", at: 0), line("Bob", "", "agreed", at: 3), line("Alice", "", "done", at: 6)])),
            ("flags", json([
                line("Alice", "", "kept", at: 0), line("Alice", "", "noise", at: 2, ["filtered": true]),
                line("Bob", "", "echoed", at: 4, ["echo": true]), line("Bob", "", "repeat", at: 6, ["duplicate": true]),
                line("Carol", "", "only hidden", at: 8, ["echo": true]), line("Bob", "", "kept too", at: 10)])),
            ("untimed", json([
                line("Alice", "", "timed", at: 0),
                ["start": NSNull(), "end": NSNull(), "speaker": "Dan", "text": "untimed", "time_unknown": true],
                line("Erin", "", "flag only", at: 4, ["time_unknown": true]),
                ["start": "1", "end": 2.0, "speaker": "Fay", "text": "string time"]])),
            ("echo voice", json(call(), ["echo_clusters": [cluster(echo)], "dual_stream": true])),
            ("echo voice and unknowns", json(call() + [line("Local Unknown", "local", "mm-hm", at: 20),
                                                       line("Remote Unknown", "remote", "sorry", at: 23)],
                                             ["echo_clusters": [cluster(echo)]])),
            ("renamed echo voice", json(call(echoSpeaker: "Dana"), ["echo_clusters": [cluster(echo)], "speaker_names": [echo: "Dana"]])),
            ("echo voice named like a person", json(
                call(echoSpeaker: "Robin").map { $0.merging(["speaker": $0["speaker"] as? String == you ? "Robin" : $0["speaker"]!]) { $1 } },
                ["echo_clusters": [cluster(echo)], "speaker_names": [echo: "Robin", you: "Robin"]])),
            ("echo voice on the other channel", json(call() + [line(echo, "remote", "the other channel", at: 20)],
                                                     ["echo_clusters": [cluster(echo)]])),
            ("kept cluster", json(call(), ["echo_clusters": [cluster(echo, "kept")]])),
            ("unknowns only", json([line("Unknown", "", "a", at: 0), line("", "", "b", at: 2), ["start": 4.0, "end": 5.0, "text": "c"]])),
            ("nothing visible", json([line("Alice", "", "noise", at: 0, ["filtered": true])])),
            ("empty", json([])),
            ("named people", json([line("Ana", "remote", "the plan", at: 0, for: 3), line("Marc", "local", "agreed", at: 4),
                                   line("Local Speaker 1", "local", "me too", at: 7), line("Ana", "remote", "good", at: 10, for: 1.5)],
                                  ["capture_provenance": provenance, "language": "en", "dual_stream": true,
                                   "recorded_at": "2026-01-05T09:58:30Z"])),
            ("capture compromised", json([line("Ana", "", "hi", at: 0)], ["capture_provenance": [
                "quality_anomaly_count": 2, "remote_coverage": ["status": "compromised"]]])),
            ("older transcript", ["metadata": ["language": "de", "audio_paths": ["/r/2026-01-05/100000-weekly.m4a", "/r/gone.m4a"]],
                                  "segments": [line("Ana", "", "hallo", at: 0), line("Bo", "", "ja", at: 3)]]),
            ("audio removed", json([line("Ana", "", "hi", at: 0)], [
                "capture_provenance": provenance, "audio_paths": ["/r/gone.m4a"], "audio_removed": ["files": ["/r/gone.m4a"]],
                "disclosure": ["summary_generated": true, "transcript_transmitted": true,
                               "transcript_transmitted_to": ["remote (example.com)"]]])),
        ]
    }

    /// Audio files whose path says "gone" are not on disk.
    private let someAudioGone: (String) -> Bool = { !$0.contains("gone") }

    /// Every fixture of the matrix gives the same lines, speakers, participants and duration from `MeetingRecord` as from
    /// the summarizer's own parse (and the same date, where `recorded_at` gives one). The summarizer keeps its parse until
    /// #160 folds the two: this is what keeps them one rule meanwhile.
    @Test func theRecordAndTheSummarizerSeeTheSameMeeting() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("record-\(UUID().uuidString)/2026-01-05")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let url = folder.appendingPathComponent("100000-weekly.json")
        for (name, document) in matrix {
            try JSONSerialization.data(withJSONObject: document).write(to: url)
            let (segments, metadata) = try MeetingSummarizer.parseTranscriptForTesting(at: url)
            let record = try MeetingRecord.make(json: document, transcript: url, fileExists: someAudioGone, calendar: utc)
            #expect(record.lines.map(\.speaker) == segments.map(\.speaker), "\(name): speakers")
            #expect(record.lines.map(\.text) == segments.map(\.text), "\(name): text")
            #expect(record.lines.map(\.source) == segments.map(\.source), "\(name): sources")
            #expect(record.lines.map(\.start) == segments.map(\.start), "\(name): starts")
            #expect(record.lines.map(\.end) == segments.map(\.end), "\(name): ends")
            #expect(record.people.map(\.label) == metadata.speakers, "\(name): participants")
            #expect(record.durationSeconds == metadata.durationSeconds, "\(name): duration")
            if (document["metadata"] as? [String: Any])?["recorded_at"] != nil {
                #expect(record.startedAt == metadata.date, "\(name): date")
            }
            let raw = document["segments"] as? [Any] ?? []
            #expect(record.hiddenLineCount == raw.count - segments.count, "\(name): hidden")
        }
    }

    // MARK: - Rules version

    /// Everything `make` derives — what is visible, under which speaker, who is a person, the duration, the start, the
    /// quality line, the audio, the language and the disclosure — over the whole matrix, under the version that names
    /// those rules. The index re-reads every meeting it read under an older version, so a rule change (here or in a rule
    /// `make` calls: `promptSpeaker`, `CaptureQualityNotice`, `RecordingAudioAvailability`) that does not bump
    /// `rulesVersion` would leave stale rows behind: this fails until the version is bumped and the new snapshot recorded
    /// beside it.
    @Test func theRulesVersionNamesTheseRules() throws {
        let snapshot = try matrix.map { name, fixture -> String in
            let record = try MeetingRecord.make(json: fixture, transcript: transcript, fileExists: someAudioGone, calendar: utc)
            let lines = record.lines.map { "\($0.ordinal):\($0.speaker)" }.joined(separator: ",")
            let people = record.people.map { "\($0.label)\($0.isNamed ? "+" : "-")\($0.source)@\($0.seconds)" }.joined(separator: ",")
            return "\(name): [\(lines)] [\(people)] hidden=\(record.hiddenLineCount) duration=\(record.durationSeconds)"
                + " start=\(record.startedAt.map { "\($0.timeIntervalSince1970)" } ?? "nil") language=\(record.language ?? "nil")"
                + " quality=\(record.qualityLine ?? "nil") audio=\(record.audio.storageForm) disclosure=\(record.disclosure ?? "nil")"
                + (record.screenshots.isEmpty && record.marks.isEmpty ? "" :
                    " shots=\(record.screenshots.map { "\($0.number)@\($0.line.map(String.init) ?? "-")" }) marks=\(record.marks.map { "\($0.number)@\($0.line.map(String.init) ?? "-")" })")
        }.joined(separator: "\n")
        // 2 (#209) adds the screenshots and marks; the matrix holds none, so its lines read as under 1.
        let recorded: [Int: String] = [
            1: Self.rulesOneSnapshot,
            2: Self.rulesOneSnapshot,
        ]
        #expect(snapshot == recorded[MeetingRecord.rulesVersion],
                "a rule of MeetingRecord.make changed: bump MeetingRecord.rulesVersion and record the new snapshot under it:\n\(snapshot)")
    }

    /// Screenshots and marks are placed on the visible line they fall in, a hidden line never (#209).
    @Test func screenshotsAndMarksSitOnTheirVisibleLines() throws {
        let json: [String: Any] = [
            "segments": [
                ["start": 0.0, "end": 4.0, "speaker": "Ana", "text": "hello"],
                ["start": 4.0, "end": 8.0, "speaker": "Ana", "text": "echo", "echo": true],
                ["start": 8.0, "end": 12.0, "speaker": "Bo", "text": "there"],
            ],
            "metadata": ["screenshots": ["version": 1, "items": [
                ["n": 1, "file": "x.shot-001.heic", "offset_seconds": 5.0, "app": "us.zoom.xos", "time_source": "clock"],
                ["n": 2, "file": "x.shot-002.heic", "time_source": "unplaced"],
            ]], "marks": [["n": 1, "offset_seconds": 9.0]]],
        ]
        let record = try MeetingRecord.make(json: json, transcript: transcript, fileExists: { _ in true }, calendar: utc)
        #expect(record.screenshots.map(\.line) == [0, nil], "the hidden line 1 is skipped; unplaced has no line")
        #expect(record.screenshots.first?.appDisplayName == "Zoom")
        #expect(record.marks.map(\.line) == [2])
    }

    static let rulesOneSnapshot = """
            single stream: [0:Alice,1:Bob,2:Alice] [Alice+@4.0,Bob+@2.0] hidden=0 duration=8.0 start=1767607200.0 language=nil quality=Capture quality not recorded audio=not_listed: disclosure=nil
            flags: [0:Alice,5:Bob] [Alice+@2.0,Bob+@2.0] hidden=4 duration=12.0 start=1767607200.0 language=nil quality=Capture quality not recorded audio=not_listed: disclosure=nil
            untimed: [0:Alice] [Alice+@2.0] hidden=3 duration=6.0 start=1767607200.0 language=nil quality=Capture quality not recorded audio=not_listed: disclosure=nil
            echo voice: [0:Remote Speaker 1,2:Local Speaker 1,3:Local Unknown] [Remote Speaker 1-remote@4.0,Local Speaker 1-local@3.0] hidden=1 duration=12.0 start=1767607200.0 language=nil quality=It looks like part of the other side's voice came through your microphone, and 1 line is marked as echo (headphones avoid this); capture quality not recorded audio=not_listed: disclosure=nil
            echo voice and unknowns: [0:Remote Speaker 1,2:Local Speaker 1,3:Local Unknown,4:Local Unknown,5:Remote Unknown] [Remote Speaker 1-remote@4.0,Local Speaker 1-local@3.0] hidden=1 duration=25.0 start=1767607200.0 language=nil quality=It looks like part of the other side's voice came through your microphone, and 1 line is marked as echo (headphones avoid this); capture quality not recorded audio=not_listed: disclosure=nil
            renamed echo voice: [0:Remote Speaker 1,2:Local Speaker 1,3:Local Unknown] [Remote Speaker 1-remote@4.0,Local Speaker 1-local@3.0] hidden=1 duration=12.0 start=1767607200.0 language=nil quality=It looks like part of the other side's voice came through your microphone, and 1 line is marked as echo (headphones avoid this); capture quality not recorded audio=not_listed: disclosure=nil
            echo voice named like a person: [0:Remote Speaker 1,2:Robin,3:Robin] [Remote Speaker 1-remote@4.0,Robin+local@6.0] hidden=1 duration=12.0 start=1767607200.0 language=nil quality=It looks like part of the other side's voice came through your microphone, and 1 line is marked as echo (headphones avoid this); capture quality not recorded audio=not_listed: disclosure=nil
            echo voice on the other channel: [0:Remote Speaker 1,2:Local Speaker 1,3:Local Unknown,4:Local Speaker 2] [Remote Speaker 1-remote@4.0,Local Speaker 1-local@3.0,Local Speaker 2-remote@2.0] hidden=1 duration=22.0 start=1767607200.0 language=nil quality=It looks like part of the other side's voice came through your microphone, and 1 line is marked as echo (headphones avoid this); capture quality not recorded audio=not_listed: disclosure=nil
            kept cluster: [0:Remote Speaker 1,2:Local Speaker 1,3:Local Speaker 2] [Remote Speaker 1-remote@4.0,Local Speaker 1-local@3.0,Local Speaker 2-local@3.0] hidden=1 duration=12.0 start=1767607200.0 language=nil quality=Capture quality not recorded audio=not_listed: disclosure=nil
            unknowns only: [0:Unknown,1:,2:] [] hidden=0 duration=5.0 start=1767607200.0 language=nil quality=Capture quality not recorded audio=not_listed: disclosure=nil
            nothing visible: [] [] hidden=1 duration=2.0 start=1767607200.0 language=nil quality=No speech was transcribed; capture quality not recorded audio=not_listed: disclosure=nil
            empty: [] [] hidden=0 duration=0.0 start=1767607200.0 language=nil quality=No speech was transcribed; capture quality not recorded audio=not_listed: disclosure=nil
            named people: [0:Ana,1:Marc,2:Local Speaker 1,3:Ana] [Ana+remote@4.5,Marc+local@2.0,Local Speaker 1-local@2.0] hidden=0 duration=11.5 start=1767607110.0 language=en quality=nil audio=not_listed: disclosure=nil
            capture compromised: [0:Ana] [Ana+@2.0] hidden=0 duration=2.0 start=1767607200.0 language=nil quality=Remote audio partly captured; 2 capture anomalies recorded; audio may be affected audio=not_listed: disclosure=nil
            older transcript: [0:Ana,1:Bo] [Ana+@2.0,Bo+@2.0] hidden=0 duration=5.0 start=1767607200.0 language=de quality=Capture quality not recorded audio=missing_part: disclosure=nil
            audio removed: [0:Ana] [Ana+@2.0] hidden=0 duration=2.0 start=1767607200.0 language=nil quality=nil audio=removed_all: disclosure={"summary_generated":true,"transcript_transmitted":true,"transcript_transmitted_to":["remote (example.com)"]}
            """
}
