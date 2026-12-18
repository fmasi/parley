import AVFoundation
import CryptoKit
import Foundation
import Testing
@testable import TranscriberCore

/// Extracting a voice print from a finished transcript and its audio (#68, spec §4.3, recipe 1).
/// A fake embedder and built transcripts only: the audio is constant-valued sections, so the mean of
/// a span says which part of which file and channel was read.
@Suite struct SpeakerPrintExtractorTests {

    static let dimension = 8
    static let identity = VoiceprintModelIdentity(provider: "test", revision: "r1", digest: "abc", dimension: dimension, recipe: 0)

    static let remote1 = SpeakerRow(track: SpeakerRow.remoteTrack, label: "Remote Speaker 1")
    static let remote2 = SpeakerRow(track: SpeakerRow.remoteTrack, label: "Remote Speaker 2")
    static let local1 = SpeakerRow(track: SpeakerRow.localTrack, label: "Local Speaker 1")
    static let local2 = SpeakerRow(track: SpeakerRow.localTrack, label: "Local Speaker 2")

    // MARK: - Fixtures

    /// A direction for a sample level: level 0 is axis 0, level 1 is axis 1, between them a turn.
    static func direction(_ level: Float) -> [Float] {
        var v = [Float](repeating: 0, count: dimension)
        v[0] = cos(level * .pi / 2)
        v[1] = sin(level * .pi / 2)
        return v
    }

    /// Embeds each span as the direction of its mean level, and records what it was asked.
    final class FakeEmbedder: SpeakerEmbedding, @unchecked Sendable {
        private let lock = NSLock()
        private var _identityCalls = 0
        private var _embeds: [(samples: Int, spans: [Range<TimeInterval>])] = []
        var identityError: Error?
        var embedError: Error?
        var identityValue = SpeakerPrintExtractorTests.identity
        /// Replaces the vectors of a call, to return a wrong count, length or a vector with no direction.
        var rewrite: (@Sendable ([[Float]]) -> [[Float]])?
        /// Scales span `i`'s vector by `1 + i * growth`: the seam does not promise unit vectors.
        var growth: Float = 0

        var identityCalls: Int { lock.withLock { _identityCalls } }
        var embeds: [(samples: Int, spans: [Range<TimeInterval>])] { lock.withLock { _embeds } }

        func embeddingIdentity() async throws -> VoiceprintModelIdentity {
            lock.withLock { _identityCalls += 1 }
            if let identityError { throw identityError }
            return identityValue
        }

        func embed(audio: [Float], spans: [Range<TimeInterval>]) async throws -> [[Float]] {
            lock.withLock { _embeds.append((audio.count, spans)) }
            if let embedError { throw embedError }
            let vectors = spans.enumerated().map { index, span -> [Float] in
                let from = max(0, Int(span.lowerBound * 16_000)), to = min(audio.count, Int(span.upperBound * 16_000))
                let mean = to > from ? audio[from..<to].reduce(0, +) / Float(to - from) : 0
                let scale = 1 + Float(index) * growth
                return SpeakerPrintExtractorTests.direction(mean).map { $0 * scale }
            }
            return rewrite?(vectors) ?? vectors
        }
    }

    /// A reader that hands back a level per file name, and counts its reads.
    /// Whole samples only, so a span's length is its seconds give or take a sample.
    final class FakeAudio: SpeakerSpanAudioReading, @unchecked Sendable {
        private let lock = NSLock()
        private var _reads: [SpeakerSampleLocation] = []
        var levels: [String: Float] = [:]
        var failing: Set<String> = []
        /// Files whose reads succeed and hold nothing.
        var empty: Set<String> = []
        var reads: [SpeakerSampleLocation] { lock.withLock { _reads } }

        func samples(at location: SpeakerSampleLocation) throws -> [Float] {
            lock.withLock { _reads.append(location) }
            let name = location.url.lastPathComponent
            if failing.contains(name) { throw CocoaError(.fileReadNoSuchFile) }
            if empty.contains(name) { return [] }
            return [Float](repeating: levels[name] ?? 0, count: Int((location.end - location.start) * 16_000))
        }
    }

    struct Boom: Error {}

    final class Folder {
        let url: URL
        init() throws {
            url = FileManager.default.temporaryDirectory.appendingPathComponent("spk-extract-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        deinit { try? FileManager.default.removeItem(at: url) }
    }

    /// A WAV of constant-level sections: `sections[i]` is (seconds, one level per channel).
    static func writeWav(_ url: URL, sampleRate: Double = 16_000, sections: [(seconds: Double, levels: [Float])]) throws {
        let channels = AVAudioChannelCount(sections.first?.levels.count ?? 1)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: channels, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        for section in sections {
            let frames = AVAudioFrameCount(section.seconds * sampleRate)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
            buffer.frameLength = frames
            for channel in 0..<Int(channels) {
                for i in 0..<Int(frames) { buffer.floatChannelData![channel][i] = section.levels[channel] }
            }
            try file.write(from: buffer)
        }
    }

    static func line(
        _ speaker: String, _ source: String?, _ start: Double, _ end: Double, flag: String? = nil
    ) -> [String: Any] {
        var segment: [String: Any] = ["speaker": speaker, "start": start, "end": end, "text": "words"]
        if let source { segment["source"] = source }
        if let flag { segment[flag] = true }
        return segment
    }

    /// Chunk archives that exist and hold no audio: with `chunk_durations` stamped, a span is placed
    /// without opening them (the locator only checks they are there), and `FakeAudio` does the reading.
    static let placeholders: Folder = {
        let folder = try! Folder()
        for name in ["system", "a", "b", "c"] {
            try! Data().write(to: folder.url.appendingPathComponent("\(name).m4a"))
        }
        return folder
    }()

    static func chunk(_ name: String) -> URL { placeholders.url.appendingPathComponent("\(name).m4a") }

    /// - Parameter audio: nil is one archive of 10,000 s, `system.m4a`.
    static func transcript(
        _ segments: [[String: Any]], audio: [URL]? = nil,
        diarization: Bool = true, metadata extra: [String: Any] = [:]
    ) -> [String: Any] {
        var metadata: [String: Any] = ["audio_paths": (audio ?? [chunk("system")]).map(\.path), "diarization": diarization]
        if audio == nil { metadata["chunk_durations"] = [10_000.0] }
        metadata.merge(extra) { _, new in new }
        return ["segments": segments, "metadata": metadata]
    }

    /// Lines of `seconds` each, one after another from `start` with a gap between them.
    static func lines(_ speaker: String, _ source: String, from start: Double, count: Int, seconds: Double, gap: Double = 1) -> [[String: Any]] {
        (0..<count).map { i in
            let s = start + Double(i) * (seconds + gap)
            return line(speaker, source, s, s + seconds)
        }
    }

    static func total(_ spans: [SpeakerPrintExtractor.Span]?) -> Double { (spans ?? []).reduce(0) { $0 + $1.seconds } }

    // MARK: - The plan (pure)

    @Test func anUndiarizedTranscriptPlansNothing() {
        let json = Self.transcript(Self.lines("Remote Speaker 1", "remote", from: 0, count: 5, seconds: 8), diarization: false)
        let plan = SpeakerPrintExtractor.plan(json: json)
        #expect(!plan.isDiarized)
        #expect(plan.spans.isEmpty)
        #expect(plan.rows.isEmpty)
    }

    @Test func aTranscriptWithoutTheDiarizationStampPlansNothing() {
        var json = Self.transcript(Self.lines("Remote Speaker 1", "remote", from: 0, count: 5, seconds: 8))
        json["metadata"] = ["audio_paths": [Self.chunk("system").path]]
        #expect(!SpeakerPrintExtractor.plan(json: json).isDiarized)
        #expect(!SpeakerPrintExtractor.plan(json: [:]).isDiarized)
    }

    @Test func aLineIsTrimmedAtBothEnds() {
        let json = Self.transcript(Self.lines("Remote Speaker 1", "remote", from: 10, count: 3, seconds: 6))
        let plan = SpeakerPrintExtractor.plan(json: json)
        #expect(plan.isDiarized)
        #expect(plan.rows == [Self.remote1])
        let spans = plan.spans[Self.remote1] ?? []
        #expect(spans.count == 3)
        #expect(spans.contains { abs($0.start - 10.15) < 1e-9 && abs($0.end - 15.85) < 1e-9 })
        #expect(abs(Self.total(spans) - 3 * 5.7) < 1e-9)
    }

    @Test func aShortLineIsLeftOut() {
        // 1.9 s lines never count; 2.0 s lines do.
        let short = Self.lines("Remote Speaker 1", "remote", from: 0, count: 20, seconds: 1.9)
        #expect(SpeakerPrintExtractor.plan(json: Self.transcript(short)).skipped[Self.remote1] == .tooLittleSpeech)
        let enough = Self.lines("Remote Speaker 1", "remote", from: 0, count: 20, seconds: 2.0)
        let spans = SpeakerPrintExtractor.plan(json: Self.transcript(enough)).spans[Self.remote1]
        #expect(spans?.count == 20)
        #expect(abs(Self.total(spans) - 20 * 1.7) < 1e-9)
    }

    @Test(arguments: ["filtered", "echo", "duplicate", "time_unknown"])
    func aFlaggedLineIsLeftOut(flag: String) {
        var segments = Self.lines("Remote Speaker 1", "remote", from: 0, count: 2, seconds: 8)
        segments.append(Self.line("Remote Speaker 1", "remote", 100, 130, flag: flag))
        let plan = SpeakerPrintExtractor.plan(json: Self.transcript(segments))
        let spans = plan.spans[Self.remote1] ?? []
        #expect(abs(Self.total(spans) - 2 * 7.7) < 1e-9)
        #expect(!spans.contains { $0.start >= 100 })
    }

    @Test func underTenSecondsIsTooLittleSpeech() {
        // 9.9 s after trimming: one short of the least a row can be suggested from.
        let segments = [Self.line("Remote Speaker 1", "remote", 0, 5.1), Self.line("Remote Speaker 1", "remote", 10, 15.4)]
        let plan = SpeakerPrintExtractor.plan(json: Self.transcript(segments))
        #expect(plan.rows == [Self.remote1])
        #expect(plan.spans[Self.remote1] == nil)
        #expect(plan.skipped[Self.remote1] == .tooLittleSpeech)
        // Ten seconds exactly is enough.
        let enough = [Self.line("Remote Speaker 1", "remote", 0, 5.3), Self.line("Remote Speaker 1", "remote", 10, 15.3)]
        #expect(abs(Self.total(SpeakerPrintExtractor.plan(json: Self.transcript(enough)).spans[Self.remote1]) - 10) < 1e-9)
    }

    @Test func aRowWhoseLinesAreAllFlaggedIsListedAndSkipped() {
        let segments = (0..<5).map { Self.line("Local Speaker 2", "local", Double($0) * 10, Double($0) * 10 + 8, flag: "echo") }
        let plan = SpeakerPrintExtractor.plan(json: Self.transcript(segments))
        #expect(plan.rows == [Self.local2])
        #expect(plan.skipped[Self.local2] == .tooLittleSpeech)
    }

    @Test func speechIsTakenUntilSixtySecondsLongestFirst() {
        // 8 lines of 9 s, then one of 30 s: the long one is taken first, and the total stops at 60 s.
        var segments = Self.lines("Remote Speaker 1", "remote", from: 0, count: 8, seconds: 9)
        segments.append(Self.line("Remote Speaker 1", "remote", 200, 230))
        let spans = SpeakerPrintExtractor.plan(json: Self.transcript(segments)).spans[Self.remote1] ?? []
        #expect(abs(Self.total(spans) - 60) < 1e-9)
        #expect(abs(spans.filter { $0.start >= 200 }.reduce(0) { $0 + $1.seconds } - 29.7) < 1e-9)
        #expect(spans.allSatisfy { $0.seconds <= SpeakerPrintExtractor.maximumSpanSeconds + 1e-9 })
    }

    @Test func aSmallerBudgetTakesLess() {
        let segments = Self.lines("Remote Speaker 1", "remote", from: 0, count: 10, seconds: 9)
        let spans = SpeakerPrintExtractor.plan(json: Self.transcript(segments), budget: 20).spans[Self.remote1] ?? []
        #expect(abs(Self.total(spans) - 20) < 1e-9)
    }

    @Test func aLongLineIsCutIntoEqualPiecesOfAtMostOneWindow() {
        let json = Self.transcript([Self.line("Remote Speaker 1", "remote", 0, 25.3)])
        let spans = (SpeakerPrintExtractor.plan(json: json).spans[Self.remote1] ?? []).sorted { $0.start < $1.start }
        #expect(spans.count == 3)
        #expect(spans.allSatisfy { abs($0.seconds - 25.0 / 3) < 1e-9 })
        #expect(abs((spans.first?.start ?? 0) - 0.15) < 1e-9)
        #expect(abs((spans.last?.end ?? 0) - 25.15) < 1e-9)
        for (a, b) in zip(spans, spans.dropFirst()) { #expect(abs(a.end - b.start) < 1e-9) }
    }

    /// A line another speaker of the same channel talks over holds two voices. It is left out even
    /// when the clean lines do not fill the budget: a short print, or none, never a contaminated one.
    @Test func aLineTalkedOverOnItsOwnChannelIsLeftOutEvenWhenThePrintStaysShort() {
        // 30 s talked over by Remote Speaker 2, and 3 clean lines of 8 s (23.1 s after trimming).
        var segments = [Self.line("Remote Speaker 1", "remote", 500, 530), Self.line("Remote Speaker 2", "remote", 505, 525)]
        segments += Self.lines("Remote Speaker 1", "remote", from: 0, count: 3, seconds: 8)
        let plan = SpeakerPrintExtractor.plan(json: Self.transcript(segments))
        let spans = plan.spans[Self.remote1] ?? []
        #expect(abs(Self.total(spans) - 3 * 7.7) < 1e-9)
        #expect(!spans.contains { $0.start >= 500 })
        // Remote Speaker 2's only line (20 s) lies under the other's: nothing clean, so no print.
        #expect(plan.spans[Self.remote2] == nil)
        #expect(plan.skipped[Self.remote2] == .tooLittleSpeech)
    }

    /// A neighbour clipping a line by a fraction of a second (a breath, boundary jitter:
    /// `SpeakerSampleSelector.defaultOverlapTolerance`) is not talking over it.
    @Test func aNeighbourClippingALineByAFractionOfASecondDoesNotDropIt() {
        let segments = [Self.line("Remote Speaker 1", "remote", 0, 20), Self.line("Remote Speaker 2", "remote", 19.8, 40)]
        let plan = SpeakerPrintExtractor.plan(json: Self.transcript(segments))
        #expect(abs(Self.total(plan.spans[Self.remote1]) - 19.7) < 1e-9)
        #expect(abs(Self.total(plan.spans[Self.remote2]) - 19.9) < 1e-9)
    }

    @Test func aLineTalkedOverOnItsOwnChannelIsNotTakenWhenCleanLinesFillTheBudget() {
        // 30 s talked over by another remote speaker, and 8 clean lines of 9 s (61.6 s after trimming):
        // the clean ones fill the budget.
        var segments = [Self.line("Remote Speaker 1", "remote", 500, 530), Self.line("Remote Speaker 2", "remote", 505, 525)]
        segments += Self.lines("Remote Speaker 1", "remote", from: 0, count: 8, seconds: 9)
        let spans = SpeakerPrintExtractor.plan(json: Self.transcript(segments)).spans[Self.remote1] ?? []
        #expect(abs(Self.total(spans) - 60) < 1e-9)
        #expect(!spans.contains { $0.start >= 500 })
    }

    @Test func aMicLineOverTheOtherSidesSpeechIsLeftOut() {
        // The far end speaks 100–200 s: mic lines there may hold its voice (bleed), so only the
        // lines said while it is silent count.
        var segments = Self.lines("Local Speaker 1", "local", from: 0, count: 3, seconds: 8)          // 0–26 s: clean
        segments += Self.lines("Local Speaker 1", "local", from: 110, count: 5, seconds: 8)             // over remote
        segments.append(Self.line("Remote Speaker 1", "remote", 100, 200))
        let plan = SpeakerPrintExtractor.plan(json: Self.transcript(segments))
        let spans = plan.spans[Self.local1] ?? []
        #expect(abs(Self.total(spans) - 3 * 7.7) < 1e-9)
        #expect(!spans.contains { $0.end > 100 })
        // The other way round is not a problem: the system audio does not hold the mic.
        #expect(Self.total(plan.spans[Self.remote1]) == 60)
    }

    @Test func aFlaggedRemoteLineDoesNotHoldAMicLineBack() {
        var segments = Self.lines("Local Speaker 1", "local", from: 0, count: 3, seconds: 8)
        segments.append(Self.line("Remote Speaker 1", "remote", 0, 30, flag: "filtered"))
        let spans = SpeakerPrintExtractor.plan(json: Self.transcript(segments)).spans[Self.local1]
        #expect(abs(Self.total(spans) - 3 * 7.7) < 1e-9)
    }

    @Test func aMicLineTouchingRemoteSpeechOnlyInsideItsTrimIsKept() {
        // The remote line ends 0.1 s into the mic line: inside the 0.15 s trimmed away.
        var segments = Self.lines("Local Speaker 1", "local", from: 10, count: 3, seconds: 8)
        segments.append(Self.line("Remote Speaker 1", "remote", 5, 10.1))
        #expect(abs(Self.total(SpeakerPrintExtractor.plan(json: Self.transcript(segments)).spans[Self.local1]) - 3 * 7.7) < 1e-9)
        // 0.2 s into it: past the trim, so the line goes.
        segments[3] = Self.line("Remote Speaker 1", "remote", 5, 10.2)
        #expect(abs(Self.total(SpeakerPrintExtractor.plan(json: Self.transcript(segments)).spans[Self.local1]) - 2 * 7.7) < 1e-9)
    }

    @Test func theUnattributedLabelsAreSkipped() {
        let segments = Self.lines("Remote Unknown", "remote", from: 0, count: 5, seconds: 8)
            + Self.lines("Local Unknown", "local", from: 100, count: 5, seconds: 8)
            + Self.lines("Unknown", "remote", from: 200, count: 5, seconds: 8)
        let plan = SpeakerPrintExtractor.plan(json: Self.transcript(segments))
        #expect(plan.spans.isEmpty)
        #expect(plan.skipped[SpeakerRow(track: "remote", label: "Remote Unknown")] == .unattributed)
        #expect(plan.skipped[SpeakerRow(track: "local", label: "Local Unknown")] == .unattributed)
        #expect(plan.skipped[SpeakerRow(track: "remote", label: "Unknown")] == .unattributed)
    }

    @Test func anEchoVoiceIsSkippedUnderItsLabelAndUnderItsName() {
        let echo: [String: Any] = [
            "track": "local", "label": "Local Speaker 2", "verdict": "echo",
            "segments": 6, "matched_segments": 5, "seconds": 60.0, "matched_seconds": 50.0,
        ]
        // Its unmatched lines are unflagged, and long enough: only the verdict keeps it out.
        let segments = Self.lines("Local Speaker 2", "local", from: 0, count: 5, seconds: 8)
            + Self.lines("Local Speaker 1", "local", from: 100, count: 5, seconds: 8)
        let plan = SpeakerPrintExtractor.plan(json: Self.transcript(segments, metadata: ["echo_clusters": [echo]]))
        #expect(plan.skipped[Self.local2] == .echoVoice)
        #expect(plan.spans[Self.local2] == nil)
        #expect(plan.spans[Self.local1] != nil)

        // Renamed since: the row carries the name, `speaker_names` says whose it is.
        let renamed = Self.lines("Sam", "local", from: 0, count: 5, seconds: 8)
        let metadata: [String: Any] = ["echo_clusters": [echo], "speaker_names": ["Local Speaker 2": "Sam"]]
        let after = SpeakerPrintExtractor.plan(json: Self.transcript(renamed, metadata: metadata))
        #expect(after.skipped[SpeakerRow(track: "local", label: "Sam")] == .echoVoice)
    }

    @Test func aKeptClusterIsNotAnEchoVoice() {
        let kept: [String: Any] = ["track": "local", "label": "Local Speaker 1", "verdict": "kept", "segments": 5]
        let segments = Self.lines("Local Speaker 1", "local", from: 0, count: 5, seconds: 8)
        let plan = SpeakerPrintExtractor.plan(json: Self.transcript(segments, metadata: ["echo_clusters": [kept]]))
        #expect(plan.spans[Self.local1] != nil)
    }

    @Test func anEchoVerdictOnTheMicDoesNotSkipARemoteRowOfTheSameName() {
        let echo: [String: Any] = ["track": "local", "label": "Sam", "verdict": "echo", "segments": 5]
        let segments = Self.lines("Sam", "remote", from: 0, count: 5, seconds: 8)
        let plan = SpeakerPrintExtractor.plan(json: Self.transcript(segments, metadata: ["echo_clusters": [echo]]))
        #expect(plan.spans[SpeakerRow(track: "remote", label: "Sam")] != nil)
    }

    @Test func aRowIsItsChannelAndItsLabel() {
        // One label on both channels is two rows, each read from its own channel (a single-namespace
        // transcript's "Speaker 1"). A NAME on both is two rows too, and the mic one gives no print
        // (owner decision 2026-12-17, `SpeakerNameOnBothSidesTests`).
        let segments = Self.lines("Speaker 1", "remote", from: 0, count: 5, seconds: 8)
            + Self.lines("Speaker 1", "local", from: 100, count: 5, seconds: 8)
        let plan = SpeakerPrintExtractor.plan(json: Self.transcript(segments))
        #expect(plan.rows == [SpeakerRow(track: "remote", label: "Speaker 1"), SpeakerRow(track: "local", label: "Speaker 1")])
        #expect(plan.spans.count == 2)

        let named = Self.lines("Sam", "remote", from: 0, count: 5, seconds: 8) + Self.lines("Sam", "local", from: 100, count: 5, seconds: 8)
        let namedPlan = SpeakerPrintExtractor.plan(json: Self.transcript(named))
        #expect(namedPlan.rows == [SpeakerRow(track: "remote", label: "Sam"), SpeakerRow(track: "local", label: "Sam")])
        #expect(Set(namedPlan.spans.keys) == [SpeakerRow(track: "remote", label: "Sam")])
    }

    @Test func onlyTheTracksAskedForArePlanned() {
        let segments = Self.lines("Remote Speaker 1", "remote", from: 0, count: 5, seconds: 8)
            + Self.lines("Local Speaker 1", "local", from: 100, count: 5, seconds: 8)
        let plan = SpeakerPrintExtractor.plan(json: Self.transcript(segments), tracks: ["local"])
        #expect(plan.rows == [Self.local1])
        #expect(plan.spans.keys.map(\.track) == ["local"])
    }

    @Test func aLineWithoutASourceIsOnTheRemoteChannelAndAnUnknownSourceIsIgnored() {
        // Two statements, not one: a single `map + map` expression times out CI's type checker (Swift 6.3).
        var segments: [[String: Any]] = (0..<5).map { (i: Int) -> [String: Any] in
            let start = Double(i) * 10
            return Self.line("Speaker 1", nil, start, start + 8)
        }
        segments += (0..<5).map { (i: Int) -> [String: Any] in
            let start = 100 + Double(i) * 10
            return Self.line("Speaker 2", "elsewhere", start, start + 8)
        }
        let plan = SpeakerPrintExtractor.plan(json: Self.transcript(segments))
        #expect(plan.rows == [SpeakerRow(track: "remote", label: "Speaker 1")])
    }

    @Test func aLineThatIsNotALineIsIgnored() {
        var segments = Self.lines("Remote Speaker 1", "remote", from: 0, count: 2, seconds: 8)
        segments.append(["speaker": "Remote Speaker 1", "source": "remote", "start": 30.0, "text": "no end"])
        segments.append(["speaker": "Remote Speaker 1", "source": "remote", "start": 60.0, "end": 40.0, "text": "reversed"])
        segments.append(["speaker": "Remote Speaker 1", "source": "remote", "start": -20.0, "end": -5.0, "text": "before zero"])
        segments.append(["speaker": "", "source": "remote", "start": 70.0, "end": 90.0, "text": "nobody"])
        segments.append(["source": "remote", "start": 100.0, "end": 120.0, "text": "no speaker"])
        let plan = SpeakerPrintExtractor.plan(json: Self.transcript(segments))
        #expect(plan.rows == [Self.remote1])
        #expect(abs(Self.total(plan.spans[Self.remote1]) - 2 * 7.7) < 1e-9)
    }

    @Test func aBudgetThatIsNotANumberPlansNothingToEmbed() {
        let segments = Self.lines("Remote Speaker 1", "remote", from: 0, count: 5, seconds: 8)
        for budget in [Double.nan, -1, 0] {
            #expect(SpeakerPrintExtractor.plan(json: Self.transcript(segments), budget: budget).spans.isEmpty)
        }
        // More than the recipe's cap is the cap.
        let many = Self.lines("Remote Speaker 1", "remote", from: 0, count: 20, seconds: 9)
        #expect(abs(Self.total(SpeakerPrintExtractor.plan(json: Self.transcript(many), budget: .infinity).spans[Self.remote1]) - 60) < 1e-9)
    }

    // MARK: - Extraction

    @Test func withSpeakerMemoryOffNothingIsExtracted() async throws {
        let folder = try Folder()
        let wav = folder.url.appendingPathComponent("system.wav")
        try Self.writeWav(wav, sections: [(60, [0.2])])
        let json = Self.transcript(Self.lines("Remote Speaker 1", "remote", from: 0, count: 5, seconds: 8), audio: [wav])
        let url = folder.url.appendingPathComponent("101500-standup.json")
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        let embedder = FakeEmbedder(), audio = FakeAudio()

        let fromFile = await SpeakerPrintExtractor.extract(transcriptAt: url, mode: .off, embedder: embedder, audio: audio)
        let fromJSON = await SpeakerPrintExtractor.extract(json: json, mode: .off, embedder: embedder, audio: audio)

        #expect(fromFile.status == .off)
        #expect(fromJSON.status == .off)
        #expect(fromFile.candidates.isEmpty && fromJSON.candidates.isEmpty)
        #expect(embedder.identityCalls == 0)
        #expect(embedder.embeds.isEmpty)
        #expect(audio.reads.isEmpty)
        // Off is decided before the transcript is opened: a path that does not exist is still `off`.
        let missing = await SpeakerPrintExtractor.extract(
            transcriptAt: folder.url.appendingPathComponent("gone.json"), mode: .off, embedder: embedder, audio: audio)
        #expect(missing.status == .off)
    }

    @Test func aPrintIsTheWeightedMeanOfItsUnitVectors() async {
        // Two files' worth of levels through one fake reader: lines in the first 50 s are level 0,
        // the 30 s line later is level 0.4.
        let audio = FakeAudio()
        let embedder = FakeEmbedder()
        embedder.growth = 3   // vectors of very different lengths: only their direction may count
        let chunks = [Self.chunk("a"), Self.chunk("b")]
        audio.levels = ["a.m4a": 0, "b.m4a": 0.4]
        let segments = [Self.line("Remote Speaker 1", "remote", 10, 30.3), Self.line("Remote Speaker 1", "remote", 110, 120.3)]
        let json = Self.transcript(segments, audio: chunks, metadata: ["chunk_durations": [100.0, 100.0]])

        let result = await SpeakerPrintExtractor.extract(json: json, mode: .on, embedder: embedder, audio: audio)

        #expect(result.status == .extracted)
        let candidate = result.candidates.first
        #expect(result.candidates.count == 1)
        #expect(candidate?.row == Self.remote1)
        #expect(abs((candidate?.seconds ?? 0) - 30) < 1e-3)
        // 20 s at level 0 (two pieces of 10 s) and 10 s at level 0.4, each a unit vector.
        let a = Self.direction(0), b = Self.direction(0.4)
        let sum = zip(a, b).map { 20 * $0 + 10 * $1 }
        let expected = VoiceprintMath.normalised(sum)!
        #expect(VoiceprintMath.cosine(candidate?.vector ?? [], expected).map { $0 > 0.999_999 } == true)
        let unit = (candidate?.vector ?? []).reduce(Float(0)) { $0 + $1 * $1 }.squareRoot()
        #expect(abs(unit - 1) < 1e-5)
        // Consistency: the mean cosine of the three span vectors to the print.
        let cosA = VoiceprintMath.cosine(a, expected)!, cosB = VoiceprintMath.cosine(b, expected)!
        #expect(abs((candidate?.consistency ?? 0) - (2 * cosA + cosB) / 3) < 1e-3)
    }

    @Test func theCandidateCarriesTheEmbeddersModelAndThisRecipe() async {
        let embedder = FakeEmbedder(), audio = FakeAudio()
        let json = Self.transcript(Self.lines("Remote Speaker 1", "remote", from: 0, count: 5, seconds: 8))
        let result = await SpeakerPrintExtractor.extract(json: json, mode: .on, embedder: embedder, audio: audio)
        let model = result.candidates.first?.model
        #expect(model?.provider == "test" && model?.revision == "r1" && model?.digest == "abc")
        #expect(model?.dimension == Self.dimension)
        // The extractor owns the recipe, whatever the embedder states.
        #expect(model?.recipe == SpeakerPrintExtractor.recipeVersion)
        #expect(embedder.identityCalls == 1)
    }

    @Test func aRowOfOneSpanHasNoMeasuredConsistency() async {
        // 10 s exactly: one span. One vector cannot show the print is one voice.
        let embedder = FakeEmbedder(), audio = FakeAudio()
        let json = Self.transcript([Self.line("Remote Speaker 1", "remote", 0, 10.3)])
        let result = await SpeakerPrintExtractor.extract(json: json, mode: .on, embedder: embedder, audio: audio)
        #expect(result.candidates.count == 1)
        #expect(result.candidates.first?.consistency == 0)
    }

    @Test func twoVoicesInOneRowShowAsLowConsistency() async {
        let audio = FakeAudio(), embedder = FakeEmbedder()
        audio.levels = ["a.m4a": 0, "b.m4a": 1]   // orthogonal directions
        let chunks = [Self.chunk("a"), Self.chunk("b")]
        let segments = Self.lines("Remote Speaker 1", "remote", from: 0, count: 3, seconds: 9)
            + Self.lines("Remote Speaker 1", "remote", from: 100, count: 3, seconds: 9)
        let json = Self.transcript(segments, audio: chunks, metadata: ["chunk_durations": [100.0, 100.0]])
        let result = await SpeakerPrintExtractor.extract(json: json, mode: .on, embedder: embedder, audio: audio)
        let consistency = result.candidates.first?.consistency ?? 1
        #expect(abs(consistency - 0.5.squareRoot()) < 1e-4)
        // One voice: 1.
        audio.levels = ["a.m4a": 0.3, "b.m4a": 0.3]
        let same = await SpeakerPrintExtractor.extract(json: json, mode: .on, embedder: embedder, audio: audio)
        #expect(abs((same.candidates.first?.consistency ?? 0) - 1) < 1e-5)
    }

    @Test func eachRowIsEmbeddedOnceFromItsOwnSpans() async {
        let audio = FakeAudio(), embedder = FakeEmbedder()
        let segments = Self.lines("Remote Speaker 1", "remote", from: 0, count: 3, seconds: 6)
            + Self.lines("Remote Speaker 2", "remote", from: 100, count: 4, seconds: 6)
        let result = await SpeakerPrintExtractor.extract(json: Self.transcript(segments), mode: .on, embedder: embedder, audio: audio)
        #expect(result.candidates.map(\.row) == [Self.remote1, Self.remote2])
        #expect(embedder.embeds.count == 2)
        // Only the spans' audio is handed over, laid end to end: 17.1 s and 22.8 s, not the recording.
        #expect(embedder.embeds.count == 2 && zip(embedder.embeds.map(\.samples), [273_600, 364_800]).allSatisfy { abs($0 - $1) <= 16 })
        #expect(embedder.embeds.first?.spans.count == 3)
        #expect(abs((embedder.embeds.first?.spans.last?.upperBound ?? 0) - 17.1) < 1e-3)
        #expect(audio.reads.count == 7)
        #expect(audio.reads.allSatisfy { !$0.isLocal })
    }

    @Test func aSkippedRowIsNeverReadOrEmbedded() async {
        let echo: [String: Any] = ["track": "local", "label": "Local Speaker 2", "verdict": "echo", "segments": 5]
        let segments = Self.lines("Local Speaker 2", "local", from: 0, count: 5, seconds: 8)
            + Self.lines("Local Unknown", "local", from: 100, count: 5, seconds: 8)
            + [Self.line("Remote Speaker 1", "remote", 200, 204)]
        let audio = FakeAudio(), embedder = FakeEmbedder()
        let json = Self.transcript(segments, metadata: ["echo_clusters": [echo]])
        let result = await SpeakerPrintExtractor.extract(json: json, mode: .on, embedder: embedder, audio: audio)
        #expect(result.status == .extracted)
        #expect(result.candidates.isEmpty)
        #expect(result.skipped[Self.local2] == .echoVoice)
        #expect(result.skipped[SpeakerRow(track: "local", label: "Local Unknown")] == .unattributed)
        #expect(result.skipped[Self.remote1] == .tooLittleSpeech)
        #expect(audio.reads.isEmpty)
        #expect(embedder.embeds.isEmpty)
        // Nothing to embed: the model is not even asked what it is.
        #expect(embedder.identityCalls == 0)
    }

    @Test func aSpanIsReadFromTheChunkThatHoldsItAtItsOffsetThere() async {
        let audio = FakeAudio(), embedder = FakeEmbedder()
        let chunks = ["a", "b", "c"].map(Self.chunk)
        let segments = [Self.line("Local Speaker 1", "local", 250, 262.3)]
        // Offsets, not lengths laid end to end: a gap after the first chunk.
        let metadata: [String: Any] = ["chunk_durations": [100.0, 100.0, 100.0], "chunk_offsets": [0.0, 130.0, 230.0]]
        _ = await SpeakerPrintExtractor.extract(
            json: Self.transcript(segments, audio: chunks, metadata: metadata), mode: .on, embedder: embedder, audio: audio)
        #expect(audio.reads.count == 2)
        #expect(audio.reads.allSatisfy { $0.url.lastPathComponent == "c.m4a" && $0.isLocal })
        #expect(abs((audio.reads.map(\.start).min() ?? 0) - 20.15) < 1e-6)
        #expect(abs((audio.reads.map(\.end).max() ?? 0) - 32.15) < 1e-6)
    }

    @Test func aSpanThatCannotBePlacedIsLeftOut() async throws {
        // The second chunk's length is unknown (0 = unreadable when stamped, and the file holds no
        // audio): its lines cannot be placed, the first chunk's are enough on their own.
        let folder = try Folder()
        let first = folder.url.appendingPathComponent("101500-standup.wav")
        try Self.writeWav(first, sections: [(30, [0.2])])
        let second = folder.url.appendingPathComponent("101500-standup-2.m4a")
        try Data().write(to: second)
        let audio = FakeAudio(), embedder = FakeEmbedder()
        let segments = Self.lines("Remote Speaker 1", "remote", from: 0, count: 3, seconds: 8)
            + Self.lines("Remote Speaker 1", "remote", from: 40, count: 3, seconds: 8)
        let metadata: [String: Any] = ["chunk_durations": [30.0, 0.0]]
        let result = await SpeakerPrintExtractor.extract(
            json: Self.transcript(segments, audio: [first, second], metadata: metadata), mode: .on, embedder: embedder, audio: audio)
        #expect(result.candidates.count == 1)
        #expect(abs((result.candidates.first?.seconds ?? 0) - 3 * 7.7) < 1e-3)
        #expect(audio.reads.count == 3)
        #expect(audio.reads.allSatisfy { $0.url.lastPathComponent == "101500-standup.wav" })
    }

    @Test func audioThatIsGoneSkipsTheRow() async {
        let embedder = FakeEmbedder(), audio = FakeAudio()
        let segments = Self.lines("Remote Speaker 1", "remote", from: 0, count: 5, seconds: 8)
        // No audio listed at all.
        let first = await SpeakerPrintExtractor.extract(json: Self.transcript(segments, audio: []), mode: .on, embedder: embedder, audio: audio)
        #expect(first.status == .extracted)
        #expect(first.skipped[Self.remote1] == .audioUnavailable)
        // Listed, and removed since (the storage limit).
        let gone = [URL(fileURLWithPath: "/nowhere/101500-standup.m4a")]
        let removed = await SpeakerPrintExtractor.extract(
            json: Self.transcript(segments, audio: gone, metadata: ["chunk_durations": [100.0]]), mode: .on, embedder: embedder, audio: audio)
        #expect(removed.skipped[Self.remote1] == .audioUnavailable)
        #expect(audio.reads.isEmpty)
        // There, and every read fails.
        audio.failing = ["system.m4a"]
        let unreadable = await SpeakerPrintExtractor.extract(json: Self.transcript(segments), mode: .on, embedder: embedder, audio: audio)
        #expect(unreadable.skipped[Self.remote1] == .audioUnavailable)
        #expect(unreadable.candidates.isEmpty)
        #expect(audio.reads.count == 5)
        #expect(embedder.embeds.isEmpty)
    }

    @Test func tooLittleAudioLeftAfterReadingIsTooLittleSpeech() async {
        // 23.1 s planned, but two of the three chunks are gone: 7.7 s is not a print.
        let audio = FakeAudio(), embedder = FakeEmbedder()
        audio.failing = ["b.m4a", "c.m4a"]
        let chunks = ["a", "b", "c"].map(Self.chunk)
        let segments = [Self.line("Remote Speaker 1", "remote", 10, 18), Self.line("Remote Speaker 1", "remote", 110, 118),
                        Self.line("Remote Speaker 1", "remote", 210, 218)]
        let json = Self.transcript(segments, audio: chunks, metadata: ["chunk_durations": [100.0, 100.0, 100.0]])
        let result = await SpeakerPrintExtractor.extract(json: json, mode: .on, embedder: embedder, audio: audio)
        #expect(result.skipped[Self.remote1] == .tooLittleSpeech)
        #expect(result.candidates.isEmpty)
        #expect(embedder.embeds.isEmpty)
    }

    @Test func anEmbedderThatCannotSayWhatItIsExtractsNothing() async {
        let embedder = FakeEmbedder(), audio = FakeAudio()
        embedder.identityError = Boom()
        let json = Self.transcript(Self.lines("Remote Speaker 1", "remote", from: 0, count: 5, seconds: 8))
        let result = await SpeakerPrintExtractor.extract(json: json, mode: .on, embedder: embedder, audio: audio)
        #expect(result.status == .embedderUnavailable)
        #expect(result.candidates.isEmpty)
        #expect(audio.reads.isEmpty)
        #expect(embedder.embeds.isEmpty)
    }

    @Test func anEmbeddingThatThrowsSkipsThatRowOnly() async {
        let embedder = FakeEmbedder(), audio = FakeAudio()
        embedder.embedError = Boom()
        let json = Self.transcript(Self.lines("Remote Speaker 1", "remote", from: 0, count: 5, seconds: 8))
        let result = await SpeakerPrintExtractor.extract(json: json, mode: .on, embedder: embedder, audio: audio)
        #expect(result.status == .extracted)
        #expect(result.candidates.isEmpty)
        #expect(result.skipped[Self.remote1] == .embeddingFailed)
    }

    @Test(arguments: ["count", "length", "nan", "zero", "empty"])
    func aVectorThatIsNotAPrintSkipsTheRow(fault: String) async {
        let embedder = FakeEmbedder(), audio = FakeAudio()
        embedder.rewrite = { vectors in
            var vectors = vectors
            guard vectors.count > 1 else { return vectors }
            switch fault {
            case "count": vectors.removeLast()
            case "length": vectors[1].append(0)
            case "nan": vectors[1][0] = .nan
            case "zero": vectors[1] = [Float](repeating: 0, count: vectors[1].count)
            default: vectors[1] = []
            }
            return vectors
        }
        let json = Self.transcript(Self.lines("Remote Speaker 1", "remote", from: 0, count: 5, seconds: 8))
        let result = await SpeakerPrintExtractor.extract(json: json, mode: .on, embedder: embedder, audio: audio)
        #expect(result.candidates.isEmpty)
        #expect(result.skipped[Self.remote1] == .embeddingFailed)
    }

    /// The other channel is another file (or the other half of the archive): the user talking while
    /// the far end talks does not put the far end's line behind its shorter ones.
    @Test func speechOnTheOtherChannelDoesNotDemoteARemoteLine() {
        var segments = [Self.line("Remote Speaker 1", "remote", 0, 30.3), Self.line("Local Speaker 1", "local", 5, 25)]
        segments += Self.lines("Remote Speaker 1", "remote", from: 100, count: 6, seconds: 8.3)
        let spans = SpeakerPrintExtractor.plan(json: Self.transcript(segments)).spans[Self.remote1] ?? []
        // Longest first: the 30 s line whole (three pieces), then the shorter ones until 60 s.
        #expect(abs((spans.first?.start ?? -1) - 0.15) < 1e-9)
        #expect(abs(spans.filter { $0.start < 100 }.reduce(0) { $0 + $1.seconds } - 30) < 1e-6)
        #expect(abs(Self.total(spans) - 60) < 1e-6)
    }

    @Test func aLongerSpanCountsForMoreInThePrint() async throws {
        // 10 s of one direction (chunk a) and 5 s of another (chunk b): the print is their mean by seconds.
        let embedder = FakeEmbedder(), audio = FakeAudio()
        audio.levels = ["a.m4a": 0, "b.m4a": 1]
        let segments = [Self.line("Remote Speaker 1", "remote", 0, 10.3), Self.line("Remote Speaker 1", "remote", 100, 105.3)]
        let json = Self.transcript(segments, audio: [Self.chunk("a"), Self.chunk("b")], metadata: ["chunk_durations": [100.0, 100.0]])
        let result = await SpeakerPrintExtractor.extract(json: json, mode: .on, embedder: embedder, audio: audio)
        let vector = try #require(result.candidates.first?.vector)
        let expected = try #require(VoiceprintMath.normalised([10, 5] + [Float](repeating: 0, count: Self.dimension - 2)))
        #expect(abs(vector[0] - expected[0]) < 1e-3 && abs(vector[1] - expected[1]) < 1e-3, "print \(vector.prefix(2)), expected \(expected.prefix(2))")
    }

    @Test func aReadThatHoldsNothingLeavesThatSpanOut() async {
        let embedder = FakeEmbedder(), audio = FakeAudio()
        audio.empty = ["b.m4a"]
        let segments = Self.lines("Remote Speaker 1", "remote", from: 0, count: 2, seconds: 8.3)
            + [Self.line("Remote Speaker 1", "remote", 100, 108.3)]
        let json = Self.transcript(segments, audio: [Self.chunk("a"), Self.chunk("b")], metadata: ["chunk_durations": [100.0, 100.0]])
        let result = await SpeakerPrintExtractor.extract(json: json, mode: .on, embedder: embedder, audio: audio)
        #expect(result.candidates.count == 1)
        #expect(abs((result.candidates.first?.seconds ?? 0) - 16) < 1e-3)
        #expect(embedder.embeds.first?.spans.count == 2)
        #expect(result.skipped.isEmpty)
    }

    @Test func thePoolIsTheMeanOfTheDirectionsBySeconds() throws {
        let pooled = try #require(SpeakerPrintExtractor.pool([[2, 0], [0, 5]], weights: [3, 1], dimension: 2))
        let expected = try #require(VoiceprintMath.normalised([3, 1]))
        #expect(abs(pooled.print[0] - expected[0]) < 1e-6 && abs(pooled.print[1] - expected[1]) < 1e-6)
        // Mean cosine of the two unit vectors to the print.
        #expect(abs(pooled.consistency - Double(expected[0] + expected[1]) / 2) < 1e-6)
    }

    @Test func thePoolRefusesAnAnswerThatIsNotOneUsableVectorPerSpan() {
        let a: [Float] = [1, 0, 0], b: [Float] = [0, 1, 0]
        #expect(SpeakerPrintExtractor.pool([a, b], weights: [1, 1], dimension: 3) != nil)
        #expect(SpeakerPrintExtractor.pool([], weights: [], dimension: 3) == nil)
        #expect(SpeakerPrintExtractor.pool([a], weights: [1, 1], dimension: 3) == nil)
        #expect(SpeakerPrintExtractor.pool([a, b], weights: [1], dimension: 3) == nil)
        // Shorter and longer than the model's vectors.
        #expect(SpeakerPrintExtractor.pool([a, [1, 0]], weights: [1, 1], dimension: 3) == nil)
        #expect(SpeakerPrintExtractor.pool([a, [1, 0, 0, 0]], weights: [1, 1], dimension: 3) == nil)
        #expect(SpeakerPrintExtractor.pool([a, b], weights: [1, 1], dimension: 0) == nil)
        // A span of no length, a negative one, one that is not a number: not a weight.
        for weight in [0, -1, Double.nan, Double.infinity] {
            #expect(SpeakerPrintExtractor.pool([a, b], weights: [1, weight], dimension: 3) == nil, "weight \(weight)")
        }
    }

    @Test func aTranscriptThatCannotBeReadIsUnreadable() async throws {
        let folder = try Folder()
        let embedder = FakeEmbedder(), audio = FakeAudio()
        let missing = await SpeakerPrintExtractor.extract(
            transcriptAt: folder.url.appendingPathComponent("gone.json"), mode: .on, embedder: embedder, audio: audio)
        #expect(missing.status == .unreadable)
        let bad = folder.url.appendingPathComponent("bad.json")
        try Data("not json".utf8).write(to: bad)
        #expect(await SpeakerPrintExtractor.extract(transcriptAt: bad, mode: .on, embedder: embedder, audio: audio).status == .unreadable)
        let list = folder.url.appendingPathComponent("list.json")
        try Data("[1, 2]".utf8).write(to: list)
        #expect(await SpeakerPrintExtractor.extract(transcriptAt: list, mode: .on, embedder: embedder, audio: audio).status == .unreadable)
        // JSON, an object, and not a transcript: no `segments`.
        let other = folder.url.appendingPathComponent("config.json")
        try Data(#"{"metadata": {"diarization": true}}"#.utf8).write(to: other)
        #expect(await SpeakerPrintExtractor.extract(transcriptAt: other, mode: .on, embedder: embedder, audio: audio).status == .unreadable)
        #expect(embedder.identityCalls == 0)
    }

    @Test func anUndiarizedTranscriptIsNotRead() async {
        let embedder = FakeEmbedder(), audio = FakeAudio()
        let json = Self.transcript(Self.lines("Remote Speaker 1", "remote", from: 0, count: 5, seconds: 8), diarization: false)
        let result = await SpeakerPrintExtractor.extract(json: json, mode: .on, embedder: embedder, audio: audio)
        #expect(result.status == .notDiarized)
        #expect(audio.reads.isEmpty && embedder.embeds.isEmpty && embedder.identityCalls == 0)
    }

    /// The whole path on files: a chunked recording of two WAV chunks (system only), then the
    /// transcript on disk is byte for byte what it was and nothing was written beside it.
    @Test func extractionReadsRealFilesAndWritesNothing() async throws {
        let folder = try Folder()
        let first = folder.url.appendingPathComponent("101500-standup.wav")
        let second = folder.url.appendingPathComponent("101500-standup-2.wav")
        try Self.writeWav(first, sections: [(40, [0.1])])
        try Self.writeWav(second, sections: [(20, [0.1]), (20, [0.6])])
        // A third path makes the list a chunk list, not a [system, mic] pair.
        let archive = folder.url.appendingPathComponent("101500-standup-3.m4a")
        let segments = Self.lines("Remote Speaker 1", "remote", from: 2, count: 3, seconds: 8)       // first chunk, 0.1
            + Self.lines("Remote Speaker 2", "remote", from: 62, count: 2, seconds: 8)                // second chunk, 0.6
        let json = Self.transcript(segments, audio: [first, second, archive], metadata: ["chunk_durations": [40.0, 40.0, 0.0]])
        let url = folder.url.appendingPathComponent("101500-standup.json")
        try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]).write(to: url)
        let before = try Data(contentsOf: url)
        let listing = try FileManager.default.contentsOfDirectory(atPath: folder.url.path).sorted()

        let embedder = FakeEmbedder()
        let result = await SpeakerPrintExtractor.extract(transcriptAt: url, mode: .on, embedder: embedder)

        #expect(result.status == .extracted)
        #expect(result.candidates.map(\.row) == [Self.remote1, Self.remote2])
        let one = try #require(result.candidates.first), two = try #require(result.candidates.last)
        #expect(VoiceprintMath.cosine(one.vector, Self.direction(0.1)).map { $0 > 0.9999 } == true)
        #expect(VoiceprintMath.cosine(two.vector, Self.direction(0.6)).map { $0 > 0.9999 } == true)
        #expect(try Data(contentsOf: url) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.path).sorted() == listing)
    }
}

/// Reading a span of one channel at 16 kHz (#68). The properties are #132's: which CHANNEL, and
/// which OFFSET. Either one wrong makes a print of somebody else's voice under a confident name.
@Suite struct SpeakerSpanAudioTests {

    private func mean(_ samples: [Float]) -> Float { samples.isEmpty ? .nan : samples.reduce(0, +) / Float(samples.count) }

    @Test func theMicIsTheLeftChannelAndTheSystemAudioTheRight() throws {
        let folder = try SpeakerPrintExtractorTests.Folder()
        let url = folder.url.appendingPathComponent("stereo.wav")
        try SpeakerPrintExtractorTests.writeWav(url, sampleRate: 48_000, sections: [(6, [0.5, -0.5])])
        let reader = SpeakerSpanAudio()
        let local = try reader.samples(at: SpeakerSampleLocation(url: url, start: 1, end: 4, isLocal: true))
        let remote = try reader.samples(at: SpeakerSampleLocation(url: url, start: 1, end: 4, isLocal: false))
        #expect(abs(mean(local) - 0.5) < 0.01)
        #expect(abs(mean(remote) + 0.5) < 0.01)
        // 3 s of a 48 kHz file is 3 s at 16 kHz.
        #expect(abs(local.count - 48_000) <= 160)
        #expect(abs(remote.count - 48_000) <= 160)
    }

    @Test func aMonoFileIsReadWhicheverChannelIsAsked() throws {
        let folder = try SpeakerPrintExtractorTests.Folder()
        let url = folder.url.appendingPathComponent("mono.wav")
        try SpeakerPrintExtractorTests.writeWav(url, sections: [(6, [0.25])])
        let reader = SpeakerSpanAudio()
        for isLocal in [true, false] {
            let samples = try reader.samples(at: SpeakerSampleLocation(url: url, start: 1, end: 3, isLocal: isLocal))
            #expect(samples.count == 32_000)
            #expect(abs(mean(samples) - 0.25) < 1e-4)
        }
    }

    @Test func theSpanStartsAtItsOffset() throws {
        let folder = try SpeakerPrintExtractorTests.Folder()
        let url = folder.url.appendingPathComponent("steps.wav")
        try SpeakerPrintExtractorTests.writeWav(url, sections: [(2, [0.1]), (2, [0.3]), (2, [0.7])])
        let reader = SpeakerSpanAudio()
        let middle = try reader.samples(at: SpeakerSampleLocation(url: url, start: 2, end: 4, isLocal: false))
        #expect(middle.count == 32_000)
        #expect(middle.allSatisfy { abs($0 - 0.3) < 1e-4 })
        let last = try reader.samples(at: SpeakerSampleLocation(url: url, start: 4.5, end: 5.5, isLocal: false))
        #expect(last.allSatisfy { abs($0 - 0.7) < 1e-4 })
    }

    @Test func aSpanPastTheEndIsCutAtTheEndAndOneBeyondItThrows() throws {
        let folder = try SpeakerPrintExtractorTests.Folder()
        let url = folder.url.appendingPathComponent("short.wav")
        try SpeakerPrintExtractorTests.writeWav(url, sections: [(3, [0.2])])
        let reader = SpeakerSpanAudio()
        let tail = try reader.samples(at: SpeakerSampleLocation(url: url, start: 2, end: 9, isLocal: false))
        #expect(tail.count == 16_000)
        #expect(throws: (any Error).self) {
            _ = try reader.samples(at: SpeakerSampleLocation(url: url, start: 5, end: 9, isLocal: false))
        }
        #expect(throws: (any Error).self) {
            _ = try reader.samples(at: SpeakerSampleLocation(url: url, start: 2, end: 1, isLocal: false))
        }
        #expect(throws: (any Error).self) {
            _ = try reader.samples(at: SpeakerSampleLocation(url: url, start: .nan, end: 2, isLocal: false))
        }
        #expect(throws: (any Error).self) {
            _ = try reader.samples(at: SpeakerSampleLocation(
                url: folder.url.appendingPathComponent("gone.wav"), start: 0, end: 1, isLocal: false))
        }
    }

    /// A span's end comes from a transcript: whatever it says, the read ends where the file does.
    @Test func aSpanEndingAbsurdlyFarIsCutAtTheEnd() throws {
        let folder = try SpeakerPrintExtractorTests.Folder()
        let url = folder.url.appendingPathComponent("short.wav")
        try SpeakerPrintExtractorTests.writeWav(url, sections: [(3, [0.2])])
        let tail = try SpeakerSpanAudio().samples(at: SpeakerSampleLocation(url: url, start: 1, end: 1e30, isLocal: false))
        #expect(tail.count == 32_000)
        #expect(throws: (any Error).self) {
            _ = try SpeakerSpanAudio().samples(at: SpeakerSampleLocation(url: url, start: 1e30, end: 2e30, isLocal: false))
        }
    }

    /// Through the real archive (AAC, L = mic, R = system): a 300 Hz tone on the mic and 1200 Hz on
    /// the system audio, told apart by their zero crossings.
    @Test func aRealArchiveGivesEachSideItsOwnChannel() async throws {
        let folder = try SpeakerPrintExtractorTests.Folder()
        func tone(_ name: String, hertz: Double) throws -> URL {
            let url = folder.url.appendingPathComponent(name)
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
            let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let frames = AVAudioFrameCount(48_000 * 8)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
            buffer.frameLength = frames
            for i in 0..<Int(frames) { buffer.floatChannelData![0][i] = Float(0.4 * sin(2 * .pi * hertz * Double(i) / 48_000)) }
            try file.write(from: buffer)
            return url
        }
        let system = try tone("chunk.wav", hertz: 1200), mic = try tone("chunk_mic.wav", hertz: 300)
        let archive = try await AudioArchiver.archive(
            systemAudio: system, micAudio: mic, outputDirectory: folder.url, bitrateKbps: 64, preserveSourceWAV: true)
        func hertz(_ samples: [Float]) -> Double {
            var crossings = 0
            for (a, b) in zip(samples, samples.dropFirst()) where (a < 0) != (b < 0) { crossings += 1 }
            return Double(crossings) / 2 / (Double(samples.count) / 16_000)
        }
        let reader = SpeakerSpanAudio()
        let local = try reader.samples(at: SpeakerSampleLocation(url: archive.archivePath, start: 2, end: 6, isLocal: true))
        let remote = try reader.samples(at: SpeakerSampleLocation(url: archive.archivePath, start: 2, end: 6, isLocal: false))
        #expect(abs(hertz(local) - 300) < 15)
        #expect(abs(hertz(remote) - 1200) < 30)
        #expect(abs(local.count - 64_000) <= 320)
    }
}

/// One model pass or one embedding at a time on a diarizer's models (#68): FluidAudio's `embedSpans`
/// must not run while `process` or `prepare` runs on the same manager.
/// `.timeLimit`: a gate that never opens must fail a test, not wedge the run.
@Suite(.timeLimit(.minutes(1))) struct SpeakerModelGateTests {

    /// Lets a test hold a body open and let it go.
    actor Hold {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var open = false
        private(set) var entered = 0
        func enter() async {
            entered += 1
            if open { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func release() {
            open = true
            waiters.forEach { $0.resume() }
            waiters = []
        }
    }

    actor Log {
        private(set) var events: [String] = []
        func add(_ event: String) { events.append(event) }
    }

    private func settle() async { for _ in 0..<50 { await Task.yield() } ; try? await Task.sleep(for: .milliseconds(30)) }

    @Test func anEmbeddingWaitsForAPassInFlight() async {
        let gate = SpeakerModelGate(), hold = Hold(), log = Log()
        let pass = Task { await gate.pass { await hold.enter(); await log.add("pass done") } }
        await settle()
        let embedding = Task { await gate.embedding { await log.add("embedding") } }
        await settle()
        #expect(await log.events.isEmpty)
        await hold.release()
        await pass.value
        await embedding.value
        #expect(await log.events == ["pass done", "embedding"])
    }

    @Test func aPassWaitsForAnEmbeddingInFlight() async {
        let gate = SpeakerModelGate(), hold = Hold(), log = Log()
        let embedding = Task { await gate.embedding { await hold.enter(); await log.add("embedding done") } }
        await settle()
        let pass = Task { await gate.pass { await log.add("pass") } }
        await settle()
        #expect(await log.events.isEmpty)
        await hold.release()
        await embedding.value
        await pass.value
        #expect(await log.events == ["embedding done", "pass"])
    }

    @Test func aPassThatArrivesWhileAnEmbeddingWaitsGoesAfterIt() async {
        // Passes that keep coming (a recording's chunks) must not leave a waiting embedding waiting.
        let gate = SpeakerModelGate(), hold = Hold(), log = Log()
        let first = Task { await gate.pass { await hold.enter(); await log.add("first pass done") } }
        await settle()
        let embedding = Task { await gate.embedding { await log.add("embedding") } }
        await settle()
        let second = Task { await gate.pass { await log.add("second pass") } }
        await settle()
        #expect(await log.events.isEmpty, "the second pass went in ahead of the waiting embedding")
        await hold.release()
        await first.value
        await embedding.value
        await second.value
        #expect(await log.events == ["first pass done", "embedding", "second pass"])
    }

    @Test func twoEmbeddingsRunOneAtATime() async {
        let gate = SpeakerModelGate(), hold = Hold(), log = Log()
        let first = Task { await gate.embedding { await hold.enter(); await log.add("first done") } }
        await settle()
        let second = Task { await gate.embedding { await log.add("second") } }
        await settle()
        #expect(await log.events.isEmpty)
        await hold.release()
        await first.value
        await second.value
        #expect(await log.events == ["first done", "second"])
    }

    /// The pipeline's passes are not serialised by the gate: two streams of a chunk run as before.
    @Test func passesDoNotWaitForEachOther() async {
        let gate = SpeakerModelGate(), hold = Hold()
        let first = Task { await gate.pass { await hold.enter() } }
        let second = Task { await gate.pass { await hold.enter() } }
        await settle()
        #expect(await hold.entered == 2)
        await hold.release()
        await first.value
        await second.value
    }

    @Test func aBodyThatThrowsLetsTheNextOneIn() async {
        struct Boom: Error {}
        let gate = SpeakerModelGate(), log = Log()
        // Nothing here is awaited by the test itself: a gate left closed never opens, and a test that
        // waits on it wedges the run instead of failing.
        Task {
            do { try await gate.embedding { throw Boom() } } catch { await log.add("threw") }
            await gate.pass { await log.add("pass") }
            do { try await gate.pass { throw Boom() } } catch { await log.add("threw") }
            // An embedding waits for every pass: one left counted would hold it for good.
            await gate.embedding { await log.add("embedding") }
        }
        for _ in 0..<300 where await log.events.count < 4 { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(await log.events == ["threw", "pass", "threw", "embedding"])
    }
}

/// What names the embedding model's files (#68): a changed file is another model, and its prints
/// are never compared with the old ones.
@Suite struct SpeakerEmbeddingModelDigestTests {

    private func modelFolder(_ root: URL, _ name: String, files: [String: String]) throws -> URL {
        let folder = root.appendingPathComponent(name)
        for (path, content) in files {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: url)
        }
        return folder
    }

    @Test func theDigestIsStableAndFollowsEveryByte() throws {
        let root = try SpeakerPrintExtractorTests.Folder()
        let fbank = try modelFolder(root.url, "FBank.mlmodelc", files: ["model.mil": "fbank", "weights/weight.bin": "w1"])
        let embedding = try modelFolder(root.url, "Embedding.mlmodelc", files: ["model.mil": "embedding", "weights/weight.bin": "w2"])
        let first = try SpeakerEmbeddingModelDigest.digest(ofModelFoldersAt: [fbank, embedding])
        #expect(first.count == 64)
        #expect(first.allSatisfy { $0.isHexDigit })
        #expect(try SpeakerEmbeddingModelDigest.digest(ofModelFoldersAt: [fbank, embedding]) == first)

        try Data("w2 changed".utf8).write(to: embedding.appendingPathComponent("weights/weight.bin"))
        let changed = try SpeakerEmbeddingModelDigest.digest(ofModelFoldersAt: [fbank, embedding])
        #expect(changed != first)

        // A file added, and a file moved between the two folders, are other models too.
        try Data("extra".utf8).write(to: fbank.appendingPathComponent("extra.bin"))
        #expect(try SpeakerEmbeddingModelDigest.digest(ofModelFoldersAt: [fbank, embedding]) != changed)
    }

    /// The digest is part of every saved print's identity, so its form is fixed: per folder in the
    /// order given, per file by path, `<folder>/<path>\n<sha256 of the file>\n`. Changing the form
    /// makes every saved print inert, like a new model.
    @Test func theDigestIsOverEachFilesPathAndHashInPathOrder() throws {
        func sha(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
        // Named so that the order by path is the reverse of the order by content hash.
        let contents = ["one", "two"].sorted { sha($0) > sha($1) }
        let root = try SpeakerPrintExtractorTests.Folder()
        let fbank = try modelFolder(root.url, "FBank.mlmodelc", files: ["a.bin": contents[0], "sub/b.bin": contents[1]])
        let embedding = try modelFolder(root.url, "Embedding.mlmodelc", files: ["model.mil": "m"])
        let canonical = "FBank.mlmodelc/a.bin\n\(sha(contents[0]))\nFBank.mlmodelc/sub/b.bin\n\(sha(contents[1]))\n"
            + "Embedding.mlmodelc/model.mil\n\(sha("m"))\n"
        #expect(try SpeakerEmbeddingModelDigest.digest(ofModelFoldersAt: [fbank, embedding]) == sha(canonical))
    }

    /// The same bytes under another name are another model: a file renamed inside a folder, and a
    /// folder renamed.
    @Test func aRenamedFileOrFolderIsAnotherModel() throws {
        let root = try SpeakerPrintExtractorTests.Folder()
        let model = try modelFolder(root.url, "one/Embedding.mlmodelc", files: ["weight.bin": "w"])
        let renamedFile = try modelFolder(root.url, "two/Embedding.mlmodelc", files: ["weights.bin": "w"])
        let renamedFolder = try modelFolder(root.url, "three/Other.mlmodelc", files: ["weight.bin": "w"])
        let same = try modelFolder(root.url, "four/Embedding.mlmodelc", files: ["weight.bin": "w"])
        let digest = try SpeakerEmbeddingModelDigest.digest(ofModelFoldersAt: [model])
        #expect(try SpeakerEmbeddingModelDigest.digest(ofModelFoldersAt: [same]) == digest, "where the folder is does not matter")
        #expect(try SpeakerEmbeddingModelDigest.digest(ofModelFoldersAt: [renamedFile]) != digest)
        #expect(try SpeakerEmbeddingModelDigest.digest(ofModelFoldersAt: [renamedFolder]) != digest)
    }

    /// Finder leaves a `.DS_Store` in a folder somebody opened: that is not another model.
    @Test func aHiddenFileIsNotPartOfTheModel() throws {
        let root = try SpeakerPrintExtractorTests.Folder()
        let fbank = try modelFolder(root.url, "FBank.mlmodelc", files: ["model.mil": "fbank"])
        let embedding = try modelFolder(root.url, "Embedding.mlmodelc", files: ["model.mil": "embedding", "weights/weight.bin": "w"])
        let before = try SpeakerEmbeddingModelDigest.digest(ofModelFoldersAt: [fbank, embedding])
        try Data("finder".utf8).write(to: embedding.appendingPathComponent(".DS_Store"))
        try Data("finder".utf8).write(to: embedding.appendingPathComponent("weights/.DS_Store"))
        #expect(try SpeakerEmbeddingModelDigest.digest(ofModelFoldersAt: [fbank, embedding]) == before)
        // A folder holding nothing but hidden files is no model.
        let hidden = try modelFolder(root.url, "Hidden.mlmodelc", files: [".DS_Store": "finder"])
        #expect(throws: (any Error).self) { _ = try SpeakerEmbeddingModelDigest.digest(ofModelFoldersAt: [hidden]) }
    }

    @Test func aMissingOrEmptyModelFolderHasNoDigest() throws {
        let root = try SpeakerPrintExtractorTests.Folder()
        let fbank = try modelFolder(root.url, "FBank.mlmodelc", files: ["model.mil": "fbank"])
        #expect(throws: (any Error).self) {
            _ = try SpeakerEmbeddingModelDigest.digest(ofModelFoldersAt: [fbank, root.url.appendingPathComponent("Embedding.mlmodelc")])
        }
        let empty = root.url.appendingPathComponent("Empty.mlmodelc")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        #expect(throws: (any Error).self) { _ = try SpeakerEmbeddingModelDigest.digest(ofModelFoldersAt: [fbank, empty]) }
        #expect(throws: (any Error).self) { _ = try SpeakerEmbeddingModelDigest.digest(ofModelFoldersAt: []) }
    }
}
