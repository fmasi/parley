import AVFoundation
import Foundation
import Testing
@testable import TranscriberCore

/// The measurement behind `SpeakerCountRescue`'s two constants (#407, docs/parameters.md "Re-detect at
/// a stated count"). Local and env-gated, never a CI job: it needs the AMI headset files of two
/// meetings (about 240 MB) and the diarization models, and takes about 12 minutes. It fails only on a
/// wrong answer the regrouping gives: more people than there are, or the other side's voice counted
/// as a person; the clustering's own over-splits and the near misses are listed, not failed.
///
///     bash tools/redetect-count/measure.sh
///
/// which fetches the files and runs
///
///     PARLEY_REDETECT_MEASUREMENT=<folder with <meeting>.Headset-N.wav> bash scripts/swift-test.sh RedetectCountMeasurement
///
/// `PARLEY_REDETECT_MEETINGS` picks the meetings (default `ES2004a,IS1009a`). The table is written to
/// `<folder>/results/redetect-count.md` and printed.
///
/// **Audio.** AMI Meeting Corpus close-talk headsets, one person each. A person's voice is the frames
/// their headset dominates (above -60 dBFS), so the neighbours' bleed is left out; those frames are
/// also the ground truth every cluster is scored against. Mixes: the people on one channel, as is,
/// through a call's band (300-3400 Hz), some of them cut short (a quiet voice), some on one laptop mic
/// (a shared microphone). The echo mixes are a mic channel: people of this side, plus the two of the
/// other side who speak most, each through a laptop speaker (the call's band, three room reflections, 120 ms late, 10 dB down).
///
/// **The flow** is the re-detect's on one channel (`TranscriptRediarizer`): one analysis, clustered at
/// the stated count as a ceiling (on the mic channel at one more first, that pass kept when it holds an
/// echo voice), and, when fewer people than stated are found, regrouped at exactly the stated count
/// plus the echo voices and judged by `SpeakerCountRescue.judge`. The echo check is the only stand-in:
/// a cluster is an echo voice when half its time or more is the other side's voice by the ground truth
/// and it holds 30 s (`EchoDeduplicator`'s share and floor; the real check reads the words). Its
/// coverage is the other side's seconds in echo voices.
///
/// Nothing is written but the table: no audio, no vector.
@Suite(.serialized, .timeLimit(.minutes(120))) struct RedetectCountMeasurement {

    static var directory: URL? {
        guard let path = ProcessInfo.processInfo.environment["PARLEY_REDETECT_MEASUREMENT"], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).standardizedFileURL
    }

    static var meetings: [String] {
        (ProcessInfo.processInfo.environment["PARLEY_REDETECT_MEETINGS"] ?? "ES2004a,IS1009a")
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    // MARK: - Audio

    static let rate = 16_000.0
    static let frame = 1_600  // 100 ms
    /// Ground-truth labels from here up are the other side's voices through the speakers (100 + headset).
    static let echo = 100
    static func isEcho(_ label: Int?) -> Bool { (label ?? 0) >= echo }

    static func read(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        try #require(format.sampleRate == rate && format.channelCount == 1, "\(url.lastPathComponent): not 16 kHz mono")
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }

    static func frameDB(_ x: [Float]) -> [Float] {
        stride(from: 0, to: x.count, by: frame).map { s in
            let e = min(x.count, s + frame)
            var acc: Float = 0
            for i in s..<e { acc += x[i] * x[i] }
            return 10 * log10(max(acc / Float(max(e - s, 1)), 1e-12))
        }
    }

    /// Per frame, the label of the loudest part above -60 dBFS (nil: silence).
    static func dominant(_ parts: [(label: Int, audio: [Float])]) -> [Int?] {
        let dbs = parts.map { frameDB($0.audio) }
        let n = dbs.map(\.count).min() ?? 0
        return (0..<n).map { i in
            let column = dbs.map { $0[i] }
            guard let loudest = column.max(), loudest > -60, let k = column.firstIndex(of: loudest) else { return nil }
            return parts[k].label
        }
    }

    static func biquad(_ x: [Float], _ c: (b0: Float, b1: Float, b2: Float, a1: Float, a2: Float)) -> [Float] {
        var y = [Float](repeating: 0, count: x.count)
        var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0
        for i in 0..<x.count {
            let v = c.b0 * x[i] + c.b1 * x1 + c.b2 * x2 - c.a1 * y1 - c.a2 * y2
            x2 = x1; x1 = x[i]; y2 = y1; y1 = v; y[i] = v
        }
        return y
    }

    static func lowPass(_ x: [Float], _ f: Float, q: Float = 0.707) -> [Float] {
        let w = 2 * Float.pi * f / Float(rate), a = sin(w) / (2 * q), c = cos(w), a0 = 1 + a
        return biquad(x, ((1 - c) / 2 / a0, (1 - c) / a0, (1 - c) / 2 / a0, -2 * c / a0, (1 - a) / a0))
    }

    static func highPass(_ x: [Float], _ f: Float) -> [Float] {
        let w = 2 * Float.pi * f / Float(rate), a = sin(w) / (2 * 0.707), c = cos(w), a0 = 1 + a
        return biquad(x, ((1 + c) / 2 / a0, -(1 + c) / a0, (1 + c) / 2 / a0, -2 * c / a0, (1 - a) / a0))
    }

    /// A call's band, about 300-3400 Hz.
    static func callBand(_ x: [Float]) -> [Float] { lowPass(lowPass(highPass(highPass(x, 300), 300), 3400), 3400) }

    /// A cheap laptop mic: low-passed at 2.5 kHz with a presence bump.
    static func laptopMic(_ x: [Float]) -> [Float] { lowPass(x, 2500, q: 2) }

    /// The other side through a laptop speaker into the mic: the call's band, three room reflections,
    /// 120 ms late, 10 dB down.
    static func throughTheSpeakers(_ x: [Float]) -> [Float] {
        let band = callBand(x)
        let delay = Int(0.120 * rate)
        let taps: [(Int, Float)] = [(0, 1), (Int(0.011 * rate), 0.5), (Int(0.023 * rate), 0.3), (Int(0.041 * rate), 0.15)]
        let gain = Float(pow(10, -10.0 / 20))
        var y = [Float](repeating: 0, count: x.count)
        for (offset, g) in taps {
            for i in 0..<band.count where i + delay + offset < y.count { y[i + delay + offset] += band[i] * g * gain }
        }
        return y
    }

    /// Parts summed, the peak set to 0.7.
    static func mix(_ parts: [[Float]]) -> [Float] {
        let n = parts.map(\.count).max() ?? 0
        var out = [Float](repeating: 0, count: n)
        for p in parts { for i in 0..<p.count { out[i] += p[i] } }
        let peak = out.map { abs($0) }.max() ?? 0
        return peak > 0 ? out.map { $0 * 0.7 / peak } : out
    }

    // MARK: - Scoring

    struct Cluster {
        let id: String, seconds: Double, main: Int?, purity: Double
        let echoShare: Double, echoSeconds: Double
    }

    static func clusters(_ r: DiarizationResult, truth: [Int?]) -> [String: Cluster] {
        var seconds: [String: Double] = [:], votes: [String: [Int: Int]] = [:]
        for s in r.segments {
            seconds[s.speaker, default: 0] += max(0, s.end - s.start)
            let a = max(0, Int(s.start * 10)), b = min(truth.count, Int(s.end * 10))
            if a < b { for i in a..<b { if let t = truth[i] { votes[s.speaker, default: [:]][t, default: 0] += 1 } } }
        }
        return Dictionary(uniqueKeysWithValues: seconds.keys.map { id in
            let v = votes[id] ?? [:]
            let total = v.values.reduce(0, +)
            let best = v.max { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }
            let echoFrames = v.filter { isEcho($0.key) }.values.reduce(0, +)
            return (id, Cluster(id: id, seconds: seconds[id] ?? 0, main: best?.key,
                                purity: total > 0 ? Double(best?.value ?? 0) / Double(total) : 0,
                                echoShare: total > 0 ? Double(echoFrames) / Double(total) : 0,
                                echoSeconds: Double(echoFrames) / 10))
        })
    }

    /// The echo check's stand-in: half the time or more the other side's, and 30 s.
    static func echoJudgement(_ r: DiarizationResult, truth: [Int?], hasEcho: Bool) -> SpeakerCountRescue.EchoJudgement {
        guard hasEcho else { return .none }
        let echoVoices = clusters(r, truth: truth).values.filter {
            $0.echoShare >= EchoDeduplicator.clusterShareThreshold && $0.seconds >= EchoDeduplicator.clusterMinimumSeconds
        }
        return .init(clusterIDs: Set(echoVoices.map(\.id)), coverage: echoVoices.map(\.echoSeconds).reduce(0, +))
    }

    struct Pair { let cosine: Float, kind: String, smaller: Double }

    /// A cluster is scored as one voice when this much of its time is one ground-truth label.
    static let pure = 0.8

    /// Every pair of a regrouping's clusters with vectors, by what the ground truth says they are:
    /// the same voice, two people, a person and the other side's voice, two of the other side's
    /// voices, or "mixed" when either cluster is less than `pure` one voice.
    static func pairs(_ r: DiarizationResult, truth: [Int?]) -> [Pair] {
        let cs = clusters(r, truth: truth)
        let ids = r.speakerDatabase.keys.filter { cs[$0] != nil }.sorted()
        var out: [Pair] = []
        for (i, a) in ids.enumerated() {
            for b in ids[(i + 1)...] {
                guard let ca = cs[a], let cb = cs[b], let ma = ca.main, let mb = cb.main,
                      let va = r.speakerDatabase[a], let vb = r.speakerDatabase[b] else { continue }
                let kind: String
                if ca.purity < pure || cb.purity < pure { kind = "mixed" }
                else if ma == mb { kind = "same voice" }
                else if isEcho(ma) && isEcho(mb) { kind = "two echo voices" }
                else if isEcho(ma) || isEcho(mb) { kind = "person and echo" }
                else { kind = "two people" }
                out.append(Pair(cosine: SpeakerReconciler.cosineSimilarity(va, vb), kind: kind, smaller: min(ca.seconds, cb.seconds)))
            }
        }
        return out
    }

    static func describe(_ r: DiarizationResult, truth: [Int?], echoVoices: Set<String>) -> String {
        clusters(r, truth: truth).values.sorted { $0.id < $1.id }.map { c in
            let who = c.main.map { isEcho($0) ? "echo\($0 - echo)" : "p\($0)" } ?? "-"
            return "\(c.id) \(Int(c.seconds.rounded())) s \(who)@\(String(format: "%.2f", c.purity))\(echoVoices.contains(c.id) ? " [echo voice]" : "")"
        }.joined(separator: ", ")
    }

    // MARK: - The run

    /// One mix, made when it is measured (a meeting's mixes together would hold a gigabyte).
    struct Variant {
        let name: String, stated: Int, people: Int, hasEcho: Bool
        let make: () -> (audio: [Float], truth: [Int?])
    }

    @Test(.enabled(if: RedetectCountMeasurement.directory != nil, "PARLEY_REDETECT_MEASUREMENT is not set"))
    func measure() async throws {
        let dir = try #require(Self.directory)
        let results = dir.appendingPathComponent("results")
        try FileManager.default.createDirectory(at: results, withIntermediateDirectories: true)
        var lines: [String] = [
            "| Meeting | Mix | Stated | People | Clustering | Regrouped at | Held | Result |",
            "|---|---|---|---|---|---|---|---|",
        ]
        var detail: [String] = []
        var allPairs: [Pair] = []
        var recoveredSeconds: [Double] = []
        var failures: [String] = [], risks: [String] = [], overSplit: [String] = []
        let diarizer = FluidAudioDiarizer()

        for meeting in Self.meetings {
            let heads = try (0..<4).map { try Self.read(dir.appendingPathComponent("\(meeting).Headset-\($0).wav")) }
            let truth = Self.dominant(heads.enumerated().map { ($0.offset, $0.element) })
            let speech = (0..<4).map { k in Double(truth.filter { $0 == k }.count) / 10 }
            let order = (0..<4).sorted { speech[$0] > speech[$1] }
            detail.append("\(meeting): seconds each headset dominates \(speech.map { Int($0) }), most first \(order)")
            /// Only the frames headset `k` dominates (its own voice), the first `keep` seconds of them.
            func voice(_ k: Int, keep: Double? = nil) -> [Float] {
                var out = [Float](repeating: 0, count: heads[k].count)
                var kept = 0.0
                for (i, t) in truth.enumerated() where t == k {
                    if let keep, kept >= keep { break }
                    kept += 0.1
                    let a = i * Self.frame, b = min(out.count, a + Self.frame)
                    for j in a..<b { out[j] = heads[k][j] }
                }
                return out
            }
            let (s0, s1, s2, s3) = (order[0], order[1], order[2], order[3])
            let band = Self.callBand
            /// A channel of these voices (headset, seconds kept), rendered as `render` mixes them; the truth
            /// is which voice each frame holds.
            func channel(_ name: String, stated: Int, people: Int, _ voices: [(Int, Double?)],
                         _ render: @escaping ([[Float]]) -> [Float] = { Self.mix($0) }) -> Variant {
                Variant(name: name, stated: stated, people: people, hasEcho: false) {
                    let audio = voices.map { voice($0.0, keep: $0.1) }
                    return (render(audio), Self.dominant(zip(voices, audio).map { (label: $0.0.0, audio: $0.1) }))
                }
            }
            /// A mic channel: these people of this side, and the two who speak most through the speakers.
            func micChannel(_ name: String, stated: Int, local: [(Int, Double?)]) -> Variant {
                Variant(name: name, stated: stated, people: local.count, hasEcho: true) {
                    let own = local.map { voice($0.0, keep: $0.1) }
                    let far = [s0, s1].map { (label: Self.echo + $0, audio: Self.throughTheSpeakers(voice($0))) }
                    let parts = zip(local, own).map { (label: $0.0.0, audio: $0.1) } + far
                    return (Self.mix(own + far.map(\.audio)), Self.dominant(parts))
                }
            }
            let all: [(Int, Double?)] = [(s0, nil), (s1, nil), (s2, nil), (s3, nil)]
            let variants: [Variant] = [
                channel("4 people", stated: 4, people: 4, all),
                channel("4, call band", stated: 4, people: 4, all) { band(Self.mix($0)) },
                channel("4, call band, one 120 s", stated: 4, people: 4, [(s0, nil), (s1, nil), (s2, 120), (s3, nil)]) { band(Self.mix($0)) },
                channel("4, call band, one 60 s, one 30 s sharing a laptop mic", stated: 4, people: 4,
                        [(s0, nil), (s1, nil), (s3, 30), (s2, 60)]) { v in
                    band(Self.mix([v[0], Self.laptopMic(Self.mix([v[1], v[2]])), v[3]]))
                },
                channel("4, two sharing a laptop mic", stated: 4, people: 4, all) { v in
                    Self.mix([v[0], v[1], Self.laptopMic(Self.mix([v[2], v[3]]))])
                },
                channel("4, call band, one 25 s", stated: 4, people: 4, [(s0, nil), (s1, nil), (s2, nil), (s3, 25)]) { band(Self.mix($0)) },
                channel("2 people, stated 4", stated: 4, people: 2, [(s0, nil), (s1, nil)]),
                channel("2, call band, stated 4", stated: 4, people: 2, [(s2, nil), (s3, nil)]) { band(Self.mix($0)) },
                channel("1 person, stated 3", stated: 3, people: 1, [(s0, nil)]),
                channel("1, call band, stated 3", stated: 3, people: 1, [(s1, nil)]) { band(Self.mix($0)) },
                channel("3, one 120 s, stated 4", stated: 4, people: 3, [(s0, nil), (s1, nil), (s2, 120)]),
                micChannel("mic: 1 person + echo, stated 1", stated: 1, local: [(s2, nil)]),
                micChannel("mic: 1 person + echo, stated 2", stated: 2, local: [(s2, nil)]),
                micChannel("mic: echo only, stated 1", stated: 1, local: []),
                micChannel("mic: 2 people (one 30 s) + echo, stated 2", stated: 2, local: [(s2, nil), (s3, 30)]),
                micChannel("mic: 2 people + echo, stated 3", stated: 3, local: [(s2, nil), (s3, nil)]),
            ]

            for v in variants {
                let (audio, vTruth) = v.make()
                let prepared = try await diarizer.prepare(audio: audio, speakerCountHint: v.hasEcho ? v.stated + 1 : v.stated, progress: nil)
                var raw: DiarizationResult
                var echo = SpeakerCountRescue.EchoJudgement.none
                var widerHeldEcho = false
                if v.hasEcho {
                    let wider = try await diarizer.cluster(prepared, numSpeakers: v.stated + 1)
                    echo = Self.echoJudgement(wider, truth: vTruth, hasEcho: true)
                    raw = wider
                    widerHeldEcho = !echo.clusterIDs.isEmpty
                } else {
                    raw = DiarizationResult(segments: [], speakerDatabase: [:])
                }
                if !widerHeldEcho {
                    raw = try await diarizer.cluster(prepared, numSpeakers: v.stated)
                    echo = Self.echoJudgement(raw, truth: vTruth, hasEcho: v.hasEcho)
                }
                let before = SpeakerCountRescue.people(in: raw, keeping: echo.clusterIDs)
                detail.append("\(meeting) \(v.name): clustering \(Self.describe(raw, truth: vTruth, echoVoices: echo.clusterIDs))")
                var regroupedAt = "-", heldText = "-", result = before
                var final = raw, finalEcho = echo
                if before < v.stated {
                    let voices = v.stated + echo.clusterIDs.count
                    let start = ContinuousClock.now
                    let regrouped = try await diarizer.cluster(prepared, exactly: voices)
                    let took = ContinuousClock.now - start
                    allPairs += Self.pairs(regrouped, truth: vTruth)
                    let verdict = SpeakerCountRescue.judge(regrouped, clusteringPeople: before, clusteringEcho: echo) {
                        Self.echoJudgement($0, truth: vTruth, hasEcho: v.hasEcho)
                    }
                    regroupedAt = "\(voices) (\(String(format: "%.1f", Double(took.components.attoseconds) / 1e18 + Double(took.components.seconds))) s)"
                    heldText = "\(verdict.people)\(verdict.adopted ? "" : ", not used")"
                    detail.append("\(meeting) \(v.name): regrouped at \(voices) \(Self.describe(regrouped, truth: vTruth, echoVoices: []))")
                    detail.append("\(meeting) \(v.name): held \(Self.describe(verdict.held.result, truth: vTruth, echoVoices: verdict.echo.clusterIDs))")
                    detail.append("\(meeting) \(v.name): cosines " + Self.pairs(regrouped, truth: vTruth)
                        .map { "\($0.kind) \(String(format: "%.2f", $0.cosine)) (smaller \(Int($0.smaller)) s)" }.joined(separator: "; "))
                    // What holds, scored: a voice split in two kept as two people, a cluster of
                    // several voices kept as one person — the regrouping's own wrong answers.
                    let heldPeople = Self.clusters(verdict.held.result, truth: vTruth).values.filter {
                        !verdict.echo.clusterIDs.contains($0.id) && $0.seconds >= SpeakerCountRescue.minimumSpeechSeconds
                    }
                    let labels = heldPeople.filter { $0.purity >= Self.pure }.compactMap(\.main)
                    if Set(labels).count < labels.count { risks.append("\(meeting) \(v.name): a voice split in two holds as two\(verdict.adopted ? "" : " (not used)")") }
                    for c in heldPeople where c.purity < 0.6 {
                        risks.append("\(meeting) \(v.name): \(c.id) holds, \(Int(c.seconds)) s, only \(Int(c.purity * 100))% one voice\(verdict.adopted ? "" : " (not used)")")
                    }
                    if verdict.adopted {
                        result = verdict.people; final = verdict.held.result; finalEcho = verdict.echo
                        let known = Set(Self.clusters(raw, truth: vTruth).values.filter { !echo.clusterIDs.contains($0.id) }.compactMap(\.main))
                        recoveredSeconds += Self.clusters(final, truth: vTruth).values
                            .filter { !finalEcho.clusterIDs.contains($0.id) && $0.main.map { !known.contains($0) && !Self.isEcho($0) } == true }
                            .map(\.seconds)
                        if result > v.people { failures.append("\(meeting) \(v.name): the regrouping gave \(result) people, there are \(v.people)") }
                    }
                }
                if before > v.people { overSplit.append("\(meeting) \(v.name): the clustering itself found \(before) of \(v.people)") }
                // The other side's voice counted as a person, whoever did it.
                let echoAsPerson = Self.clusters(final, truth: vTruth).values.contains {
                    !finalEcho.clusterIDs.contains($0.id) && Self.isEcho($0.main) && $0.purity >= Self.pure
                        && $0.seconds >= SpeakerCountRescue.minimumSpeechSeconds
                }
                if echoAsPerson { failures.append("\(meeting) \(v.name): the other side's voice counted as a person") }
                lines.append("| \(meeting) | \(v.name) | \(v.stated) | \(v.people) | \(before) | \(regroupedAt) | \(heldText) | \(result) |")
            }
        }

        func range(_ kind: String) -> String {
            let c = allPairs.filter { $0.kind == kind }.map(\.cosine)
            guard let lo = c.min(), let hi = c.max() else { return "none" }
            return "\(String(format: "%.2f", lo)) to \(String(format: "%.2f", hi)) (\(c.count) pairs)"
        }
        let unlikeSplits = allPairs.filter { $0.kind == "same voice" && $0.cosine <= SpeakerCountRescue.maximumSimilarity }
        let summary = [
            "",
            "Cosine between a regrouping's clusters (each at least \(Int(Self.pure * 100))% one voice):",
            "- pieces of one voice: \(range("same voice")); at or under \(SpeakerCountRescue.maximumSimilarity): \(unlikeSplits.isEmpty ? "none" : unlikeSplits.map { "\(String(format: "%.2f", $0.cosine)) with \(Int($0.smaller)) s" }.joined(separator: ", ")) (the floor is \(Int(SpeakerCountRescue.minimumSpeechSeconds)) s)",
            "- two people: \(range("two people"))",
            "- a person and the other side's voice: \(range("person and echo"))",
            "- two of the other side's voices: \(range("two echo voices"))",
            "- either cluster mixed: \(range("mixed"))",
            "Voices the regrouping found that the clustering had not: \(recoveredSeconds.isEmpty ? "none" : recoveredSeconds.sorted().map { "\(Int($0)) s" }.joined(separator: ", "))",
            "What held but is wrong: \(risks.isEmpty ? "none" : risks.joined(separator: "; "))",
            "The clustering's own over-splits (no regrouping runs): \(overSplit.isEmpty ? "none" : overSplit.joined(separator: "; "))",
            "Wrong answers from the regrouping: \(failures.isEmpty ? "none" : failures.joined(separator: "; "))",
        ]
        let text = (lines + summary + ["", "Detail:"] + detail).joined(separator: "\n") + "\n"
        print(text)
        try text.write(to: results.appendingPathComponent("redetect-count.md"), atomically: true, encoding: .utf8)
        #expect(failures.isEmpty, "\(failures)")
    }
}
