import AVFoundation
import Foundation
import Testing
@testable import TranscriberCore

/// The measurement behind speaker memory's thresholds (#68, docs/specs/speaker-memory.md §6).
/// Local and env-gated, never a CI job: it needs 3.5 GB of public audio and about an hour.
///
///     bash scripts/fetch-speaker-calibration-fixtures.sh
///     PARLEY_SPEAKER_CALIBRATION=fixtures/speaker-calibration bash scripts/swift-test.sh SpeakerMemoryCalibration
///
/// `PARLEY_SPEAKER_CALIBRATION_PARTS` picks parts (`scores`, `units`, `pipeline`, `cost`; all by
/// default). Rendered audio and line lists are kept under `<dir>/work`, the numbers are written to
/// `<dir>/results`. The report is docs/benchmarks/2026-12-speaker-memory-calibration.md.
///
/// **Audio.** AMI Meeting Corpus close-talk headset files (one person each, the neighbours as bleed),
/// listed with their corpus speaker ids in scripts/speaker-calibration-fixtures.tsv. 52 speakers; 16 of
/// them ("genuine") in three sessions of their series (a, b, c), 36 in one (a).
///
/// **Conditions**, each rendered through the app's own archive (`AudioArchiver`, 48 kHz stereo AAC at
/// the default 64 kbit/s; a meeting's headsets are paired, one on the mic channel, one on the system
/// channel): `archive` as it is, `narrow` band-limited to 4 kHz first (an 8 kHz call), `bleed` with the
/// pair's other person mixed in at −12 dB. `mix` puts both people of a pair on one channel at full
/// level: a row that really is two voices.
///
/// **Prints** come from the production `SpeakerPrintExtractor.extract`, over a transcript whose lines
/// are the wearer's speech by the corpus's own manual segmentation (`segments/` of
/// ami_public_manual_1.6.2), less every stretch where the annotation has someone else speaking. The
/// `pipeline` part checks that shortcut against the real pipeline's own lines.
///
/// The spec's shortcut (`VadSpeechMap` chunks no more than 15 dB under the channel's loudest decile of
/// speech) was the first run and is kept behind `PARLEY_SPEAKER_CALIBRATION_LINES=vad`: on these
/// headsets it does not isolate the wearer (it found 641 s of "speech" on a headset whose wearer has
/// 22 annotated segments), so its "impostor" pairs from one room partly compare a voice with itself.
/// The report gives both runs.
///
/// **Trials.** Enrol on session a (60 s). Probe with 10 / 20 / 40 / 60 s of session c; a one-session
/// speaker's probe is from session a, and is only ever compared with other people's enrolments.
/// Genuine: the same corpus speaker id. Impostor: every probe against every other speaker's enrolment
/// (52 × 51 = 2,652 per condition pair and probe length when everyone has enough speech; a person
/// with under 20 s of it in a meeting cannot be enrolled, and the result says how many). Two-session
/// enrolment adds session b.
///
/// **The rules that set the constants** were written here before any score was computed:
/// - `auto` = the highest impostor score over every condition pair, both enrolments, at probes of 20 s
///   or more, plus 0.05, rounded up to 0.01.
/// - Genuine rejections at `auto` are counted over the nine condition pairs and the probes of 20 s or
///   more, pooled. Over 50 % with one session and not with two: `auto_min_recordings` = 2. Over 50 %
///   either way: no recognition (calibration stays nil).
/// - `suggest` = the lowest threshold (0.01 steps) at which a wrong person tops the list for at most
///   5 % of the probes of 10 s or more whose own speaker is not enrolled (51 others are), pooled.
/// - `consistency` = halfway between the 5th percentile of clean prints (`archive`, 20 s or more) and
///   the 95th percentile of `bleed` prints. Only a threshold if the first is the larger.
/// - Zero accepts in N impostor trials bounds the rate near 3/N, not at zero.
///
/// No vector is written anywhere: prints live in this process and go with it (AGENTS.md "Voice prints").
@Suite(.serialized, .timeLimit(.minutes(480))) struct SpeakerMemoryCalibrationRun {

    // MARK: - Environment

    static var directory: URL? {
        guard let path = ProcessInfo.processInfo.environment["PARLEY_SPEAKER_CALIBRATION"], !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
        return url.standardizedFileURL
    }

    static func runs(_ part: String) -> Bool {
        guard directory != nil else { return false }
        guard let parts = ProcessInfo.processInfo.environment["PARLEY_SPEAKER_CALIBRATION_PARTS"], !parts.isEmpty else { return true }
        return parts.split(separator: ",").map(String.init).contains(part)
    }

    static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func folder(_ name: String) throws -> URL {
        let url = try #require(directory).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - The manifest

    struct Fixture {
        let file: String, group: String, meeting: String, session: String
        let channel: Int, speaker: String
        var isGenuine: Bool { group == "genuine" }
        /// Its meeting's headsets are paired 0+1 and 2+3: the even one on the mic channel.
        var pair: Int { channel / 2 }
        var track: String { channel % 2 == 0 ? SpeakerRow.localTrack : SpeakerRow.remoteTrack }
    }

    static func manifest() throws -> [Fixture] {
        let text = try String(contentsOf: repoRoot.appendingPathComponent("scripts/speaker-calibration-fixtures.tsv"), encoding: .utf8)
        return text.split(separator: "\n").compactMap { line in
            guard !line.hasPrefix("#") else { return nil }
            let f = line.split(separator: "\t").map(String.init)
            guard f.count == 7, let channel = Int(f[4]) else { return nil }
            return Fixture(file: f[0], group: f[1], meeting: f[2], session: f[3], channel: channel, speaker: f[5])
        }
    }

    // MARK: - Lines: where the wearer speaks

    struct Lines: Codable {
        let seconds: Double
        let lines: [[Double]]
    }

    static let vadChunk = 4096
    static let levelWindowDB = 15.0

    /// `PARLEY_SPEAKER_CALIBRATION_LINES=vad`: the first run's lines (the VAD and a level window), kept
    /// so that run can be repeated. Default: the corpus's own segments.
    static var linesFromVAD: Bool { ProcessInfo.processInfo.environment["PARLEY_SPEAKER_CALIBRATION_LINES"] == "vad" }

    /// `corpusResources/meetings.xml`: [meeting][channel] → (the annotation's agent letter, the global speaker id).
    static func meetings() throws -> [String: [Int: (agent: String, speaker: String)]] {
        let url = try #require(directory).appendingPathComponent("annotations/corpusResources/meetings.xml")
        let text = try String(contentsOf: url, encoding: .isoLatin1)
        func attribute(_ name: String, in tag: Substring) -> String? {
            guard let range = tag.range(of: "\(name)=\"") else { return nil }
            return String(tag[range.upperBound...].prefix { $0 != "\"" })
        }
        var result: [String: [Int: (agent: String, speaker: String)]] = [:]
        for block in text.components(separatedBy: "<meeting ").dropFirst() {
            guard let meeting = attribute("observation", in: Substring(block)) else { continue }
            for tag in block.components(separatedBy: "<speaker ").dropFirst() {
                let tag = Substring(tag.prefix { $0 != ">" })
                guard let channel = attribute("channel", in: tag).flatMap(Int.init),
                      let agent = attribute("nxt_agent", in: tag), let speaker = attribute("global_name", in: tag) else { continue }
                result[meeting, default: [:]][channel] = (agent, speaker)
            }
        }
        return result
    }

    /// The (start, end) of every segment the annotation gives one person in one meeting.
    static func segments(meeting: String, agent: String) throws -> [(Double, Double)] {
        let url = try #require(directory).appendingPathComponent("annotations/segments/\(meeting).\(agent).segments.xml")
        let text = try String(contentsOf: url, encoding: .isoLatin1)
        return text.components(separatedBy: "<segment ").dropFirst().compactMap { tag in
            func number(_ name: String) -> Double? {
                guard let range = tag.range(of: "\(name)=\"") else { return nil }
                return Double(tag[range.upperBound...].prefix { $0 != "\"" })
            }
            guard let start = number("transcriber_start"), let end = number("transcriber_end"), end > start else { return nil }
            return (start, end)
        }.sorted { $0.0 < $1.0 }
    }

    /// The wearer's lines by the corpus's manual segmentation: each of the person's segments, less
    /// every stretch where the annotation has someone else in the room speaking.
    static func annotatedLines(of fixture: Fixture, meetings: [String: [Int: (agent: String, speaker: String)]]) throws -> Lines {
        let people = try #require(meetings[fixture.meeting], "no such meeting in meetings.xml: \(fixture.meeting)")
        let wearer = try #require(people[fixture.channel])
        #expect(wearer.speaker == fixture.speaker, "\(fixture.file): the manifest says \(fixture.speaker), meetings.xml says \(wearer.speaker)")
        let own = try segments(meeting: fixture.meeting, agent: wearer.agent)
        let others = try people.filter { $0.key != fixture.channel }.flatMap { try segments(meeting: fixture.meeting, agent: $0.value.agent) }
            .sorted { $0.0 < $1.0 }
        var lines: [[Double]] = []
        for (start, end) in own {
            var cursor = start
            for other in others where other.1 > cursor && other.0 < end {
                if other.0 > cursor { lines.append([cursor, other.0]) }
                cursor = max(cursor, other.1)
                if cursor >= end { break }
            }
            if cursor < end { lines.append([cursor, end]) }
        }
        let url = try #require(directory).appendingPathComponent(fixture.file)
        let file = try AVAudioFile(forReading: url)
        return Lines(seconds: Double(file.length) / file.processingFormat.sampleRate, lines: lines)
    }

    /// The wearer's lines in a headset file by the VAD and a level window, cached beside the audio.
    static func lines(of fixture: Fixture, vad: VadSpeechMap) async throws -> Lines {
        let cache = try folder("work/lines-vad").appendingPathComponent(fixture.file + ".json")
        if let data = try? Data(contentsOf: cache), let lines = try? JSONDecoder().decode(Lines.self, from: data) { return lines }
        let samples = try AudioDecode.mono16kHzFloat(contentsOf: try #require(directory).appendingPathComponent(fixture.file))
        let regions = try #require(try await vad.analyze(samples: samples), "the VAD model is not cached")
        // Level of each VAD chunk, in dB.
        var levels = [Double](repeating: -200, count: regions.count)
        for index in regions.indices {
            let from = index * vadChunk, to = min(samples.count, from + vadChunk)
            guard to > from else { continue }
            var sum = 0.0
            for i in from..<to { sum += Double(samples[i]) * Double(samples[i]) }
            levels[index] = 10 * log10(max(sum / Double(to - from), 1e-20))
        }
        let speech = regions.indices.filter { regions[$0].probability >= 0.5 }
        let sorted = speech.map { levels[$0] }.sorted()
        let decile = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.9))]
        let kept = speech.filter { levels[$0] >= decile - levelWindowDB }
        // Consecutive chunks, a gap of up to two chunks bridged (a pause inside a sentence).
        var lines: [[Double]] = []
        var start: Int?, last = 0
        for index in kept {
            if let s = start, index - last > 3 {
                lines.append([regions[s].start, regions[last].end])
                start = index
            } else if start == nil {
                start = index
            }
            last = index
        }
        if let s = start { lines.append([regions[s].start, regions[last].end]) }
        let result = Lines(seconds: Double(samples.count) / 16_000, lines: lines)
        try JSONEncoder().encode(result).write(to: cache)
        return result
    }

    // MARK: - Rendering the conditions

    enum Condition: String, CaseIterable, Codable {
        case archive, narrow, bleed
    }

    static let bleedGain = Float(pow(10, -12.0 / 20))

    static func archiveURL(meeting: String, pair: Int, condition: String) throws -> URL {
        try folder("work/audio").appendingPathComponent("\(meeting).\(condition).p\(pair).m4a")
    }

    /// A meeting pair's archives, one per condition (and `mix` when asked), unless already rendered.
    static func render(meeting: String, pair: Int, fixtures: [Fixture], mix: Bool) async throws {
        var wanted = Condition.allCases.map(\.rawValue)
        if mix { wanted.append("mix") }
        let missing = try wanted.filter { !FileManager.default.fileExists(atPath: try archiveURL(meeting: meeting, pair: pair, condition: $0).path) }
        guard !missing.isEmpty else { return }
        let directory = try #require(directory)
        func headset(_ channel: Int) throws -> [Float] {
            let fixture = try #require(fixtures.first { $0.meeting == meeting && $0.channel == channel })
            return try AudioDecode.mono16kHzFloat(contentsOf: directory.appendingPathComponent(fixture.file))
        }
        var mic = try headset(pair * 2), system = try headset(pair * 2 + 1)
        let count = max(mic.count, system.count)
        mic += [Float](repeating: 0, count: count - mic.count)
        system += [Float](repeating: 0, count: count - system.count)

        for condition in missing {
            var left = mic, right = system
            switch condition {
            case "narrow":
                left = try AudioDecode.resample(try AudioDecode.resample(mic, from: 16_000, to: 8_000), from: 8_000, to: 16_000)
                right = try AudioDecode.resample(try AudioDecode.resample(system, from: 16_000, to: 8_000), from: 8_000, to: 16_000)
            case "bleed":
                for i in 0..<count {
                    left[i] = mic[i] + bleedGain * system[i]
                    right[i] = system[i] + bleedGain * mic[i]
                }
            case "mix":
                for i in 0..<count {
                    left[i] = mic[i] + system[i]
                    right[i] = left[i]
                }
            default: break
            }
            let output = try archiveURL(meeting: meeting, pair: pair, condition: condition)
            let base = output.deletingPathExtension()
            let systemWav = base.appendingPathExtension("wav")
            let micWav = base.deletingLastPathComponent().appendingPathComponent(base.lastPathComponent + "_mic.wav")
            // 48 kHz, as the app records both streams.
            try writeWav48k(left, to: micWav)
            try writeWav48k(right, to: systemWav)
            _ = try await AudioArchiver.archive(
                systemAudio: systemWav, micAudio: micWav, outputDirectory: output.deletingLastPathComponent(),
                bitrateKbps: Config.default.archiveBitrateKbps, preserveSourceWAV: false)
        }
    }

    static func writeWav48k(_ samples16k: [Float], to url: URL) throws {
        let samples = try AudioDecode.resample(samples16k, from: 16_000, to: 48_000)
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: true)!
        try? FileManager.default.removeItem(at: url)
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        let block = 1 << 18
        var offset = 0
        while offset < samples.count {
            let frames = min(block, samples.count - offset)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
            buffer.frameLength = AVAudioFrameCount(frames)
            let data = buffer.int16ChannelData![0]
            for i in 0..<frames { data[i] = Int16(max(-32_768, min(32_767, (samples[offset + i] * 32_767).rounded()))) }
            try file.write(from: buffer)
            offset += frames
        }
    }

    // MARK: - Prints

    /// A transcript whose one row is the wearer, over the rendered archive.
    static func transcript(_ lines: Lines, track: String, archive: URL) -> [String: Any] {
        let label = track == SpeakerRow.localTrack ? "Local Speaker 1" : "Remote Speaker 1"
        let segments: [[String: Any]] = lines.lines.map {
            ["speaker": label, "source": track, "start": $0[0], "end": $0[1], "text": "words"]
        }
        return ["segments": segments, "metadata": ["diarization": true, "audio_paths": [archive.path]]]
    }

    static func print(_ json: [String: Any], budget: Double, embedder: any SpeakerEmbedding) async -> CandidatePrint? {
        let extraction = await SpeakerPrintExtractor.extract(json: json, mode: .on, embedder: embedder, budget: budget)
        return extraction.candidates.first
    }

    struct Speaker {
        let id: String
        let isGenuine: Bool
        /// session → its fixture.
        let sessions: [String: Fixture]
    }

    static func speakers(_ fixtures: [Fixture]) -> [Speaker] {
        Dictionary(grouping: fixtures, by: \.speaker).map { id, rows in
            Speaker(id: id, isGenuine: rows.contains(where: \.isGenuine),
                    sessions: Dictionary(rows.map { ($0.session, $0) }, uniquingKeysWith: { first, _ in first }))
        }.sorted { $0.id < $1.id }
    }

    static let probeLengths = [10.0, 20.0, 40.0, 60.0]

    /// Every print the trials need, in memory only.
    struct Prints {
        /// [speaker][condition] → the print from session a (and from session b).
        var enrolA: [String: [Condition: CandidatePrint]] = [:]
        var enrolB: [String: [Condition: CandidatePrint]] = [:]
        /// [speaker][condition][probe length index].
        var probes: [String: [Condition: [CandidatePrint?]]] = [:]
    }

    static func prepare(_ fixtures: [Fixture]) async throws -> [String: Lines] {
        let vad = VadSpeechMap()
        let meetings = try Self.meetings()
        var lines: [String: Lines] = [:]
        for fixture in fixtures {
            // Every manifest row is checked against the corpus's own table, whichever lines are used.
            #expect(meetings[fixture.meeting]?[fixture.channel]?.speaker == fixture.speaker, "\(fixture.file) against meetings.xml")
            lines[fixture.file] = linesFromVAD ? try await Self.lines(of: fixture, vad: vad) : try annotatedLines(of: fixture, meetings: meetings)
        }
        let aMeetings = Set(fixtures.filter { $0.session == "a" }.map(\.meeting))
        for meeting in Set(fixtures.map(\.meeting)).sorted() {
            for pair in 0..<2 { try await render(meeting: meeting, pair: pair, fixtures: fixtures, mix: aMeetings.contains(meeting)) }
        }
        return lines
    }

    static func makePrints(_ fixtures: [Fixture], lines: [String: Lines], embedder: any SpeakerEmbedding,
                           conditions: [Condition] = Condition.allCases, probes wantProbes: Bool = true) async throws -> Prints {
        var prints = Prints()
        for speaker in speakers(fixtures) {
            for condition in conditions {
                func make(_ session: String, _ budget: Double) async throws -> CandidatePrint? {
                    guard let fixture = speaker.sessions[session], let l = lines[fixture.file] else { return nil }
                    let archive = try archiveURL(meeting: fixture.meeting, pair: fixture.pair, condition: condition.rawValue)
                    return await print(transcript(l, track: fixture.track, archive: archive), budget: budget, embedder: embedder)
                }
                prints.enrolA[speaker.id, default: [:]][condition] = try await make("a", 60)
                if speaker.isGenuine { prints.enrolB[speaker.id, default: [:]][condition] = try await make("b", 60) }
                guard wantProbes else { continue }
                var row: [CandidatePrint?] = []
                for length in probeLengths {
                    // A one-session speaker's probe is only ever compared with other people's enrolments.
                    row.append(try await make(speaker.isGenuine ? "c" : "a", length))
                }
                prints.probes[speaker.id, default: [:]][condition] = row
            }
        }
        return prints
    }

    // MARK: - Statistics

    static func cosine(_ a: CandidatePrint, _ b: [Float]) -> Double { VoiceprintMath.cosine(a.vector, b) ?? -1 }

    static func percentile(_ values: [Double], _ p: Double) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return .nan }
        let position = p * Double(sorted.count - 1)
        let low = Int(position.rounded(.down)), high = min(sorted.count - 1, low + 1)
        return sorted[low] + (sorted[high] - sorted[low]) * (position - Double(low))
    }

    /// The threshold where false accepts and false rejects meet, and the rate there.
    static func equalErrorRate(genuine: [Double], impostor: [Double]) -> (rate: Double, threshold: Double) {
        guard !genuine.isEmpty, !impostor.isEmpty else { return (.nan, .nan) }
        var best = (gap: Double.infinity, rate: Double.nan, threshold: Double.nan)
        for step in 0...1000 {
            let t = Double(step) / 1000
            let far = Double(impostor.filter { $0 >= t }.count) / Double(impostor.count)
            let frr = Double(genuine.filter { $0 < t }.count) / Double(genuine.count)
            if abs(far - frr) < best.gap { best = (abs(far - frr), (far + frr) / 2, t) }
        }
        return (best.rate, best.threshold)
    }

    static func roundedUp(_ value: Double) -> Double { (value * 100 - 1e-9).rounded(.up) / 100 }
    static func f(_ value: Double, _ digits: Int = 3) -> String { value.isNaN ? "–" : String(format: "%.\(digits)f", value) }
    static func pct(_ part: Int, _ whole: Int) -> String { whole == 0 ? "–" : String(format: "%.1f %%", 100 * Double(part) / Double(whole)) }

    struct Cell {
        var genuineOne: [Double] = []      // one-session enrolment (a)
        var genuineMean: [Double] = []     // two sessions, cosine to the mean of the two prints
        var genuineMax: [Double] = []      // two sessions, the larger of the two cosines
        var impostorOne: [Double] = []
        var impostorMean: [Double] = []
        var impostorMax: [Double] = []
        /// Per probe: the best score among the 51 other speakers (its own speaker not enrolled).
        var openSetTop: [Double] = []
        /// Per genuine probe: own score, and the best other speaker's (the matcher's margin).
        var genuineWithRunnerUp: [(own: Double, other: Double)] = []
    }

    // MARK: - Part: scores

    @Test(.enabled(if: SpeakerMemoryCalibrationRun.runs("scores")))
    func scores() async throws {
        #expect(try await TestModels.ensureDiarization(), "the diarization models are not cached")
        let fixtures = try Self.manifest()
        #expect(fixtures.count == 84)
        let people = Self.speakers(fixtures)
        #expect(people.count == 52 && people.filter(\.isGenuine).count == 16)

        let lines = try await Self.prepare(fixtures)
        let diarizer = FluidAudioDiarizer()
        let prints = try await Self.makePrints(fixtures, lines: lines, embedder: diarizer)

        var out = "# Speaker memory calibration: raw results (lines: \(Self.linesFromVAD ? "VAD and level" : "the corpus's segments"))\n\n"
        out += "Model: \((try await diarizer.embeddingIdentity()).revision), recipe \(SpeakerPrintExtractor.recipeVersion).\n\n"

        // What the prints were made from.
        out += "## Prints\n\n| condition | print | n | under 20 s | seconds p5 / median | consistency p5 / median / p95 |\n|---|---|---|---|---|---|\n"
        var cleanConsistency: [Double] = [], bleedConsistency: [Double] = []
        for condition in Condition.allCases {
            let enrol = people.compactMap { prints.enrolA[$0.id]?[condition] } + people.compactMap { prints.enrolB[$0.id]?[condition] }
            let probe60 = people.compactMap { prints.probes[$0.id]?[condition]?[3] }
            for (name, set) in [("enrol (60 s)", enrol), ("probe (60 s)", probe60)] {
                let seconds = set.map(\.seconds), consistency = set.filter { $0.seconds >= 20 }.map(\.consistency)
                out += "| \(condition.rawValue) | \(name) | \(set.count) | \(set.filter { $0.seconds < 20 }.count) | \(Self.f(Self.percentile(seconds, 0.05), 1)) / \(Self.f(Self.percentile(seconds, 0.5), 1)) | \(Self.f(Self.percentile(consistency, 0.05))) / \(Self.f(Self.percentile(consistency, 0.5))) / \(Self.f(Self.percentile(consistency, 0.95))) |\n"
                if condition == .archive { cleanConsistency += consistency }
                if condition == .bleed { bleedConsistency += consistency }
            }
        }
        let missing = people.filter { prints.enrolA[$0.id]?[.archive] == nil }.count
        out += "\nSpeakers with no enrolment print at all (`archive`): \(missing) of \(people.count).\n\n"

        // Trials.
        var cells: [String: Cell] = [:]   // "enrol>probe@length"
        func key(_ e: Condition, _ p: Condition, _ l: Int) -> String { "\(e.rawValue)>\(p.rawValue)@\(Int(Self.probeLengths[l]))" }
        for e in Condition.allCases {
            for p in Condition.allCases {
                for l in Self.probeLengths.indices {
                    var cell = Cell()
                    for probeSpeaker in people {
                        guard let probe = prints.probes[probeSpeaker.id]?[p]?[l] else { continue }
                        var bestOther = -1.0
                        for target in people {
                            guard let a = prints.enrolA[target.id]?[e], a.seconds >= SpeakerMemoryPolicy.minimumSecondsToLearn else { continue }
                            let one = Self.cosine(probe, a.vector)
                            let b = prints.enrolB[target.id]?[e].flatMap { $0.seconds >= SpeakerMemoryPolicy.minimumSecondsToLearn ? $0 : nil }
                            let mean = b.flatMap { VoiceprintMath.centroid([a.vector, $0.vector]) }.map { Self.cosine(probe, $0) }
                            let max = b.map { Swift.max(one, Self.cosine(probe, $0.vector)) }
                            if target.id == probeSpeaker.id {
                                guard probeSpeaker.isGenuine else { continue }   // a one-session speaker has no genuine trial
                                cell.genuineOne.append(one)
                                if let mean, let max { cell.genuineMean.append(mean); cell.genuineMax.append(max) }
                            } else {
                                cell.impostorOne.append(one)
                                if let mean, let max { cell.impostorMean.append(mean); cell.impostorMax.append(max) }
                                bestOther = Swift.max(bestOther, one)
                            }
                        }
                        cell.openSetTop.append(bestOther)
                        if probeSpeaker.isGenuine, let a = prints.enrolA[probeSpeaker.id]?[e], a.seconds >= SpeakerMemoryPolicy.minimumSecondsToLearn {
                            cell.genuineWithRunnerUp.append((Self.cosine(probe, a.vector), bestOther))
                        }
                    }
                    cells[key(e, p, l)] = cell
                }
            }
        }

        out += "## Per condition pair and probe length (one-session enrolment)\n\n"
        out += "| enrol > probe | probe s | genuine n | genuine min / median | impostor n | impostor max / p99.9 | EER | EER threshold |\n|---|---|---|---|---|---|---|---|\n"
        for e in Condition.allCases {
            for p in Condition.allCases {
                for l in Self.probeLengths.indices {
                    guard let c = cells[key(e, p, l)] else { continue }
                    let eer = Self.equalErrorRate(genuine: c.genuineOne, impostor: c.impostorOne)
                    out += "| \(e.rawValue) > \(p.rawValue) | \(Int(Self.probeLengths[l])) | \(c.genuineOne.count) | \(Self.f(c.genuineOne.min() ?? .nan)) / \(Self.f(Self.percentile(c.genuineOne, 0.5))) | \(c.impostorOne.count) | \(Self.f(c.impostorOne.max() ?? .nan)) / \(Self.f(Self.percentile(c.impostorOne, 0.999))) | \(Self.f(eer.rate * 100, 1)) % | \(Self.f(eer.threshold, 2)) |\n"
                }
            }
        }

        // Pooled over the nine pairs, by probe length.
        func pooled(_ lengths: [Int], _ pick: (Cell) -> [Double]) -> [Double] {
            Condition.allCases.flatMap { e in Condition.allCases.flatMap { p in lengths.flatMap { l in cells[key(e, p, l)].map(pick) ?? [] } } }
        }
        let long = [1, 2, 3], all = [0, 1, 2, 3]
        out += "\n## FAR / FRR by threshold, pooled over the nine condition pairs\n\n"
        out += "| threshold | FAR 10 s | FRR 10 s | FAR ≥ 20 s | FRR ≥ 20 s (one session) | FRR ≥ 20 s (two, mean) | FRR ≥ 20 s (two, max) | FAR ≥ 20 s (two, mean) | FAR ≥ 20 s (two, max) |\n|---|---|---|---|---|---|---|---|---|\n"
        let i10 = pooled([0]) { $0.impostorOne }, g10 = pooled([0]) { $0.genuineOne }
        let iLong = pooled(long) { $0.impostorOne }, gLong = pooled(long) { $0.genuineOne }
        let gMean = pooled(long) { $0.genuineMean }, gMax = pooled(long) { $0.genuineMax }
        let iMean = pooled(long) { $0.impostorMean }, iMax = pooled(long) { $0.impostorMax }
        for step in 4...19 {
            let t = Double(step) * 0.05
            func far(_ v: [Double]) -> String { Self.pct(v.filter { $0 >= t - 1e-12 }.count, v.count) }
            func frr(_ v: [Double]) -> String { Self.pct(v.filter { $0 < t - 1e-12 }.count, v.count) }
            out += "| \(Self.f(t, 2)) | \(far(i10)) | \(frr(g10)) | \(far(iLong)) | \(frr(gLong)) | \(frr(gMean)) | \(frr(gMax)) | \(far(iMean)) | \(far(iMax)) |\n"
        }
        out += "\nTrials at ≥ 20 s: \(iLong.count) impostor and \(gLong.count) genuine (one session); \(iMean.count) impostor and \(gMean.count) genuine (two sessions).\n"

        out += "\n## Score histograms, probes ≥ 20 s, pooled (one-session enrolment)\n\n| score | impostor | genuine |\n|---|---|---|\n"
        for bin in stride(from: -4, to: 20, by: 1) {
            let low = Double(bin) * 0.05, high = low + 0.05
            let i = iLong.filter { $0 >= low && $0 < high }.count, g = gLong.filter { $0 >= low && $0 < high }.count
            if i + g > 0 { out += "| \(Self.f(low, 2)) – \(Self.f(high, 2)) | \(i) | \(g) |\n" }
        }

        // The rules.
        let highestImpostor = Swift.max(iLong.max() ?? -1, iMean.max() ?? -1, iMax.max() ?? -1)
        let auto = Self.roundedUp(highestImpostor + 0.05)
        let rejectedOne = gLong.filter { $0 < auto }.count, rejectedMean = gMean.filter { $0 < auto }.count, rejectedMax = gMax.filter { $0 < auto }.count
        let openSet = pooled(all) { $0.openSetTop }
        var suggest = 1.0
        for step in stride(from: 100, through: 0, by: -1) {
            let t = Double(step) / 100
            if Double(openSet.filter { $0 >= t }.count) / Double(Swift.max(openSet.count, 1)) <= 0.05 { suggest = t } else { break }
        }
        let clean5 = Self.percentile(cleanConsistency, 0.05), bleed95 = Self.percentile(bleedConsistency, 0.95)

        out += "\n## The constants, by the rules\n\n"
        out += "- Highest impostor score at ≥ 20 s: one session \(Self.f(iLong.max() ?? .nan)), two sessions (mean) \(Self.f(iMean.max() ?? .nan)), two sessions (max) \(Self.f(iMax.max() ?? .nan)).\n"
        out += "- `auto` = \(Self.f(highestImpostor)) + 0.05, rounded up = **\(Self.f(auto, 2))**. Zero accepts at it in \(iLong.count) one-session impostor trials bounds the rate near \(Self.f(3 / Double(Swift.max(iLong.count, 1)) * 100, 3)) %, not at zero.\n"
        out += "- Genuine rejected at `auto` (≥ 20 s, pooled): one session \(rejectedOne) of \(gLong.count) (\(Self.pct(rejectedOne, gLong.count))); two sessions, mean \(rejectedMean) of \(gMean.count) (\(Self.pct(rejectedMean, gMean.count))); two sessions, max \(rejectedMax) of \(gMax.count) (\(Self.pct(rejectedMax, gMax.count))).\n"
        let runnerUp = Condition.allCases.flatMap { e in Condition.allCases.flatMap { p in long.flatMap { l in cells[key(e, p, l)]?.genuineWithRunnerUp ?? [] } } }
        let recognisable = runnerUp.filter { $0.own >= auto && $0.own - $0.other >= SpeakerMemoryPolicy.defaultMargin }.count
        out += "- Genuine probes that pass `auto` and the 0.10 margin over the best other speaker: \(recognisable) of \(runnerUp.count) (\(Self.pct(recognisable, runnerUp.count))).\n"
        out += "- Per pair, genuine rejected at `auto` with one session, 20 / 40 / 60 s:\n"
        for e in Condition.allCases {
            for p in Condition.allCases {
                let parts = long.map { l -> String in
                    let g = cells[key(e, p, l)]?.genuineOne ?? []
                    return "\(g.filter { $0 < auto }.count)/\(g.count)"
                }
                out += "  - \(e.rawValue) > \(p.rawValue): \(parts.joined(separator: ", "))\n"
            }
        }
        out += "- `suggest`: a wrong person tops the list (own speaker not enrolled) at or above it for ≤ 5 % of \(openSet.count) probes (≥ 10 s, pooled) from **\(Self.f(suggest, 2))**. Open-set top score: median \(Self.f(Self.percentile(openSet, 0.5))), p95 \(Self.f(Self.percentile(openSet, 0.95))), max \(Self.f(openSet.max() ?? .nan)).\n"
        let genuineAll = pooled(all) { $0.genuineOne }
        out += "- Genuine below `suggest` (≥ 10 s, pooled, one session): \(Self.pct(genuineAll.filter { $0 < suggest }.count, genuineAll.count)).\n"
        out += "- Consistency: clean prints (`archive`, ≥ 20 s, n = \(cleanConsistency.count)) p5 \(Self.f(clean5)); `bleed` prints (n = \(bleedConsistency.count)) p95 \(Self.f(bleed95)); halfway \(Self.f((clean5 + bleed95) / 2)).\n"

        // Rows that really hold two voices: both people of a pair on one channel, their lines one row.
        var twoVoice: [Double] = []
        for meeting in Set(fixtures.filter { $0.session == "a" }.map(\.meeting)).sorted() {
            for pair in 0..<2 {
                let members = fixtures.filter { $0.meeting == meeting && $0.pair == pair }
                let both = members.compactMap { lines[$0.file] }
                guard both.count == 2 else { continue }
                let merged = Lines(seconds: both[0].seconds, lines: (both[0].lines + both[1].lines).sorted { $0[0] < $1[0] })
                let archive = try Self.archiveURL(meeting: meeting, pair: pair, condition: "mix")
                if let candidate = await Self.print(Self.transcript(merged, track: SpeakerRow.remoteTrack, archive: archive), budget: 60, embedder: diarizer) {
                    twoVoice.append(candidate.consistency)
                }
            }
        }
        out += "- Rows of two voices (`mix`, n = \(twoVoice.count)): consistency min \(Self.f(twoVoice.min() ?? .nan)), median \(Self.f(Self.percentile(twoVoice, 0.5))), p95 \(Self.f(Self.percentile(twoVoice, 0.95))), max \(Self.f(twoVoice.max() ?? .nan)). Clean prints: min \(Self.f(cleanConsistency.min() ?? .nan)), p5 \(Self.f(clean5)).\n"
        for threshold in [0.50, (clean5 + bleed95) / 2, clean5] where !threshold.isNaN {
            out += "  - at \(Self.f(threshold)): \(twoVoice.filter { $0 < threshold }.count) of \(twoVoice.count) two-voice rows and \(cleanConsistency.filter { $0 < threshold }.count) of \(cleanConsistency.count) clean prints fall under it.\n"
        }

        // What a merged row costs: the two-voice row of a genuine pair (session a) learned as one
        // person, then each of the two heard alone in session c.
        var learnable = 0, merged = 0, membersOverAuto = 0, members = 0, bothOverAuto = 0
        var memberScores: [Double] = []
        var rowScores: [String] = []
        for meeting in Set(fixtures.filter { $0.session == "a" && $0.isGenuine }.map(\.meeting)).sorted() {
            for pair in 0..<2 {
                let pairMembers = fixtures.filter { $0.meeting == meeting && $0.pair == pair }
                let both = pairMembers.compactMap { lines[$0.file] }
                guard both.count == 2 else { continue }
                let joined = Lines(seconds: both[0].seconds, lines: (both[0].lines + both[1].lines).sorted { $0[0] < $1[0] })
                let archive = try Self.archiveURL(meeting: meeting, pair: pair, condition: "mix")
                guard let row = await Self.print(Self.transcript(joined, track: SpeakerRow.remoteTrack, archive: archive), budget: 60, embedder: diarizer) else { continue }
                merged += 1
                if SpeakerMemoryPolicy.isLearnable(row, calibration: nil) { learnable += 1 }
                let scores = pairMembers.compactMap { prints.probes[$0.speaker]?[.archive]?[3] }.map { Self.cosine($0, row.vector) }
                memberScores += scores
                rowScores.append(scores.sorted(by: >).map { Self.f($0, 2) }.joined(separator: " and "))
                members += scores.count
                membersOverAuto += scores.filter { $0 >= auto }.count
                if scores.count == 2, scores.allSatisfy({ $0 >= auto }) { bothOverAuto += 1 }
            }
        }
        out += "- A merged row learned as one person (the genuine pairs' two-voice rows of session a, n = \(merged)): \(learnable) pass the store's rule (≥ 20 s, consistency ≥ 0.50). Each of its two people alone in session c against it (n = \(members)): min \(Self.f(memberScores.min() ?? .nan)), median \(Self.f(Self.percentile(memberScores, 0.5))), max \(Self.f(memberScores.max() ?? .nan)); \(membersOverAuto) at or over `auto`; both people over `auto` for \(bothOverAuto) of \(merged) rows. Row by row: \(rowScores.joined(separator: "; ")).\n"

        // Where the highest impostor scores come from (`archive` > `archive`, 60 s): the corpus ids of
        // the two people and their meetings. A pair from one meeting shares a room and a table.
        var high: [(score: Double, probe: Speaker, target: Speaker)] = []
        for probeSpeaker in people {
            guard let probe = prints.probes[probeSpeaker.id]?[.archive]?[3] else { continue }
            for target in people where target.id != probeSpeaker.id {
                guard let a = prints.enrolA[target.id]?[.archive], a.seconds >= SpeakerMemoryPolicy.minimumSecondsToLearn else { continue }
                high.append((Self.cosine(probe, a.vector), probeSpeaker, target))
            }
        }
        high.sort { $0.score > $1.score }
        func series(_ speaker: Speaker) -> String { String((speaker.sessions["a"]?.meeting ?? "?").dropLast()) }
        out += "\n## The highest impostor scores (`archive` > `archive`, 60 s probes, n = \(high.count))\n\n| score | probe | its series | enrolled | its series | same room |\n|---|---|---|---|---|---|\n"
        for trial in high.prefix(30) {
            out += "| \(Self.f(trial.score)) | \(trial.probe.id) | \(series(trial.probe)) | \(trial.target.id) | \(series(trial.target)) | \(series(trial.probe) == series(trial.target) ? "yes" : "no") |\n"
        }
        let sameRoom = high.filter { series($0.probe) == series($0.target) }.map(\.score)
        let otherRoom = high.filter { series($0.probe) != series($0.target) }.map(\.score)
        out += "\nSame series (n = \(sameRoom.count)): max \(Self.f(sameRoom.max() ?? .nan)), p95 \(Self.f(Self.percentile(sameRoom, 0.95))), median \(Self.f(Self.percentile(sameRoom, 0.5))). Different series (n = \(otherRoom.count)): max \(Self.f(otherRoom.max() ?? .nan)), p99.9 \(Self.f(Self.percentile(otherRoom, 0.999))), median \(Self.f(Self.percentile(otherRoom, 0.5))).\n"
        out += "\n## Each speaker's prints (`archive`)\n\n| speaker | series | channel | sex | enrol s | enrol consistency | probe 60 s | probe consistency | speech found in a, s |\n|---|---|---|---|---|---|---|---|---|\n"
        for speaker in people {
            let a = prints.enrolA[speaker.id]?[.archive], probe = prints.probes[speaker.id]?[.archive]?[3]
            let fixture = speaker.sessions["a"]
            let found = fixture.flatMap { lines[$0.file] }.map { $0.lines.reduce(0) { $0 + ($1[1] - $1[0]) } } ?? 0
            out += "| \(speaker.id) | \(series(speaker)) | \(fixture?.channel ?? -1) | \(speaker.id.prefix(1)) | \(Self.f(a?.seconds ?? 0, 1)) | \(Self.f(a?.consistency ?? .nan)) | \(Self.f(probe?.seconds ?? 0, 1)) | \(Self.f(probe?.consistency ?? .nan)) | \(Self.f(found, 0)) |\n"
        }

        let results = try Self.folder("results")
        try Data(out.utf8).write(to: results.appendingPathComponent(Self.linesFromVAD ? "scores-vad-lines.md" : "scores.md"))
        Swift.print(out)
        // The spec asked for 2,650 impostor trials per condition pair; people with too little speech in
        // a short meeting make it fewer. The count is in the results; under half would be no measurement.
        #expect(iLong.count >= 2_650 * 9 * 3 / 2, "impostor trials at ≥ 20 s: \(iLong.count)")
        #expect(!gLong.isEmpty)
    }

    // MARK: - Part: units (GPU against the Neural Engine)

    @Test(.enabled(if: SpeakerMemoryCalibrationRun.runs("units")))
    func computeUnitsAgree() async throws {
        #expect(try await TestModels.ensureDiarization(), "the diarization models are not cached")
        let fixtures = try Self.manifest()
        let lines = try await Self.prepare(fixtures)
        let gpu = try await Self.makePrints(fixtures, lines: lines, embedder: FluidAudioDiarizer(), conditions: [.archive], probes: false)
        let ane = try await Self.makePrints(fixtures, lines: lines, embedder: FluidAudioDiarizer(computeUnits: .neuralEngine), conditions: [.archive], probes: false)
        var cosines: [Double] = []
        for (speaker, byCondition) in gpu.enrolA {
            guard let a = byCondition[.archive], let b = ane.enrolA[speaker]?[.archive] else { continue }
            cosines.append(Self.cosine(a, b.vector))
        }
        var out = "## GPU against the Neural Engine (`archive`, the 60 s enrolment print of each speaker)\n\n"
        out += "n = \(cosines.count); cosine min \(Self.f(cosines.min() ?? .nan, 4)), median \(Self.f(Self.percentile(cosines, 0.5), 4)), max \(Self.f(cosines.max() ?? .nan, 4)).\n"
        // What that does to a score: every impostor and genuine pair, enrolled on one, probed on the other.
        var shifts: [Double] = []
        let ids = gpu.enrolA.keys.sorted()
        for a in ids {
            for b in ids {
                guard let ga = gpu.enrolA[a]?[.archive], let gb = gpu.enrolA[b]?[.archive], let nb = ane.enrolA[b]?[.archive] else { continue }
                shifts.append(abs(Self.cosine(ga, gb.vector) - Self.cosine(ga, nb.vector)))
            }
        }
        out += "Score moved by enrolling on one and probing on the other (n = \(shifts.count)): median \(Self.f(Self.percentile(shifts, 0.5), 4)), p99 \(Self.f(Self.percentile(shifts, 0.99), 4)), max \(Self.f(shifts.max() ?? .nan, 4)).\n"
        try Data(out.utf8).write(to: try Self.folder("results").appendingPathComponent("units.md"))
        Swift.print(out)
        #expect(cosines.count >= 45, "speakers with an enrolment print on both: \(cosines.count)")
    }

    // MARK: - Part: pipeline (the shortcut against the real pipeline's lines)

    /// The real pipeline (ASR, diarization, echo check, archive) on sessions a and c of the genuine
    /// series, each meeting as two calls of two people. The wearer is the row with the most unflagged
    /// speech on its channel. Then the same trials as the shortcut, and how far each score moved.
    @Test(.enabled(if: SpeakerMemoryCalibrationRun.runs("pipeline")))
    func theShortcutAgreesWithThePipelinesOwnLines() async throws {
        #expect(try await TestModels.ensureDiarization(), "the diarization models are not cached")
        let fixtures = try Self.manifest().filter { $0.isGenuine && $0.session != "b" }
        let lines = try await Self.prepare(try Self.manifest())
        let directory = try #require(Self.directory)
        let diarizer = FluidAudioDiarizer()

        var full: [String: [String: CandidatePrint]] = [:]       // [speaker][session]
        var shortcut: [String: [String: CandidatePrint]] = [:]
        var rowsPerTrack: [Int] = []
        var rowPurity: [Double] = [], fullConsistency: [Double] = []
        for meeting in Set(fixtures.map(\.meeting)).sorted() {
            for pair in 0..<2 {
                let members = fixtures.filter { $0.meeting == meeting && $0.pair == pair }.sorted { $0.channel < $1.channel }
                guard members.count == 2 else { continue }
                let output = try Self.folder("work/pipeline/\(meeting).p\(pair)")
                let transcript = output.appendingPathComponent("\(meeting).p\(pair).json")
                if !FileManager.default.fileExists(atPath: transcript.path) {
                    // The pipeline's inputs: 48 kHz copies, as the app records them.
                    let system = output.appendingPathComponent("\(meeting).p\(pair).wav")
                    let mic = output.appendingPathComponent("\(meeting).p\(pair)_mic.wav")
                    try Self.writeWav48k(try AudioDecode.mono16kHzFloat(contentsOf: directory.appendingPathComponent(members[0].file)), to: mic)
                    try Self.writeWav48k(try AudioDecode.mono16kHzFloat(contentsOf: directory.appendingPathComponent(members[1].file)), to: system)
                    var config = Config.default
                    config.speakerMemory = .off
                    let runner = await TranscriptionRunner()
                    let result = try await runner.run(systemAudio: system, micAudio: mic, outputDirectory: output, config: config)
                    if result.jsonPath != transcript { try FileManager.default.moveItem(at: result.jsonPath, to: transcript) }
                }
                let data = try Data(contentsOf: transcript)
                let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
                let extraction = await SpeakerPrintExtractor.extract(json: json, mode: .on, embedder: diarizer)
                // The wearer's row: the one whose unflagged lines share the most time with the person's
                // own annotated speech. (Not the row that talks most: a headset hears the whole room,
                // and the loudest neighbour can out-talk its wearer.)
                var spoken: [SpeakerRow: [(Double, Double)]] = [:]
                for case let segment as [String: Any] in json["segments"] as? [Any] ?? [] where !TranscriptAssembler.isFlagged(segment) {
                    guard let speaker = segment["speaker"] as? String, let source = segment["source"] as? String,
                          let start = segment["start"] as? Double, let end = segment["end"] as? Double else { continue }
                    spoken[SpeakerRow(track: source, label: speaker), default: []].append((start, end))
                }
                for member in members {
                    guard let own = lines[member.file] else { continue }
                    func shared(_ row: [(Double, Double)]) -> Double {
                        row.reduce(0) { total, line in
                            total + own.lines.reduce(0) { $0 + max(0, min(line.1, $1[1]) - max(line.0, $1[0])) }
                        }
                    }
                    let onTrack = spoken.filter { $0.key.track == member.track }
                    rowsPerTrack.append(onTrack.count)
                    guard let wearer = onTrack.max(by: { shared($0.value) < shared($1.value) }) else { continue }
                    let total = wearer.value.reduce(0) { $0 + ($1.1 - $1.0) }
                    if total > 0 { rowPurity.append(shared(wearer.value) / total) }
                    let candidate = extraction.candidates.first { $0.row == wearer.key }
                    full[member.speaker, default: [:]][member.session] = candidate
                    if let candidate { fullConsistency.append(candidate.consistency) }
                    let archive = try Self.archiveURL(meeting: meeting, pair: pair, condition: Condition.archive.rawValue)
                    shortcut[member.speaker, default: [:]][member.session] =
                        await Self.print(Self.transcript(own, track: member.track, archive: archive), budget: 60, embedder: diarizer)
                }
            }
        }

        var differences: [Double] = [], genuineDifferences: [Double] = []
        var fullGenuine: [Double] = [], fullImpostor: [Double] = [], shortGenuine: [Double] = [], shortImpostor: [Double] = []
        let ids = full.keys.sorted()
        for probe in ids {
            for target in ids {
                guard let fp = full[probe]?["c"], let ft = full[target]?["a"], let sp = shortcut[probe]?["c"], let st = shortcut[target]?["a"] else { continue }
                let f = Self.cosine(fp, ft.vector), s = Self.cosine(sp, st.vector)
                differences.append(abs(f - s))
                if probe == target {
                    genuineDifferences.append(abs(f - s)); fullGenuine.append(f); shortGenuine.append(s)
                } else {
                    fullImpostor.append(f); shortImpostor.append(s)
                }
            }
        }
        var out = "## The shortcut against the real pipeline's lines (`archive`, enrol a, probe c, 60 s)\n\n"
        out += "Speakers with a print from both sessions, both ways: \(ids.filter { full[$0]?["a"] != nil && full[$0]?["c"] != nil }.count) of 16. Rows per channel in the pipeline's transcripts: median \(Self.f(Self.percentile(rowsPerTrack.map(Double.init), 0.5), 0)), max \(rowsPerTrack.max() ?? 0). Share of the wearer's row that is the wearer's own annotated speech (n = \(rowPurity.count)): min \(Self.f(rowPurity.min() ?? .nan, 2)), median \(Self.f(Self.percentile(rowPurity, 0.5), 2)), max \(Self.f(rowPurity.max() ?? .nan, 2)). Consistency of the pipeline rows' prints (n = \(fullConsistency.count)): min \(Self.f(fullConsistency.min() ?? .nan)), median \(Self.f(Self.percentile(fullConsistency, 0.5))).\n\n"
        out += "| | n | pipeline min / median / max | shortcut min / median / max |\n|---|---|---|---|\n"
        out += "| genuine | \(fullGenuine.count) | \(Self.f(fullGenuine.min() ?? .nan)) / \(Self.f(Self.percentile(fullGenuine, 0.5))) / \(Self.f(fullGenuine.max() ?? .nan)) | \(Self.f(shortGenuine.min() ?? .nan)) / \(Self.f(Self.percentile(shortGenuine, 0.5))) / \(Self.f(shortGenuine.max() ?? .nan)) |\n"
        out += "| impostor | \(fullImpostor.count) | \(Self.f(fullImpostor.min() ?? .nan)) / \(Self.f(Self.percentile(fullImpostor, 0.5))) / \(Self.f(fullImpostor.max() ?? .nan)) | \(Self.f(shortImpostor.min() ?? .nan)) / \(Self.f(Self.percentile(shortImpostor, 0.5))) / \(Self.f(shortImpostor.max() ?? .nan)) |\n"
        out += "\nScore moved, every trial (n = \(differences.count)): median \(Self.f(Self.percentile(differences, 0.5))), p95 \(Self.f(Self.percentile(differences, 0.95))), max \(Self.f(differences.max() ?? .nan)); within 0.02: \(Self.pct(differences.filter { $0 <= 0.02 }.count, differences.count)).\n"
        out += "Genuine scores through the pipeline, sorted: \(fullGenuine.sorted().map { Self.f($0, 2) }.joined(separator: ", ")).\n"
        out += "Genuine trials only (n = \(genuineDifferences.count)): median \(Self.f(Self.percentile(genuineDifferences, 0.5))), max \(Self.f(genuineDifferences.max() ?? .nan)).\n"
        try Data(out.utf8).write(to: try Self.folder("results").appendingPathComponent("pipeline.md"))
        Swift.print(out)
        #expect(fullGenuine.count >= 8, "genuine trials through the pipeline: \(fullGenuine.count)")
    }

    // MARK: - Part: cost

    /// The process's memory footprint now and its peak so far, in MB.
    static func footprint() -> (now: Double, peak: Double) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        guard status == KERN_SUCCESS else { return (.nan, .nan) }
        return (Double(info.phys_footprint) / 1_048_576, Double(info.ledger_phys_footprint_peak) / 1_048_576)
    }

    /// What extraction adds on a recording of AMI length, about half an hour (IS1008b, 29.4 min, as two
    /// people on a call; the pipeline's own transcript). Run alone, so the peak is this test's:
    /// `PARLEY_SPEAKER_CALIBRATION_PARTS=cost`, with `PARLEY_SPEAKER_COST_UNITS=neural_engine` for the
    /// Neural Engine.
    @Test(.enabled(if: SpeakerMemoryCalibrationRun.runs("cost")))
    func whatExtractionCosts() async throws {
        #expect(try await TestModels.ensureDiarization(), "the diarization models are not cached")
        let directory = try #require(Self.directory)
        let units: DiarizationComputeUnits = ProcessInfo.processInfo.environment["PARLEY_SPEAKER_COST_UNITS"] == "neural_engine" ? .neuralEngine : .all
        let output = try Self.folder("work/pipeline/IS1008b.p0")
        let transcript = output.appendingPathComponent("IS1008b.p0.json")
        if !FileManager.default.fileExists(atPath: transcript.path) {
            let system = output.appendingPathComponent("IS1008b.p0.wav"), mic = output.appendingPathComponent("IS1008b.p0_mic.wav")
            try Self.writeWav48k(try AudioDecode.mono16kHzFloat(contentsOf: directory.appendingPathComponent("IS1008b.Headset-0.wav")), to: mic)
            try Self.writeWav48k(try AudioDecode.mono16kHzFloat(contentsOf: directory.appendingPathComponent("IS1008b.Headset-1.wav")), to: system)
            let runner = await TranscriptionRunner()
            let result = try await runner.run(systemAudio: system, micAudio: mic, outputDirectory: output, config: Config.default)
            if result.jsonPath != transcript { try FileManager.default.moveItem(at: result.jsonPath, to: transcript) }
        }
        let json = try #require(try JSONSerialization.jsonObject(with: try Data(contentsOf: transcript)) as? [String: Any])
        let metadata = json["metadata"] as? [String: Any] ?? [:]
        let archive = URL(fileURLWithPath: try #require((metadata["audio_paths"] as? [String])?.first))
        let plan = SpeakerPrintExtractor.plan(json: json)
        let clock = ContinuousClock()
        func ms(_ d: Duration) -> String { String(format: "%.0f ms", Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15) }

        var out = "## What extraction costs (\(units.rawValue == "all" ? "GPU" : "Neural Engine"))\n\n"
        out += "Recording: IS1008b as a call of two people, \(Self.f((metadata["chunk_durations"] as? [Double])?.first ?? 0, 0)) s; the pipeline's transcript has \(plan.rows.count) speaker rows, \(plan.spans.count) with enough speech for a print (\(Self.f(plan.spans.values.reduce(0) { $0 + $1.reduce(0) { $0 + $1.seconds } }, 0)) s of spans in all).\n\n"
        let start = Self.footprint()

        // 1. A diarizer that has loaded nothing: the rename dialog's, on a past recording.
        let cold = FluidAudioDiarizer(computeUnits: units)
        var first: SpeakerPrintExtractor.Extraction?
        let coldTime = await clock.measure { first = await SpeakerPrintExtractor.extract(json: json, mode: .on, embedder: cold) }
        let afterCold = Self.footprint()
        // 2. The same again: models loaded.
        let warmTime = await clock.measure { _ = await SpeakerPrintExtractor.extract(json: json, mode: .on, embedder: cold) }
        let afterWarm = Self.footprint()
        out += "| | time | footprint after | peak so far |\n|---|---|---|---|\n"
        out += "| before anything | | \(Self.f(start.now, 0)) MB | \(Self.f(start.peak, 0)) MB |\n"
        out += "| extraction, nothing loaded (model load included) | \(ms(coldTime)) | \(Self.f(afterCold.now, 0)) MB | \(Self.f(afterCold.peak, 0)) MB |\n"
        out += "| extraction again, models loaded | \(ms(warmTime)) | \(Self.f(afterWarm.now, 0)) MB | \(Self.f(afterWarm.peak, 0)) MB |\n"

        // 3. For scale: one diarization pass of one channel of the same recording, on the same diarizer.
        let channel = try AudioDecode.mono16kHzFloat(contentsOf: directory.appendingPathComponent("IS1008b.Headset-1.wav"))
        let passTime = try await clock.measure { _ = try await cold.diarize(audio: channel, numSpeakers: nil, progress: nil) }
        let afterPass = Self.footprint()
        out += "| for scale: one diarization pass of one channel (its decoded audio held) | \(ms(passTime)) | \(Self.f(afterPass.now, 0)) MB | \(Self.f(afterPass.peak, 0)) MB |\n"
        // 4. Extraction on the diarizer that just diarized: what the pipeline's own diarizer would add.
        let peakBefore = Self.footprint()
        let afterTime = await clock.measure { _ = await SpeakerPrintExtractor.extract(json: json, mode: .on, embedder: cold) }
        let afterExtract = Self.footprint()
        out += "| extraction on the diarizer that just diarized | \(ms(afterTime)) | \(Self.f(afterExtract.now, 0)) MB | \(Self.f(afterExtract.peak, 0)) MB (was \(Self.f(peakBefore.peak, 0))) |\n"
        out += "\nPrints: \(first?.candidates.count ?? 0); skipped: \(first?.skipped.count ?? 0). Archive: \(archive.lastPathComponent.hasSuffix(".m4a") ? "stereo AAC" : "other").\n"
        try Data(out.utf8).write(to: try Self.folder("results").appendingPathComponent("cost-\(units.rawValue).md"))
        Swift.print(out)
        #expect(first?.status == .extracted)
    }
}
