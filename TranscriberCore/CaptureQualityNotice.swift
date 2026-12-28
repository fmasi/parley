import Foundation

/// Whether a finished recording should present as trustworthy.
///
/// On 2026-08-04 the capture layer knew, five seconds in, that the remote track was being written at
/// the wrong rate. It recorded that faithfully into `capture_provenance` and the `.diag.jsonl`. Then
/// the app posted "Transcription Complete" and opened the rename dialog exactly as it does for a
/// clean recording, and the user discovered the corruption by ear two hours later.
///
/// For a tool whose purpose is a courtroom-grade record of a meeting, filing an exhibit the system
/// already knows is tainted — without saying so — is worse than never having detected it. The
/// knowledge existed; nothing carried it to the human. This type is that carrier.
public enum CaptureQualityNotice {

    /// What each `…(inTranscriptAt:)` reader answers when the transcript can't be read back (missing,
    /// unreadable, not a transcript). Not an alarm about the audio — but not "nothing wrong" either:
    /// answering 0/0/1 for a file nobody read turned it into a plain "Transcription Complete". The
    /// title and body then say the transcript could not be checked. A sentinel rather than an
    /// optional, so the one call site (`RecordingCoordinator.presentCompletedTranscription`) needs no
    /// change to be honest.
    public static let unreadable = -1

    private static let couldNotCheck = "Parley couldn't re-read the transcript to check it"

    /// Notification title for a completed transcription, with precedence unreadable > recognition failed (nothing
    /// transcribed) > no speech > a side not captured > a side partly captured > recognition failed on some chunks > the
    /// remote side uncertain > a side briefly affected > capture anomalies > processing problems > echo marked > complete
    /// (§7.3, #223).
    ///
    /// A transcript that could not be re-read leads: none of the others can be known, and
    /// "Complete" would be a clean bill for a file nobody checked. An empty transcript comes next:
    /// "Transcription Complete" over a file with no words in it is the most misleading thing this
    /// notice could say. The per-side verdict (`capture_provenance.<side>_coverage.status`, the fact the
    /// summary banner uses) comes before the ring's anomalies: a side that delivered nothing may carry no
    /// anomaly at all — a crashed helper's undrained ring, a recording too short to judge live (final review
    /// R-I2). Anomalies beat processing problems because they mean the AUDIO itself may be wrong; the body
    /// still names every side and every non-zero count.
    ///
    /// `remoteStatus` / `localStatus`: a `TrackAccounting.Status` raw value, nil when the record has none
    /// (never an invented alarm); `idle` and `healthy` say nothing.
    ///
    /// `remoteUncertainSeconds` (#333 R3, `TrackAccounting.uncertainSilenceSeconds`): the remote side's status is
    /// `healthy` or `degraded`, yet a significant part of it is silence nobody can vouch for — the fact the summary's
    /// "uncertain" line states, said here too so a recording with no summary still says it. Below a side not or partly
    /// captured: that is a known loss, and those statuses never carry this value for the remote side. Above the brief
    /// glitch and the anomaly count: minutes that may not have been captured outweigh seconds at the wrong rate.
    ///
    /// `echoLines`: `EchoNotice.Findings.completionLines` — above 0 when the recording has an echo voice
    /// (#244). Last in the precedence: the lines are marked and nothing is missing, so it is information,
    /// never said in place of a problem. The body carries it either way.
    ///
    /// `echoNotRemovedChunks`: `echoNotRemovedChunkCount(inTranscriptAt:)` — chunks where mic echo cancellation was on
    /// but failed or removed next to nothing (#361). Just above the echo marked: the user asked for the echo to be
    /// removed and it was not, but nothing is missing.
    ///
    /// `recognitionFailedChunks`: `recognitionFailedChunkCount(inTranscriptAt:)` — chunks whose speech recognition failed
    /// (`asr_failed`, #223). With no segment at all the engine failed: "Transcription failed", right below unreadable —
    /// never "Complete", and never "no speech", which would put the emptiness down to silence. With segments it is
    /// "Transcription incomplete", below a side not or partly captured (a known capture loss, said first) and above the
    /// rest: those chunks' words are missing for certain, where everything below only may be.
    public static func completionTitle(anomalyCount: Int, problemChunkCount: Int, segmentCount: Int,
                                       remoteStatus: String? = nil, localStatus: String? = nil, echoLines: Int = 0,
                                       remoteUncertainSeconds: Double? = nil, echoNotRemovedChunks: Int = 0,
                                       recognitionFailedChunks: Int = 0) -> String {
        if [anomalyCount, problemChunkCount, segmentCount, recognitionFailedChunks].contains(unreadable) {
            return "Transcription finished — \(couldNotCheck)"
        }
        if segmentCount == 0, recognitionFailedChunks > 0 { return "Transcription failed — speech recognition did not work" }
        if segmentCount == 0 { return "Transcription Complete — no speech was transcribed" }
        let remote = side(remoteStatus), local = side(localStatus)
        switch (remote, local) {
        case (.neverDelivered?, .neverDelivered?): return "Transcription Complete — neither side was captured"
        case (.neverDelivered?, _): return "Transcription Complete — the other side was not captured"
        case (_, .neverDelivered?): return "Transcription Complete — your microphone was not captured"
        case (.compromised?, _), (_, .compromised?): return "Transcription Complete — capture compromised"
        default: break
        }
        if recognitionFailedChunks > 0 { return "Transcription incomplete — \(recognitionPhrase(recognitionFailedChunks))" }
        switch (remote, local) {
        case _ where uncertain(remoteUncertainSeconds) != nil: return "Transcription Complete — remote audio uncertain"
        // A drift healed in seconds (#308): said, but not as a compromised capture.
        case (.degraded?, _), (_, .degraded?): return "Transcription Complete — brief capture glitch"
        default: break
        }
        if anomalyCount > 0 { return "Transcription Complete — capture anomalies" }
        if problemChunkCount > 0 { return "Transcription Complete — \(problemPhrase(problemChunkCount))" }
        if echoNotRemovedChunks > 0 { return "Transcription Complete — echo not removed" }
        if echoLines > 0 { return "Transcription Complete — \(EchoNotice.completionTitle)" }
        return "Transcription Complete"
    }

    /// Notification body: the file name, then each side not (or partly) captured, then every non-zero count,
    /// then the echo cancellation that did not work and the echo voice (`echoNotRemovedChunks`, `echoLines`, as for
    /// the title).
    /// `removedRecordings` (#224): how many older recordings lost their audio to the storage limit — a line of its own.
    public static func completionBody(fileName: String, anomalyCount: Int, problemChunkCount: Int, segmentCount: Int,
                                      remoteStatus: String? = nil, localStatus: String? = nil, echoLines: Int = 0,
                                      removedRecordings: Int = 0, remoteUncertainSeconds: Double? = nil,
                                      remoteUncertainIsLowerBound: Bool = false, echoNotRemovedChunks: Int = 0,
                                      recognitionFailedChunks: Int = 0, otherProblemChunks: Int = 0,
                                      truncatedArchives: [String] = [],
                                      notOpened: [CaptureStreamPlan.Withheld] = []) -> String {
        var body = recordBody(fileName: fileName, anomalyCount: anomalyCount, problemChunkCount: problemChunkCount, segmentCount: segmentCount,
                              remoteStatus: remoteStatus, localStatus: localStatus, echoLines: echoLines,
                              remoteUncertainSeconds: remoteUncertainSeconds, remoteUncertainIsLowerBound: remoteUncertainIsLowerBound,
                              echoNotRemovedChunks: echoNotRemovedChunks, recognitionFailedChunks: recognitionFailedChunks,
                              otherProblemChunks: otherProblemChunks, notOpened: notOpened)
        if let line = truncatedArchiveLine(truncatedArchives) { body += "\n" + line }
        guard let line = storageLimitLine(removedRecordings: removedRecordings) else { return body }
        return body + "\n" + line
    }

    /// The completion notice's line for archives a crash recovery could read only in part (`archive_truncated`): what was
    /// read of each, and that the rest is missing. nil when none.
    public static func truncatedArchiveLine(_ details: [String]) -> String? {
        guard !details.isEmpty else { return nil }
        let parts = details.count == 1 ? "1 part's audio was damaged" : "\(details.count) parts' audio was damaged"
        return "\(parts): only \(details.joined(separator: ", ")); the rest of \(details.count == 1 ? "it" : "them") is missing"
    }

    /// The `detail` of every `archive_truncated` in `metadata.processing_issues` ("23.4 s of 60.0 s readable"), in the
    /// record's order; empty when none or unreadable (the problem count still says it). Synchronous file I/O — call off
    /// the main actor, like `anomalyCount(inTranscriptAt:)`.
    public static func truncatedArchiveDetails(inTranscriptAt url: URL) -> [String] {
        guard let metadata = readRoot(url)?["metadata"] as? [String: Any],
              let issues = metadata["processing_issues"] as? [[String: Any]]
        else { return [] }
        return issues.filter { $0["code"] as? String == ChunkIssue.Code.archiveTruncated.rawValue }
            .map { $0["detail"] as? String ?? "part of it readable" }
    }

    /// The completion notice's line when the storage limit removed older audio (#224); nil when nothing was removed.
    public static func storageLimitLine(removedRecordings count: Int) -> String? {
        guard count > 0 else { return nil }
        let noun = count == 1 ? "recording" : "recordings"
        return "Removed the audio of \(count) older \(noun) to stay within the storage limit; transcripts are kept."
    }

    private static func recordBody(fileName: String, anomalyCount: Int, problemChunkCount: Int, segmentCount: Int,
                                   remoteStatus: String?, localStatus: String?, echoLines: Int, remoteUncertainSeconds: Double?,
                                   remoteUncertainIsLowerBound: Bool, echoNotRemovedChunks: Int,
                                   recognitionFailedChunks: Int, otherProblemChunks: Int,
                                   notOpened: [CaptureStreamPlan.Withheld]) -> String {
        let parts = recordParts(anomalyCount: anomalyCount, problemChunkCount: problemChunkCount, segmentCount: segmentCount,
                                remoteStatus: remoteStatus, localStatus: localStatus, echoLines: echoLines,
                                remoteUncertainSeconds: remoteUncertainSeconds, remoteUncertainIsLowerBound: remoteUncertainIsLowerBound,
                                echoNotRemovedChunks: echoNotRemovedChunks, recognitionFailedChunks: recognitionFailedChunks,
                                otherProblemChunks: otherProblemChunks, notOpened: notOpened)
        guard !parts.isEmpty else { return fileName }
        return "\(fileName) — " + parts.joined(separator: "; ")
    }

    /// What the body says after the file name, one part per problem in the title's order; empty for a clean record.
    private static func recordParts(anomalyCount: Int, problemChunkCount: Int, segmentCount: Int,
                                    remoteStatus: String?, localStatus: String?, echoLines: Int, remoteUncertainSeconds: Double?,
                                    remoteUncertainIsLowerBound: Bool, echoNotRemovedChunks: Int,
                                    recognitionFailedChunks: Int, otherProblemChunks: Int,
                                    notOpened: [CaptureStreamPlan.Withheld] = []) -> [String] {
        if [anomalyCount, problemChunkCount, segmentCount, recognitionFailedChunks, otherProblemChunks].contains(unreadable) {
            return [couldNotCheck]
        }
        var parts: [String] = []
        // A failed engine (#223): first, with what to do — the audio is kept (`asr_failed` keeps a chunk's WAVs, P3).
        if recognitionFailedChunks > 0, segmentCount == 0 {
            parts.append("\(recognitionPhrase(recognitionFailedChunks)), so nothing was transcribed; the audio is kept. "
                         + "Check the transcription engine in Settings")
        } else if segmentCount == 0 {
            parts.append("no speech was transcribed")
        } else if recognitionFailedChunks > 0 {
            parts.append("\(recognitionPhrase(recognitionFailedChunks)); \(recognitionFailedChunks == 1 ? "its" : "their") audio is kept")
        }
        for (track, name, status, silence) in [(CaptureTrack.system, "remote audio", side(remoteStatus), uncertain(remoteUncertainSeconds)),
                                               (CaptureTrack.mic, "microphone", side(localStatus), nil)] {
            // Why, when the side was left out at the start for want of its permission (no surprise prompts).
            let why = notOpened.first { $0.track == track }.map { ": \($0.reason)" } ?? ""
            switch status {
            case .neverDelivered?: parts.append("\(name) not captured\(why)")
            case .compromised?: parts.append("\(name) partly captured")
            default: break
            }
            // In the title's order: the silence nobody can vouch for (#333 R3), then the brief glitch.
            // "at least": zeros summed over a measured and an unmeasured helper session, as the summary words it.
            if let silence {
                parts.append("\(name): \(remoteUncertainIsLowerBound ? "at least " : "")\(silence) s of silence could not be confirmed")
            }
            if status == .degraded { parts.append("\(name) briefly affected") }
        }
        if anomalyCount > 0 {
            let noun = anomalyCount == 1 ? "anomaly" : "anomalies"
            parts.append("\(anomalyCount) capture \(noun) recorded; audio may be affected")
        }
        // With a failed recognition said above, the rest are the chunks with a problem OTHER than it
        // (`otherProblemChunkCount`), counted by chunk — never inferred from the two totals (an `archive_failed` beside an
        // `asr_failed` on one chunk is still said).
        if recognitionFailedChunks > 0 {
            if otherProblemChunks > 0 {
                parts.append(otherProblemChunks == 1 ? "1 chunk had other processing problems"
                                                     : "\(otherProblemChunks) chunks had other processing problems")
            }
        } else if problemChunkCount > 0 {
            parts.append(problemPhrase(problemChunkCount))
        }
        if echoNotRemovedChunks > 0 {
            let chunks = echoNotRemovedChunks == 1 ? "1 part" : "\(echoNotRemovedChunks) parts"
            parts.append("echo cancellation did not work on \(chunks) of the recording; echo may show")
        }
        if let echo = EchoNotice.completionNotice(lines: echoLines) { parts.append(echo) }
        return parts
    }

    /// A side's verdict worth saying: `neverDelivered`, `compromised` or `degraded`; nil otherwise (absent, unknown, idle,
    /// healthy).
    private static func side(_ status: String?) -> TrackAccounting.Status? {
        switch status.flatMap(TrackAccounting.Status.init(rawValue:)) {
        case .neverDelivered?: return .neverDelivered
        case .compromised?: return .compromised
        case .degraded?: return .degraded
        default: return nil
        }
    }

    /// Whole seconds of unconfirmed silence to say; nil when there is none, or the value is not one a recording has.
    private static func uncertain(_ seconds: Double?) -> String? {
        guard let seconds, seconds.isFinite, seconds >= 0, seconds < 3_153_600_000 else { return nil }
        return String(format: "%.0f", seconds)
    }

    private static func problemPhrase(_ count: Int) -> String {
        count == 1 ? "1 chunk had processing problems" : "\(count) chunks had processing problems"
    }

    private static func recognitionPhrase(_ count: Int) -> String {
        count == 1 ? "speech recognition failed on 1 chunk" : "speech recognition failed on \(count) chunks"
    }

    /// Distinct chunks with a content-affecting issue other than `asr_failed` — whether or not the chunk also failed
    /// recognition — for the body beside the failed recognition (#223 review). 0 when absent, `unreadable` when the
    /// transcript can't be read back. Synchronous file I/O — call off the main actor.
    public static func otherProblemChunkCount(inTranscriptAt url: URL) -> Int {
        readRoot(url).map(otherProblemChunkCount(json:)) ?? unreadable
    }

    /// `otherProblemChunkCount(inTranscriptAt:)` of an already parsed transcript (its root object): no file access.
    public static func otherProblemChunkCount(json root: [String: Any]) -> Int {
        guard let metadata = root["metadata"] as? [String: Any],
              let issues = metadata["processing_issues"] as? [[String: Any]]
        else { return 0 }
        return ChunkIssue.problemCounts(in: issues.filter { $0["code"] as? String != ChunkIssue.Code.asrFailed.rawValue }).chunks
    }

    /// Distinct chunks whose speech recognition failed — `asr_failed` on either side, in `metadata.processing_issues`
    /// (#223). 0 when absent (never an invented alarm), `unreadable` when the transcript can't be read back. A single-file
    /// transcript's issues carry no chunk: it counts as one. Synchronous file I/O — call off the main actor, like
    /// `anomalyCount(inTranscriptAt:)`.
    public static func recognitionFailedChunkCount(inTranscriptAt url: URL) -> Int {
        readRoot(url).map(recognitionFailedChunkCount(json:)) ?? unreadable
    }

    /// `recognitionFailedChunkCount(inTranscriptAt:)` of an already parsed transcript: no file access.
    public static func recognitionFailedChunkCount(json root: [String: Any]) -> Int {
        guard let metadata = root["metadata"] as? [String: Any],
              let issues = metadata["processing_issues"] as? [[String: Any]]
        else { return 0 }
        let failed = issues.filter { $0["code"] as? String == ChunkIssue.Code.asrFailed.rawValue }
        return Set(failed.map { $0["chunk"] as? Int ?? -1 }).count
    }

    /// Read the CONTENT-compromising anomaly count a transcript carries in
    /// `metadata.capture_provenance.quality_anomaly_count`.
    ///
    /// Deliberately NOT `anomaly_count`: that includes `.streamStopError`, which is recorded for a
    /// benign Bluetooth route change and fires on nearly every recording made on the default source
    /// with wireless headphones. Reading it would brand healthy recordings as suspect and destroy the
    /// signal on arrival. See `CaptureEventKind.qualityCompromising`.
    ///
    /// Reading it back from the artifact (rather than threading it through every call site) means the
    /// crash-recovery and salvage paths get the same treatment as a clean stop for free — those are
    /// exactly the paths where a compromised capture is most likely and least examined.
    /// Returns 0 when the field is absent (never invent an alarm), `unreadable` when the transcript
    /// itself can't be read back.
    ///
    /// - Important: synchronous file I/O. A long meeting's transcript can reach several hundred KB,
    ///   so call this OFF the main actor (`RecordingCoordinator` uses a detached task) — blocking
    ///   the UI to decide how to phrase a notification would be a poor trade.
    public static func anomalyCount(inTranscriptAt url: URL) -> Int {
        readRoot(url).map(anomalyCount(json:)) ?? unreadable
    }

    /// `anomalyCount(inTranscriptAt:)` of an already parsed transcript: no file access.
    public static func anomalyCount(json root: [String: Any]) -> Int {
        guard let metadata = root["metadata"] as? [String: Any],
              let provenance = metadata["capture_provenance"] as? [String: Any]
        else { return 0 }
        // Transcripts written before this field existed simply have no quality signal — absent means
        // 0, never a retroactive alarm.
        // `as? Int` already bridges the NSNumber that JSONSerialization produces for JSON integers.
        let count = provenance["quality_anomaly_count"] as? Int ?? 0
        // A drift the Stop ended after the other side's last word (#333 R5) is recorded, not announced: it leaves the
        // count read here, or the notice would fall through to "1 capture anomaly recorded; audio may be affected"
        // for a drift that touched nothing anybody said. `quality_anomaly_count` itself stays as recorded.
        return max(0, count - RateDriftWindow.unannounced(inSide: provenance["remote_coverage"] as? [String: Any]))
    }

    /// Distinct chunks with a content-affecting processing issue, computed from
    /// `metadata.processing_issues` itself — never a stored summary key that could disagree with it.
    /// 0 when absent (never invent an alarm), `unreadable` when the transcript can't be read back.
    /// Synchronous file I/O — call off the main actor, like `anomalyCount(inTranscriptAt:)`.
    public static func problemChunkCount(inTranscriptAt url: URL) -> Int {
        readRoot(url).map(problemChunkCount(json:)) ?? unreadable
    }

    /// `problemChunkCount(inTranscriptAt:)` of an already parsed transcript: no file access.
    public static func problemChunkCount(json root: [String: Any]) -> Int {
        guard let metadata = root["metadata"] as? [String: Any],
              let issues = metadata["processing_issues"] as? [[String: Any]]
        else { return 0 }
        return ChunkIssue.problemCounts(in: issues).chunks
    }

    /// Distinct chunks where mic echo cancellation was on but did not remove the echo (#361): `echo_cancel_failed`
    /// or `echo_cancel_ineffective` in `metadata.processing_issues`. 0 when absent, `unreadable` when the transcript
    /// can't be read back. Synchronous file I/O — call off the main actor, like `anomalyCount(inTranscriptAt:)`.
    public static func echoNotRemovedChunkCount(inTranscriptAt url: URL) -> Int {
        readRoot(url).map(echoNotRemovedChunkCount(json:)) ?? unreadable
    }

    /// `echoNotRemovedChunkCount(inTranscriptAt:)` of an already parsed transcript: no file access.
    public static func echoNotRemovedChunkCount(json root: [String: Any]) -> Int {
        guard let metadata = root["metadata"] as? [String: Any],
              let issues = metadata["processing_issues"] as? [[String: Any]]
        else { return 0 }
        let codes: Set<String> = [ChunkIssue.Code.echoCancelFailed.rawValue, ChunkIssue.Code.echoCancelIneffective.rawValue]
        let matching = issues.filter { ($0["code"] as? String).map(codes.contains) ?? false }
        // A single-file transcript's issues carry no chunk: it counts as one.
        return Set(matching.map { $0["chunk"] as? Int ?? -1 }).count
    }

    /// How many readable segments the transcript holds — flagged ones (`filtered` / `echo`) are
    /// hidden from every rendering, so they are not speech anyone can read. A file that can't be
    /// read back, or holds no segment list, answers `unreadable`, not 0: failing to read it is not
    /// evidence that no speech was transcribed, and "no speech" is an alarm.
    public static func segmentCount(inTranscriptAt url: URL) -> Int {
        readRoot(url).map(segmentCount(json:)) ?? unreadable
    }

    /// `segmentCount(inTranscriptAt:)` of an already parsed transcript: `unreadable` when it holds no segment list.
    public static func segmentCount(json root: [String: Any]) -> Int {
        guard let segments = root["segments"] as? [[String: Any]] else { return unreadable }
        return segments.filter { !TranscriptAssembler.isFlagged($0) }.count
    }

    /// Each side's verdict, `metadata.capture_provenance.{remote,local}_coverage.status` — the fact the summary banner
    /// uses (final review R-I2). nil when the transcript can't be read back (the caller says it could not check); each
    /// side nil when its key is absent (never an invented alarm). Synchronous file I/O — call off the main actor, like
    /// `anomalyCount(inTranscriptAt:)`.
    ///
    /// What the notice is to say, not the record: a remote side `degraded` only by drifts the Stop ended after its
    /// last speech (`RateDriftWindow.unannounced`, #333 R5) answers nil — nothing to say, as the summary banner says
    /// nothing. The transcript still reads `degraded`.
    ///
    /// `remoteUncertainSeconds`: `TrackAccounting.uncertainSilenceSeconds` of the remote side (#333 R3), from the same
    /// read; nil when the rule does not hold, and always for a record without `exact_zero_unproven_seconds`.
    /// `remoteUncertainIsLowerBound`: the side's `exact_zero_seconds_is_lower_bound`, which covers the unproven
    /// seconds too — the body then says "at least".
    public static func sideStatuses(inTranscriptAt url: URL)
        -> (remote: String?, local: String?, remoteUncertainSeconds: Double?, remoteUncertainIsLowerBound: Bool)? {
        readRoot(url).map(sideStatuses(json:))
    }

    /// `sideStatuses(inTranscriptAt:)` of an already parsed transcript: no file access, so never nil.
    public static func sideStatuses(json root: [String: Any])
        -> (remote: String?, local: String?, remoteUncertainSeconds: Double?, remoteUncertainIsLowerBound: Bool) {
        let provenance = (root["metadata"] as? [String: Any])?["capture_provenance"] as? [String: Any]
        func status(_ key: String) -> String? { (provenance?[key] as? [String: Any])?["status"] as? String }
        let remote = provenance?["remote_coverage"] as? [String: Any]
        let remoteUnannounced = RateDriftWindow.unannounced(inSide: remote) > 0
        return (remoteUnannounced ? nil : status("remote_coverage"), status("local_coverage"),
                TrackAccounting.uncertainSilenceSeconds(inRemoteSide: remote), remote?["exact_zero_seconds_is_lower_bound"] as? Bool == true)
    }

    // MARK: - From one parse

    /// Every fact the completion notice is built from, read from one already parsed transcript (#152): the library reads
    /// a meeting's file once, for its lines and for this. The per-file readers above answer the same for the same
    /// document (`CaptureQualityNoticeJSONTests`).
    public struct Facts: Equatable, Sendable {
        public let anomalyCount: Int
        public let problemChunkCount: Int
        public let segmentCount: Int
        public let remoteStatus: String?
        public let localStatus: String?
        public let remoteUncertainSeconds: Double?
        public let remoteUncertainIsLowerBound: Bool
        /// `EchoNotice.Findings.completionLines`.
        public let echoLines: Int
        public let echoNotRemovedChunks: Int
        public let recognitionFailedChunks: Int
        public let otherProblemChunks: Int
        /// Whether the transcript has a capture record (`metadata.capture_provenance`). An older build's or the CLI's
        /// has none: nothing says how its audio was captured.
        public let captureRecorded: Bool
        /// The sides a start left out for want of their permission (`capture_provenance.not_opened`).
        public let notOpened: [CaptureStreamPlan.Withheld]

        public init(json root: [String: Any]) {
            let sides = CaptureQualityNotice.sideStatuses(json: root)
            anomalyCount = CaptureQualityNotice.anomalyCount(json: root)
            problemChunkCount = CaptureQualityNotice.problemChunkCount(json: root)
            segmentCount = CaptureQualityNotice.segmentCount(json: root)
            remoteStatus = sides.remote
            localStatus = sides.local
            remoteUncertainSeconds = sides.remoteUncertainSeconds
            remoteUncertainIsLowerBound = sides.remoteUncertainIsLowerBound
            echoLines = EchoNotice.Findings(json: root).completionLines
            echoNotRemovedChunks = CaptureQualityNotice.echoNotRemovedChunkCount(json: root)
            recognitionFailedChunks = CaptureQualityNotice.recognitionFailedChunkCount(json: root)
            otherProblemChunks = CaptureQualityNotice.otherProblemChunkCount(json: root)
            captureRecorded = (root["metadata"] as? [String: Any])?["capture_provenance"] is [String: Any]
            notOpened = CaptureQualityNotice.notOpened(json: root)
        }

        /// `completionTitle` of these facts.
        public var title: String {
            CaptureQualityNotice.completionTitle(
                anomalyCount: anomalyCount, problemChunkCount: problemChunkCount, segmentCount: segmentCount,
                remoteStatus: remoteStatus, localStatus: localStatus, echoLines: echoLines,
                remoteUncertainSeconds: remoteUncertainSeconds, echoNotRemovedChunks: echoNotRemovedChunks,
                recognitionFailedChunks: recognitionFailedChunks)
        }

        /// `completionBody` of these facts.
        public func body(fileName: String, removedRecordings: Int = 0) -> String {
            CaptureQualityNotice.completionBody(
                fileName: fileName, anomalyCount: anomalyCount, problemChunkCount: problemChunkCount, segmentCount: segmentCount,
                remoteStatus: remoteStatus, localStatus: localStatus, echoLines: echoLines, removedRecordings: removedRecordings,
                remoteUncertainSeconds: remoteUncertainSeconds, remoteUncertainIsLowerBound: remoteUncertainIsLowerBound,
                echoNotRemovedChunks: echoNotRemovedChunks, recognitionFailedChunks: recognitionFailedChunks,
                otherProblemChunks: otherProblemChunks, notOpened: notOpened)
        }

        /// The body's words after the file name, as one line starting with a capital; nil for a clean record — the title a
        /// plain "Transcription Complete" and a capture record present. A transcript with no capture record says so
        /// (`notRecorded`), last: nil would read as clean, and nothing vouches for its audio. The completion notice does not
        /// say it (it is posted for the app's own recordings, which always have one).
        public var qualityLine: String? {
            var parts = CaptureQualityNotice.recordParts(
                anomalyCount: anomalyCount, problemChunkCount: problemChunkCount, segmentCount: segmentCount,
                remoteStatus: remoteStatus, localStatus: localStatus, echoLines: echoLines,
                remoteUncertainSeconds: remoteUncertainSeconds, remoteUncertainIsLowerBound: remoteUncertainIsLowerBound,
                echoNotRemovedChunks: echoNotRemovedChunks, recognitionFailedChunks: recognitionFailedChunks,
                otherProblemChunks: otherProblemChunks, notOpened: notOpened)
            if !captureRecorded, parts != [CaptureQualityNotice.couldNotCheck] { parts.append(CaptureQualityNotice.notRecorded) }
            guard let first = parts.first?.first else { return nil }
            return first.uppercased() + String(parts.joined(separator: "; ").dropFirst())
        }
    }

    /// The sides a start left out for want of their permission, from `capture_provenance.not_opened`; empty when none
    /// (or the transcript predates it). No file access.
    public static func notOpened(json root: [String: Any]) -> [CaptureStreamPlan.Withheld] {
        let provenance = (root["metadata"] as? [String: Any])?["capture_provenance"] as? [String: Any]
        return (provenance?["not_opened"] as? [[String: Any]] ?? []).compactMap { entry in
            guard let track = (entry["track"] as? String).flatMap(CaptureTrack.init(rawValue:)),
                  let permission = entry["permission"] as? String, let status = entry["status"] as? String else { return nil }
            return CaptureStreamPlan.Withheld(track: track, permission: permission, status: status)
        }
    }

    /// `notOpened(json:)` of the transcript at `url`; empty when it cannot be read.
    public static func notOpened(inTranscriptAt url: URL) -> [CaptureStreamPlan.Withheld] {
        readRoot(url).map(notOpened(json:)) ?? []
    }

    /// The quality line's part for a transcript with no capture record.
    static let notRecorded = "capture quality not recorded"

    /// The one line a meeting's header shows about its record (#152): what the completion notice's body says, nil when it
    /// has nothing to say. From an already parsed transcript; no file access.
    public static func qualityLine(json root: [String: Any]) -> String? { Facts(json: root).qualityLine }

    private static func readRoot(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}
