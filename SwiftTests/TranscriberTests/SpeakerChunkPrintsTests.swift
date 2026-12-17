import Foundation
import Testing
@testable import TranscriberCore

/// One name on both sides of a recording (#68, owner decision 2026-12-17): the mic row gives no print.
/// What is on the mic under a remote person's name is that person heard through the speakers, or the
/// mic owner's own speech the diarizer filed with it — measured on real calls: such a row's print was
/// the mic owner's voice.
@Suite struct SpeakerNameOnBothSidesTests {
    typealias T = SpeakerPrintExtractorTests

    static func row(_ track: String, _ label: String) -> SpeakerRow { SpeakerRow(track: track, label: label) }

    @Test func aMicRowNamedAsARemoteRowGivesNoPrint() {
        let plan = SpeakerPrintExtractor.plan(json: T.transcript(
            T.lines("Anna", "remote", from: 0, count: 4, seconds: 5)
                + T.lines("Anna", "local", from: 100, count: 4, seconds: 5)
                + T.lines("Ben", "local", from: 200, count: 4, seconds: 5)))
        #expect(plan.skipped[Self.row("local", "Anna")] == .nameOnBothSides)
        #expect(plan.spans[Self.row("local", "Anna")] == nil)
        #expect(T.total(plan.spans[Self.row("remote", "Anna")]) > 10, "the far end's own row is the person")
        #expect(T.total(plan.spans[Self.row("local", "Ben")]) > 10)
    }

    @Test func aNameIsTheSameAsTheStoreComparesNames() {
        let plan = SpeakerPrintExtractor.plan(json: T.transcript(
            T.lines("Ánna  Lee", "remote", from: 0, count: 4, seconds: 5)
                + T.lines(" anna lee", "local", from: 100, count: 4, seconds: 5)))
        #expect(plan.skipped[Self.row("local", " anna lee")] == .nameOnBothSides)
    }

    @Test func aPipelineLabelOnBothSidesIsNotAName() {
        // An old single-namespace transcript: "Speaker 1" on each side is two different clusters.
        let plan = SpeakerPrintExtractor.plan(json: T.transcript(
            T.lines("Speaker 1", "remote", from: 0, count: 4, seconds: 5)
                + T.lines("Speaker 1", "local", from: 100, count: 4, seconds: 5)))
        #expect(plan.skipped.isEmpty)
        #expect(plan.spans.count == 2)
    }

    @Test func theRemoteRowCountsEvenWhenItGivesNoPrintItself() {
        // The remote row of that name has only flagged lines: the name is still on both sides.
        let plan = SpeakerPrintExtractor.plan(json: T.transcript(
            [T.line("Anna", "remote", 0, 5, flag: "filtered")] + T.lines("Anna", "local", from: 100, count: 4, seconds: 5)))
        #expect(plan.skipped[Self.row("local", "Anna")] == .nameOnBothSides)
    }

    @Test func theRuleHoldsWhenOnlyTheMicChannelIsAskedFor() {
        let plan = SpeakerPrintExtractor.plan(
            json: T.transcript(T.lines("Anna", "remote", from: 0, count: 4, seconds: 5)
                + T.lines("Anna", "local", from: 100, count: 4, seconds: 5)),
            tracks: ["local"])
        #expect(plan.skipped == [Self.row("local", "Anna"): .nameOnBothSides])
    }

    @Test func anEchoVerdictStillSaysEchoVoice() {
        let plan = SpeakerPrintExtractor.plan(json: T.transcript(
            T.lines("Anna", "remote", from: 0, count: 4, seconds: 5) + T.lines("Anna", "local", from: 100, count: 4, seconds: 5),
            metadata: ["echo_clusters": [["track": "local", "label": "Local Speaker 2", "verdict": "echo", "segments": 4,
                                          "matched_segments": 3, "seconds": 20.0, "matched_seconds": 15.0] as [String: Any]],
                       "speaker_names": ["Local Speaker 2": "Anna"]]))
        #expect(plan.skipped[Self.row("local", "Anna")] == .echoVoice)
    }

    @Test func aRowNamedOnBothSidesIsNeverReadOrEmbedded() async {
        let embedder = T.FakeEmbedder(), audio = T.FakeAudio()
        let extraction = await SpeakerPrintExtractor.extract(
            json: T.transcript(T.lines("Anna", "remote", from: 0, count: 4, seconds: 5)
                + T.lines("Anna", "local", from: 100, count: 4, seconds: 5)),
            mode: .on, embedder: embedder, audio: audio)
        #expect(extraction.candidates.map(\.row) == [Self.row("remote", "Anna")])
        #expect(extraction.skipped == [Self.row("local", "Anna"): .nameOnBothSides])
        #expect(embedder.embeds.count == 1)
        #expect(audio.reads.allSatisfy { !$0.isLocal })
    }
}

/// A processed chunk's prints (#68): recipe 1 on the chunk's own lines, read from the files the
/// diarizer read. Synthetic levels and a fake embedder: no voice anywhere.
@Suite struct SpeakerChunkExtractionTests {
    typealias T = SpeakerPrintExtractorTests

    static let system = URL(fileURLWithPath: "/chunks/meeting-0.wav"), mic = URL(fileURLWithPath: "/chunks/cleaned-mic.wav")
    static let files = ["remote": system, "local": mic]

    static func line(_ speaker: String, _ source: String, _ start: Double, _ end: Double, echo: Bool = false, filtered: Bool = false) -> LabeledSegment {
        var segment = LabeledSegment(start: start, end: end, speaker: speaker, text: "words", source: source)
        segment.echo = echo
        segment.filtered = filtered
        return segment
    }

    static func lines(_ speaker: String, _ source: String, from start: Double, count: Int, seconds: Double = 5) -> [LabeledSegment] {
        (0..<count).map { line(speaker, source, start + Double($0) * (seconds + 1), start + Double($0) * (seconds + 1) + seconds) }
    }

    func embed(
        _ segments: [LabeledSegment], echo: Set<String> = [], diarized: Set<String> = ["remote", "local"],
        embedder: T.FakeEmbedder = T.FakeEmbedder(), audio: T.FakeAudio = T.FakeAudio()
    ) async -> SpeakerPrintExtractor.ChunkPrints? {
        await SpeakerPrintExtractor.embedChunk(segments: segments, echoLabels: echo, diarizedTracks: diarized,
                                               audio: Self.files, embedder: embedder, reader: audio)
    }

    @Test func eachRowIsEmbeddedOnceFromItsOwnStreamsFileAtTheChunksTimes() async throws {
        let embedder = T.FakeEmbedder(), audio = T.FakeAudio()
        audio.levels = ["meeting-0.wav": 0, "cleaned-mic.wav": 1]
        let prints = try #require(await embed(
            Self.lines("Remote Speaker 1", "remote", from: 0, count: 3) + Self.lines("Local Speaker 1", "local", from: 100, count: 2),
            embedder: embedder, audio: audio))

        let remote = try #require(prints.rows[T.remote1]), local = try #require(prints.rows[T.local1])
        #expect(remote.count == 3 && local.count == 2)
        #expect(remote.allSatisfy { abs($0.seconds - 4.7) < 0.01 }, "trimmed 0.15 s at each end")
        #expect(remote.allSatisfy { $0.unit == T.direction(0) } && local.allSatisfy { $0.unit == T.direction(1) })
        #expect(embedder.embeds.count == 2, "one call per row")
        #expect(prints.model.recipe == SpeakerPrintExtractor.recipeVersion)
        let remoteReads = audio.reads.filter { $0.url == Self.system }, localReads = audio.reads.filter { $0.url == Self.mic }
        #expect(remoteReads.count == 3 && localReads.count == 2)
        #expect(Set(remoteReads.map(\.start)) == [0.15, 6.15, 12.15], "chunk time, no offset")
        #expect(localReads.allSatisfy(\.isLocal) && remoteReads.allSatisfy { !$0.isLocal })
    }

    @Test func aChunkWithLittleOfASpeakerStillGivesWhatItHas() async throws {
        // Ten seconds are asked of the recording, not of each chunk.
        let prints = try #require(await embed(Self.lines("Remote Speaker 1", "remote", from: 0, count: 1)))
        #expect(prints.rows[T.remote1]?.count == 1)
    }

    @Test func aVectorOfAnyLengthIsKeptAsItsDirection() async throws {
        let embedder = T.FakeEmbedder()
        embedder.growth = 3
        let prints = try #require(await embed(Self.lines("Remote Speaker 1", "remote", from: 0, count: 3), embedder: embedder))
        #expect(prints.rows[T.remote1]?.allSatisfy { abs(VoiceprintMath.cosine($0.unit, $0.unit)! - 1) < 1e-6 && abs($0.unit[0] - 1) < 1e-6 } == true)
    }

    @Test func echoAndFlaggedLinesAndEchoVoicesGiveNothing() async throws {
        let embedder = T.FakeEmbedder()
        let prints = try #require(await embed(
            Self.lines("Remote Speaker 1", "remote", from: 0, count: 2)
                + [Self.line("Local Speaker 1", "local", 100, 105, echo: true), Self.line("Local Speaker 1", "local", 110, 115, filtered: true),
                   Self.line("Local Speaker 1", "local", 120, 125)]
                + Self.lines("Local Speaker 2", "local", from: 200, count: 2),
            echo: ["Local Speaker 2"], embedder: embedder))
        #expect(prints.rows[T.local1]?.count == 1, "only the unflagged line")
        #expect(prints.rows[T.local2] == nil, "judged the other side's voice")
        #expect(embedder.embeds.count == 2)
    }

    @Test func aMicLineUnderTheFarEndsSpeechGivesNothing() async throws {
        let prints = try #require(await embed(
            Self.lines("Remote Speaker 1", "remote", from: 0, count: 2)
                + [Self.line("Local Speaker 1", "local", 3, 8), Self.line("Local Speaker 1", "local", 50, 55)]))
        #expect(prints.rows[T.local1]?.count == 1)
    }

    @Test func aStreamTheDiarizerDidNotLabelGivesNothing() async throws {
        let prints = try #require(await embed(
            Self.lines("Remote Speaker 1", "remote", from: 0, count: 2) + Self.lines("Local Speaker 1", "local", from: 100, count: 2),
            diarized: ["remote"]))
        #expect(Set(prints.rows.keys) == [T.remote1])
    }

    @Test func unattributedLinesGiveNothing() async {
        let embedder = T.FakeEmbedder()
        let prints = await embed(Self.lines("Remote Unknown", "remote", from: 0, count: 3) + Self.lines(SpeakerAssignment.unknownSpeaker, "local", from: 100, count: 3),
                                 embedder: embedder)
        #expect(prints == nil)
        #expect(embedder.embeds.isEmpty && embedder.identityCalls == 0, "nothing to embed: the model is not asked what it is")
    }

    @Test func aRowWhoseEmbeddingFailsIsLeftOutAndTheOthersKept() async throws {
        let embedder = T.FakeEmbedder()
        embedder.rewrite = { vectors in vectors.count == 2 ? [] : vectors }
        let prints = try #require(await embed(
            Self.lines("Remote Speaker 1", "remote", from: 0, count: 2) + Self.lines("Local Speaker 1", "local", from: 100, count: 3),
            embedder: embedder))
        #expect(Set(prints.rows.keys) == [T.local1], "a row is never printed from part of an answer")
    }

    @Test func aChunksOwnFileIsReadAsTheMeanOfItsChannels() async throws {
        // No reader handed in: the chunk's own. A stream written with two channels is read as the
        // diarizer read it, never as an archive's left or right.
        let folder = try T.Folder()
        let mic = folder.url.appendingPathComponent("meeting-0_mic.wav")
        try T.writeWav(mic, sections: [(8, [0.2, 0.6])])
        let prints = try #require(await SpeakerPrintExtractor.embedChunk(
            segments: [Self.line("Local Speaker 1", "local", 1, 7)], echoLabels: [], diarizedTracks: ["local"],
            audio: ["local": mic], embedder: T.FakeEmbedder()))
        let unit = try #require(prints.rows[T.local1]?.first?.unit)
        #expect(VoiceprintMath.cosine(unit, T.direction(0.4))! > 0.9999)
        #expect(VoiceprintMath.cosine(unit, T.direction(0.2))! < 0.96, "the left channel alone would be this")
    }

    @Test func aChunkWithNoLineLongEnoughAsksNothingOfTheModel() async throws {
        let embedder = T.FakeEmbedder(), audio = T.FakeAudio()
        let short = (0..<6).map { Self.line("Remote Speaker 1", "remote", Double($0) * 3, Double($0) * 3 + 1.5) }
        #expect(await embed(short, embedder: embedder, audio: audio) == nil)
        #expect(embedder.identityCalls == 0 && embedder.embeds.isEmpty && audio.reads.isEmpty)
    }

    @Test func anEchoVerdictIsAboutTheMicsClusters() async throws {
        // A single-namespace chunk: the far end's "Speaker 1" is not the mic's "Speaker 1".
        let prints = try #require(await embed(
            Self.lines("Speaker 1", "remote", from: 0, count: 3) + Self.lines("Speaker 1", "local", from: 100, count: 3), echo: ["Speaker 1"]))
        #expect(Set(prints.rows.keys) == [SpeakerRow(track: "remote", label: "Speaker 1")])
    }

    @Test func aFileThatReadsEmptyOrAnEmbeddingThatFailsGivesNoChunkPrint() async throws {
        let embedder = T.FakeEmbedder(), audio = T.FakeAudio()
        audio.empty = ["meeting-0.wav"]
        #expect(await embed(Self.lines("Remote Speaker 1", "remote", from: 0, count: 3), embedder: embedder, audio: audio) == nil)
        #expect(embedder.embeds.isEmpty, "nothing read, nothing to embed")

        let failing = T.FakeEmbedder()
        failing.embedError = T.Boom()
        #expect(await embed(Self.lines("Remote Speaker 1", "remote", from: 0, count: 3), embedder: failing) == nil)
    }

    @Test func aVectorOfAnotherLengthLeavesItsRowOut() async throws {
        let embedder = T.FakeEmbedder()
        embedder.rewrite = { vectors in vectors.count == 2 ? [vectors[0], [1, 0, 0]] : vectors }
        let prints = try #require(await embed(
            Self.lines("Remote Speaker 1", "remote", from: 0, count: 2) + Self.lines("Local Speaker 1", "local", from: 100, count: 3),
            embedder: embedder))
        #expect(Set(prints.rows.keys) == [T.local1])
    }

    @Test func aRowTakesAtMostAMinuteOfAChunk() async throws {
        let embedder = T.FakeEmbedder()
        let prints = try #require(await embed(Self.lines("Remote Speaker 1", "remote", from: 0, count: 40, seconds: 5), embedder: embedder))
        let seconds = prints.rows[T.remote1]?.reduce(0) { $0 + $1.seconds } ?? 0
        #expect(abs(seconds - 60) < 0.1, "all the recording's pool can take from one chunk")
    }

    @Test func aSingleStreamChunksLinesAreTheOneFiles() async throws {
        let audio = T.FakeAudio()
        let prints = try #require(await embed(Self.lines("Speaker 1", "", from: 0, count: 3), diarized: ["remote"], audio: audio))
        #expect(Set(prints.rows.keys) == [SpeakerRow(track: "remote", label: "Speaker 1")])
        #expect(audio.reads.allSatisfy { $0.url == Self.system })
    }

    @Test func aFileThatCannotBeReadGivesNothingForItsStream() async throws {
        let audio = T.FakeAudio()
        audio.failing = ["cleaned-mic.wav"]
        let prints = try #require(await embed(
            Self.lines("Remote Speaker 1", "remote", from: 0, count: 2) + Self.lines("Local Speaker 1", "local", from: 100, count: 2),
            audio: audio))
        #expect(Set(prints.rows.keys) == [T.remote1])
    }

    @Test func anEmbedderThatCannotSayWhatItIsGivesNothing() async {
        let embedder = T.FakeEmbedder()
        embedder.identityError = T.Boom()
        #expect(await embed(Self.lines("Remote Speaker 1", "remote", from: 0, count: 2), embedder: embedder) == nil)
        #expect(embedder.embeds.isEmpty)
    }
}

/// A re-detect's prints come from the channel it decoded: 16 kHz samples on the transcript's timeline.
@Suite struct SpeakerTimelineExtractionTests {
    typealias T = SpeakerPrintExtractorTests

    @Test func aLinePastTheEndOfTheDecodedChannelIsReadAsFarAsItGoes() async throws {
        // Lines to 71 s, a channel of 30 s (an archive cut short): what is there is read, nothing traps.
        let json = T.transcript(T.lines("Remote Speaker 1", "remote", from: 0, count: 12, seconds: 5), audio: [T.chunk("a")])
        let timeline = [Float](repeating: 0.5, count: 30 * 16_000 + 4_000)
        let embedder = T.FakeEmbedder()
        let extraction = await SpeakerPrintExtractor.extract(json: json, track: "remote", mode: .on, embedder: embedder, timeline: timeline)
        let print = try #require(extraction.candidates.first)
        #expect(print.row == T.remote1)
        #expect(embedder.embeds.first?.samples == 5 * 75_200 + 1_600, "five whole lines, and the sixth to the channel's end")
        #expect(VoiceprintMath.cosine(print.vector, T.direction(0.5))! > 0.999)
    }

    @Test func aChannelWithNothingDecodedGivesNoPrint() async throws {
        let json = T.transcript(T.lines("Remote Speaker 1", "remote", from: 0, count: 6, seconds: 5), audio: [T.chunk("a")])
        let extraction = await SpeakerPrintExtractor.extract(json: json, track: "remote", mode: .on, embedder: T.FakeEmbedder(), timeline: [])
        #expect(extraction.candidates.isEmpty)
    }
}

/// A chunk's own WAV holds one stream whatever its channel count: read as its mean, as the diarizer reads it.
@Suite struct SpeakerSpanMixdownTests {
    typealias T = SpeakerPrintExtractorTests

    @Test func aChunksFileIsReadAsTheMeanOfItsChannelsAndAnArchiveAsOneOfThem() throws {
        let folder = try T.Folder()
        let stereo = folder.url.appendingPathComponent("stream.wav")
        try T.writeWav(stereo, sections: [(4, [0.2, 0.6])])
        let span = SpeakerSampleLocation(url: stereo, start: 1, end: 3, isLocal: false)
        func mean(_ samples: [Float]) -> Float { samples.reduce(0, +) / Float(max(samples.count, 1)) }

        let mixed = try SpeakerSpanAudio(mixdown: true).samples(at: span)
        #expect(mixed.count == 32_000)
        #expect(abs(mean(mixed) - 0.4) < 0.001)
        // The archive's convention, unchanged: R for the far end, L for the mic, never a mix.
        #expect(abs(mean(try SpeakerSpanAudio().samples(at: span)) - 0.6) < 0.001)
        let mic = SpeakerSampleLocation(url: stereo, start: 1, end: 3, isLocal: true)
        #expect(abs(mean(try SpeakerSpanAudio().samples(at: mic)) - 0.2) < 0.001)
        #expect(!SpeakerSpanAudio().mixdown)
    }

    @Test func aMonoFileIsItsOneChannelEitherWay() throws {
        let folder = try T.Folder()
        let mono = folder.url.appendingPathComponent("mono.wav")
        try T.writeWav(mono, sections: [(4, [0.3])])
        let span = SpeakerSampleLocation(url: mono, start: 1, end: 3, isLocal: true)
        #expect(try SpeakerSpanAudio(mixdown: true).samples(at: span) == SpeakerSpanAudio().samples(at: span))
    }
}

/// A recording's chunk prints pooled per speaker at finalize.
@Suite struct SpeakerChunkPoolingTests {
    typealias T = SpeakerPrintExtractorTests
    typealias Span = SpeakerPrintExtractor.EmbeddedSpan

    static let model = VoiceprintModelIdentity(provider: "test", revision: "r1", digest: "abc", dimension: T.dimension, recipe: 1)

    static func chunk(_ rows: [SpeakerRow: [Span]], model: VoiceprintModelIdentity = model) -> SpeakerPrintExtractor.ChunkPrints {
        SpeakerPrintExtractor.ChunkPrints(model: model, rows: rows)
    }
    static func spans(_ count: Int, seconds: Double, level: Float) -> [Span] {
        (0..<count).map { _ in Span(seconds: seconds, unit: T.direction(level)) }
    }

    @Test func aSpeakersChunksArePooledUnderTheTranscriptsLabel() throws {
        let prints = SpeakerChunkPrints()
        prints.add(Self.chunk([T.remote1: Self.spans(2, seconds: 5, level: 0)]), chunk: 0)
        // In chunk 1 the same person is the chunk's "Remote Speaker 2".
        prints.add(Self.chunk([T.remote2: Self.spans(2, seconds: 5, level: 0), T.remote1: Self.spans(3, seconds: 5, level: 1)]), chunk: 1)
        let candidates = prints.candidates(mapping: [
            0: ["Remote Speaker 1": "Remote Speaker 1"],
            1: ["Remote Speaker 2": "Remote Speaker 1", "Remote Speaker 1": "Remote Speaker 2"],
        ])
        let first = try #require(candidates.first { $0.row == T.remote1 }), second = try #require(candidates.first { $0.row == T.remote2 })
        #expect(abs(first.seconds - 20) < 1e-9 && abs(second.seconds - 15) < 1e-9)
        #expect(first.vector == T.direction(0) && second.vector == T.direction(1))
        #expect(first.model == Self.model)
        #expect(prints.chunkCount == 2)
    }

    @Test func aLabelTheMappingDoesNotKnowKeepsItsOwnName() {
        let prints = SpeakerChunkPrints()
        prints.add(Self.chunk([T.local1: Self.spans(3, seconds: 5, level: 0)]), chunk: 4)
        #expect(prints.candidates(mapping: [:]).map(\.row) == [T.local1])
        #expect(prints.candidates(mapping: [4: ["Remote Speaker 9": "x"]]).map(\.row) == [T.local1])
    }

    @Test func theSameLabelOnTheTwoChannelsIsTwoRows() {
        let remote = SpeakerRow(track: "remote", label: "Speaker 1"), local = SpeakerRow(track: "local", label: "Speaker 1")
        let prints = SpeakerChunkPrints()
        prints.add(Self.chunk([remote: Self.spans(3, seconds: 5, level: 0), local: Self.spans(3, seconds: 5, level: 1)]), chunk: 0)
        #expect(Set(prints.candidates(mapping: [:]).map(\.row)) == [remote, local])
    }

    @Test func underTenSecondsInAllIsNoPrint() {
        let prints = SpeakerChunkPrints()
        prints.add(Self.chunk([T.remote1: Self.spans(1, seconds: 4.7, level: 0)]), chunk: 0)
        prints.add(Self.chunk([T.remote1: Self.spans(1, seconds: 4.7, level: 0)]), chunk: 1)
        #expect(prints.candidates(mapping: [:]).isEmpty)
        prints.add(Self.chunk([T.remote1: Self.spans(1, seconds: 4.7, level: 0)]), chunk: 2)
        #expect(prints.candidates(mapping: [:]).count == 1, "three chunks of it make fourteen seconds")
    }

    @Test func speechIsTakenLongestFirstUntilSixtySeconds() throws {
        let prints = SpeakerChunkPrints()
        // Seven long spans of one direction (63 s) and many short ones of another: only the long ones count,
        // and the last of them only for the room that is left.
        prints.add(Self.chunk([T.remote1: Self.spans(10, seconds: 3, level: 1)]), chunk: 0)
        prints.add(Self.chunk([T.remote1: Self.spans(7, seconds: 9, level: 0)]), chunk: 1)
        let print = try #require(prints.candidates(mapping: [:]).first)
        #expect(abs(print.seconds - 60) < 1e-9)
        #expect(print.vector == T.direction(0))
        #expect(abs(print.consistency - 1) < 1e-6)
    }

    @Test func consistencyIsTheSpansMeanCosineToThePrint() throws {
        let prints = SpeakerChunkPrints()
        prints.add(Self.chunk([T.remote1: Self.spans(2, seconds: 5, level: 0) + Self.spans(2, seconds: 5, level: 1)]), chunk: 0)
        let print = try #require(prints.candidates(mapping: [:]).first)
        #expect(abs(print.consistency - cos(Double.pi / 4)) < 1e-5, "two directions a right angle apart")
        let one = SpeakerChunkPrints()
        one.add(Self.chunk([T.remote1: [Span(seconds: 12, unit: T.direction(0))]]), chunk: 0)
        #expect(one.candidates(mapping: [:]).first?.consistency == 0, "one span says nothing about being one voice")
    }

    @Test func aChunkProcessedAgainReplacesItsPrints() {
        let prints = SpeakerChunkPrints()
        prints.add(Self.chunk([T.remote1: Self.spans(3, seconds: 5, level: 0)]), chunk: 0)
        prints.add(Self.chunk([T.remote1: Self.spans(3, seconds: 5, level: 1)]), chunk: 0)
        #expect(prints.chunkCount == 1)
        #expect(prints.candidates(mapping: [:]).first?.vector == T.direction(1))
    }

    @Test func chunksEmbeddedByAnotherModelAreLeftOut() {
        let other = VoiceprintModelIdentity(provider: "test", revision: "r2", digest: "def", dimension: T.dimension, recipe: 1)
        let prints = SpeakerChunkPrints()
        prints.add(Self.chunk([T.remote1: Self.spans(3, seconds: 5, level: 0)], model: other), chunk: 0)
        prints.add(Self.chunk([T.remote1: Self.spans(3, seconds: 5, level: 1)]), chunk: 1)
        let candidates = prints.candidates(mapping: [:])
        #expect(candidates.map(\.model) == [Self.model], "the model of the latest chunk")
        #expect(candidates.first?.vector == T.direction(1))
    }

    @Test func aChunkTheRecordingDoesNotHoldGivesNothing() {
        // Processed, then never registered in the session (its archive failed): its lines are not in the
        // transcript, and its labels are no speaker of it.
        let prints = SpeakerChunkPrints()
        prints.add(Self.chunk([T.remote1: Self.spans(3, seconds: 5, level: 0)]), chunk: 0)
        prints.add(Self.chunk([T.remote1: Self.spans(3, seconds: 5, level: 1)]), chunk: 1)
        let kept = prints.candidates(mapping: [:], only: [0])
        #expect(kept.count == 1)
        #expect(kept.first?.vector == T.direction(0))
        #expect(kept.first.map { abs($0.seconds - 15) < 1e-9 } == true)
    }

    @Test func aSpanThatIsNotADirectionOfTheModelsLengthIsLeftOut() {
        let prints = SpeakerChunkPrints()
        prints.add(Self.chunk([T.remote1: Self.spans(3, seconds: 5, level: 0) + [Span(seconds: 30, unit: [1, 0]), Span(seconds: .nan, unit: T.direction(1))]]), chunk: 0)
        let print = prints.candidates(mapping: [:]).first
        #expect(print?.vector == T.direction(0))
        #expect(print.map { abs($0.seconds - 15) < 1e-9 } == true)
    }
}
