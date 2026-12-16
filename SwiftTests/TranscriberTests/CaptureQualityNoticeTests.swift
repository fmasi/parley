import Testing
import Foundation
@testable import TranscriberCore

/// A recording the system knows is compromised must not present as clean.
///
/// The 2026-08-04 failure was detected by the capture layer at t≈5s, stamped into
/// `capture_provenance`, and then announced with an unconditional "Transcription Complete".
@Suite struct CaptureQualityNoticeTests {

    @Test func cleanCaptureKeepsTheNormalTitle() {
        #expect(CaptureQualityNotice.completionTitle(anomalyCount: 0, problemChunkCount: 0, segmentCount: 1) == "Transcription Complete")
        #expect(CaptureQualityNotice.completionBody(fileName: "meeting.json", anomalyCount: 0, problemChunkCount: 0, segmentCount: 1)
                == "meeting.json")
    }

    @Test func anomaliesChangeTheTitle() {
        #expect(CaptureQualityNotice.completionTitle(anomalyCount: 1, problemChunkCount: 0, segmentCount: 1)
                == "Transcription Complete — capture anomalies")
    }

    @Test func bodyNamesTheCountAndPluralisesProperly() {
        #expect(CaptureQualityNotice.completionBody(fileName: "m.json", anomalyCount: 1, problemChunkCount: 0, segmentCount: 1)
                .contains("1 capture anomaly"))
        #expect(CaptureQualityNotice.completionBody(fileName: "m.json", anomalyCount: 3, problemChunkCount: 0, segmentCount: 1)
                .contains("3 capture anomalies"))
    }

    // MARK: - Reading it back off the artifact

    private func writeTranscript(_ json: [String: Any]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("quality-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        return url
    }

    @Test func readsAnomalyCountFromProvenance() throws {
        let url = try writeTranscript([
            "metadata": ["capture_provenance": ["quality_anomaly_count": 2]],
            "segments": [],
        ])
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(CaptureQualityNotice.anomalyCount(inTranscriptAt: url) == 2)
    }

    /// The real 2026-08-04 shape: one rateDrift anomaly in an otherwise ordinary transcript.
    @Test func readsTheIncidentShape() throws {
        let url = try writeTranscript([
            "metadata": [
                "engine": "fluid_audio",
                "capture_provenance": [
                    "anomaly_count": 1,
                    "quality_anomaly_count": 1,
                    "system_format": "24000Hz/2ch",
                ],
            ],
            "segments": [],
        ])
        defer { try? FileManager.default.removeItem(at: url) }
        let count = CaptureQualityNotice.anomalyCount(inTranscriptAt: url)
        #expect(count == 1)
        #expect(CaptureQualityNotice.completionTitle(anomalyCount: count, problemChunkCount: 0, segmentCount: 1)
                == "Transcription Complete — capture anomalies")
    }

    // MARK: - Never invent an alarm

    @Test func missingProvenanceIsNotAnAlarm() throws {
        let url = try writeTranscript(["metadata": ["engine": "fluid_audio"], "segments": []])
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(CaptureQualityNotice.anomalyCount(inTranscriptAt: url) == 0)
    }

    /// The calibration that keeps the label meaningful: a benign Bluetooth route change is recorded
    /// as an anomaly and fully recovered. It fires on nearly every recording made on the default
    /// source with wireless headphones, so counting it would brand healthy recordings as suspect.
    @Test func recoveredRouteChangeAnomaliesDoNotTaintTheRecording() throws {
        let url = try writeTranscript([
            "metadata": ["capture_provenance": [
                "anomaly_count": 2,          // two benign stream stops, both recovered
                "quality_anomaly_count": 0,
                "route_changes": 2,
                "recovered": true,
            ]],
            "segments": [],
        ])
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(CaptureQualityNotice.anomalyCount(inTranscriptAt: url) == 0)
        #expect(CaptureQualityNotice.completionTitle(anomalyCount: 0, problemChunkCount: 0, segmentCount: 1) == "Transcription Complete")
    }

    /// R2 follow-up 2: a transcript that can't be re-read was reported as plain "Transcription
    /// Complete" — every reader answered "nothing wrong" (0, 0, 1) for a file it never read. Not an
    /// alarm about the audio, but never a clean bill either: the notice says it could not check.
    @Test func anUnreadableTranscriptIsNeverPlainComplete() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("does-not-exist-\(UUID().uuidString).json")
        let garbage = FileManager.default.temporaryDirectory.appendingPathComponent("garbage-\(UUID().uuidString).json")
        try Data("{not json".utf8).write(to: garbage)
        defer { try? FileManager.default.removeItem(at: garbage) }
        for url in [missing, garbage] {
            let (a, p, s) = (CaptureQualityNotice.anomalyCount(inTranscriptAt: url), CaptureQualityNotice.problemChunkCount(inTranscriptAt: url),
                             CaptureQualityNotice.segmentCount(inTranscriptAt: url))
            #expect(a == CaptureQualityNotice.unreadable && p == CaptureQualityNotice.unreadable && s == CaptureQualityNotice.unreadable)
            #expect(CaptureQualityNotice.completionTitle(anomalyCount: a, problemChunkCount: p, segmentCount: s)
                    == "Transcription finished — Parley couldn't re-read the transcript to check it")
            #expect(CaptureQualityNotice.completionBody(fileName: "m.json", anomalyCount: a, problemChunkCount: p, segmentCount: s)
                    == "m.json — Parley couldn't re-read the transcript to check it")
        }
        // Any one reader failing is enough (the file can change between reads): never plain "Complete".
        #expect(CaptureQualityNotice.completionTitle(anomalyCount: 0, problemChunkCount: 0, segmentCount: CaptureQualityNotice.unreadable)
                == "Transcription finished — Parley couldn't re-read the transcript to check it")
        #expect(CaptureQualityNotice.completionTitle(anomalyCount: CaptureQualityNotice.unreadable, problemChunkCount: 0, segmentCount: 5)
                != "Transcription Complete")
    }

    /// A readable transcript that simply predates a field is still read as "nothing recorded" — the
    /// unreadable answer is for a file that could not be read at all.
    @Test func aReadableTranscriptWithoutTheFieldsIsNotUnreadable() throws {
        let url = try writeTranscript(["metadata": ["engine": "fluid_audio"], "segments": [["start": 0, "end": 1, "text": "x", "speaker": "S"]]])
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(CaptureQualityNotice.anomalyCount(inTranscriptAt: url) == 0)
        #expect(CaptureQualityNotice.problemChunkCount(inTranscriptAt: url) == 0)
        #expect(CaptureQualityNotice.segmentCount(inTranscriptAt: url) == 1)
    }

    // MARK: - Processing problems and empty transcripts (§7.3)

    /// §7.3 precedence: no speech > capture anomalies > processing problems > complete.
    @Test func processingIssuesGetTheirOwnTitleWithPrecedence() {
        #expect(CaptureQualityNotice.completionTitle(anomalyCount: 0, problemChunkCount: 2, segmentCount: 40) == "Transcription Complete — 2 chunks had processing problems")
        #expect(CaptureQualityNotice.completionTitle(anomalyCount: 0, problemChunkCount: 1, segmentCount: 40) == "Transcription Complete — 1 chunk had processing problems")
        #expect(CaptureQualityNotice.completionTitle(anomalyCount: 0, problemChunkCount: 0, segmentCount: 0) == "Transcription Complete — no speech was transcribed")
        #expect(CaptureQualityNotice.completionTitle(anomalyCount: 1, problemChunkCount: 1, segmentCount: 40) == "Transcription Complete — capture anomalies")
        #expect(CaptureQualityNotice.completionTitle(anomalyCount: 0, problemChunkCount: 0, segmentCount: 40) == "Transcription Complete")
        let body = CaptureQualityNotice.completionBody(fileName: "m.json", anomalyCount: 1, problemChunkCount: 2, segmentCount: 40)
        #expect(body.contains("1 capture anomaly") && body.contains("2 chunks had processing problems"))
    }

    // MARK: - A speech engine that failed (#223)

    /// #223: an engine that throws on every chunk (Apple Speech with no language) left `asr_failed` on each chunk and
    /// no segment, and the notice said "Transcription Complete — no speech was transcribed": complete, and the
    /// emptiness put down to silence. A failed engine is a failed transcription, never "Complete" and never "no speech".
    @Test func anEngineThatFailedOnEveryChunkIsATranscriptionFailureNotNoSpeech() {
        let title = CaptureQualityNotice.completionTitle(anomalyCount: 0, problemChunkCount: 3, segmentCount: 0,
                                                         recognitionFailedChunks: 3)
        #expect(title == "Transcription failed — speech recognition did not work")
        #expect(!title.contains("Complete") && !title.contains("no speech"))
        let body = CaptureQualityNotice.completionBody(fileName: "m.json", anomalyCount: 0, problemChunkCount: 3, segmentCount: 0,
                                                       recognitionFailedChunks: 3)
        #expect(body == "m.json — speech recognition failed on 3 chunks, so nothing was transcribed; the audio is kept. Check the transcription engine in Settings")
        // It leads even a side that was not captured: that side's emptiness is not why nothing was transcribed.
        #expect(CaptureQualityNotice.completionTitle(anomalyCount: 2, problemChunkCount: 1, segmentCount: 0, remoteStatus: "neverDelivered",
                                                     recognitionFailedChunks: 1) == "Transcription failed — speech recognition did not work")
        // An unreadable transcript still leads: nothing in it can be known.
        #expect(CaptureQualityNotice.completionTitle(anomalyCount: 0, problemChunkCount: CaptureQualityNotice.unreadable,
                                                     segmentCount: 0, recognitionFailedChunks: 1).hasPrefix("Transcription finished — "))
    }

    /// Recognition that failed on SOME chunks: those chunks' words are missing for sure — said as such, never folded into
    /// "processing problems" under a "Complete" title. Below a side not or partly captured, above everything else.
    @Test func anEngineThatFailedOnSomeChunksMakesTheTranscriptionIncomplete() {
        #expect(CaptureQualityNotice.completionTitle(anomalyCount: 1, problemChunkCount: 2, segmentCount: 40, echoLines: 5,
                                                     remoteUncertainSeconds: 900, recognitionFailedChunks: 1)
                == "Transcription incomplete — speech recognition failed on 1 chunk")
        #expect(CaptureQualityNotice.completionTitle(anomalyCount: 0, problemChunkCount: 2, segmentCount: 40, recognitionFailedChunks: 2)
                == "Transcription incomplete — speech recognition failed on 2 chunks")
        #expect(CaptureQualityNotice.completionTitle(anomalyCount: 0, problemChunkCount: 1, segmentCount: 40, localStatus: "neverDelivered",
                                                     recognitionFailedChunks: 1) == "Transcription Complete — your microphone was not captured")
        // The body: the failed chunks, then the chunks with a problem OTHER than the failed recognition, counted apart —
        // never inferred from the two totals.
        #expect(CaptureQualityNotice.completionBody(fileName: "m.json", anomalyCount: 0, problemChunkCount: 2, segmentCount: 40,
                                                    recognitionFailedChunks: 2, otherProblemChunks: 0)
                == "m.json — speech recognition failed on 2 chunks; their audio is kept")
        #expect(CaptureQualityNotice.completionBody(fileName: "m.json", anomalyCount: 0, problemChunkCount: 3, segmentCount: 40,
                                                    recognitionFailedChunks: 1, otherProblemChunks: 2)
                == "m.json — speech recognition failed on 1 chunk; its audio is kept; 2 chunks had other processing problems")
        // Review: `asr_failed` and `archive_failed` on the SAME chunk — one problem chunk, one failed — still says the archive.
        #expect(CaptureQualityNotice.completionBody(fileName: "m.json", anomalyCount: 0, problemChunkCount: 1, segmentCount: 40,
                                                    recognitionFailedChunks: 1, otherProblemChunks: 1)
                == "m.json — speech recognition failed on 1 chunk; its audio is kept; 1 chunk had other processing problems")
        #expect(CaptureQualityNotice.completionBody(fileName: "m.json", anomalyCount: 0, problemChunkCount: 1, segmentCount: 0,
                                                    recognitionFailedChunks: 1, otherProblemChunks: 1)
                .hasSuffix("Check the transcription engine in Settings; 1 chunk had other processing problems"))
    }

    /// The chunks with a content-affecting problem other than `asr_failed`, whether or not the chunk also failed
    /// recognition (review: a count comparison lost an `archive_failed` beside an `asr_failed`).
    @Test func otherProblemChunkCountLeavesOutOnlyTheFailedRecognition() throws {
        let same = try writeTranscript(["metadata": ["processing_issues": [
            ["chunk": 0, "code": "asr_failed", "track": "remote"],
            ["chunk": 0, "code": "archive_failed"],
        ]], "segments": [] as [Any]])
        defer { try? FileManager.default.removeItem(at: same) }
        #expect(CaptureQualityNotice.otherProblemChunkCount(inTranscriptAt: same) == 1)
        let apart = try writeTranscript(["metadata": ["processing_issues": [
            ["chunk": 0, "code": "asr_failed", "track": "remote"],
            ["chunk": 1, "code": "vad_failed", "track": "local"],
            ["chunk": 2, "code": "stream_empty", "track": "local"],
        ]], "segments": [] as [Any]])
        defer { try? FileManager.default.removeItem(at: apart) }
        #expect(CaptureQualityNotice.otherProblemChunkCount(inTranscriptAt: apart) == 1)
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("absent-\(UUID().uuidString).json")
        #expect(CaptureQualityNotice.otherProblemChunkCount(inTranscriptAt: missing) == CaptureQualityNotice.unreadable)
    }

    @Test func recognitionFailedChunkCountReadsDistinctChunksWithAsrFailed() throws {
        let url = try writeTranscript(["metadata": ["processing_issues": [
            ["chunk": 0, "code": "asr_failed", "track": "remote"],
            ["chunk": 0, "code": "asr_failed", "track": "local"],
            ["chunk": 2, "code": "asr_failed", "track": "local"],
            ["chunk": 3, "code": "diarization_failed", "track": "remote"],
        ]], "segments": [] as [Any]])
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(CaptureQualityNotice.recognitionFailedChunkCount(inTranscriptAt: url) == 2)
        let clean = try writeTranscript(["metadata": [:] as [String: Any], "segments": [] as [Any]])
        defer { try? FileManager.default.removeItem(at: clean) }
        #expect(CaptureQualityNotice.recognitionFailedChunkCount(inTranscriptAt: clean) == 0)
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("absent-\(UUID().uuidString).json")
        #expect(CaptureQualityNotice.recognitionFailedChunkCount(inTranscriptAt: missing) == CaptureQualityNotice.unreadable)
    }

    @Test func problemChunkCountReadsDistinctChunksWithContentIssues() throws {
        let url = try writeTranscript(["metadata": ["processing_issues": [
            ["chunk": 0, "code": "asr_failed", "track": "remote"],
            ["chunk": 0, "code": "diarization_failed", "track": "local"],
            ["chunk": 3, "code": "stream_empty", "track": "remote"],
        ], "processing_problem_chunks": 1], "segments": [["start": 0, "end": 1, "text": "x", "speaker": "S"]]])
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(CaptureQualityNotice.problemChunkCount(inTranscriptAt: url) == 1)
        #expect(CaptureQualityNotice.segmentCount(inTranscriptAt: url) == 1)
    }

    /// P10/P11: flagged segments stay in the JSON but are hidden everywhere a person reads the
    /// transcript, so they are not "speech that was transcribed".
    @Test func segmentCountIgnoresFlaggedSegments() throws {
        let url = try writeTranscript(["metadata": [:] as [String: Any], "segments": [
            ["start": 0, "end": 1, "text": "noise", "speaker": "Unknown", "filtered": true],
            ["start": 1, "end": 2, "text": "bleed", "speaker": "Local Speaker 1", "echo": true],
        ]])
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(CaptureQualityNotice.segmentCount(inTranscriptAt: url) == 0)
    }

    /// Review round 1 item 8: the count comes from the issues themselves, never a stored summary key
    /// that could disagree with them (or be missing).
    @Test func problemChunkCountIsComputedFromTheIssues() throws {
        let url = try writeTranscript(["metadata": ["processing_issues": [
            ["chunk": 1, "code": "asr_failed", "track": "remote"],
            ["chunk": 4, "code": "stream_empty", "track": "local"],
        ], "processing_problem_chunks": 5], "segments": [] as [Any]])
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(CaptureQualityNotice.problemChunkCount(inTranscriptAt: url) == 1)
    }

    // MARK: - Echo cancellation that did not remove the echo (#361)

    @Test func echoNotRemovedIsSaidAboveTheEchoMarkedAndBelowProblems() {
        #expect(CaptureQualityNotice.completionTitle(anomalyCount: 0, problemChunkCount: 0, segmentCount: 40, echoLines: 80,
                                                     echoNotRemovedChunks: 1) == "Transcription Complete — echo not removed")
        #expect(CaptureQualityNotice.completionTitle(anomalyCount: 0, problemChunkCount: 1, segmentCount: 40,
                                                     echoNotRemovedChunks: 1) == "Transcription Complete — 1 chunk had processing problems")
        #expect(CaptureQualityNotice.completionTitle(anomalyCount: 0, problemChunkCount: 0, segmentCount: 40) == "Transcription Complete")
        let one = CaptureQualityNotice.completionBody(fileName: "m.json", anomalyCount: 0, problemChunkCount: 0, segmentCount: 40,
                                                      echoNotRemovedChunks: 1)
        #expect(one == "m.json — echo cancellation did not work on 1 part of the recording; echo may show")
        let two = CaptureQualityNotice.completionBody(fileName: "m.json", anomalyCount: 0, problemChunkCount: 0, segmentCount: 40,
                                                      echoNotRemovedChunks: 2)
        #expect(two.contains("did not work on 2 parts of the recording"))
    }

    @Test func aDamagedArchiveRecoveredInPartIsAProblemAndSaysWhatWasRead() throws {
        let url = try writeTranscript(["metadata": ["processing_issues": [
            ["chunk": 0, "code": "transcribed_from_archive"],
            ["chunk": 0, "code": "archive_truncated", "count": 23, "detail": "23.4 s of 60.0 s readable"],
        ]], "segments": [["start": 0, "end": 1, "text": "x", "speaker": "S"]]])
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(CaptureQualityNotice.problemChunkCount(inTranscriptAt: url) == 1, "content is missing")
        let details = CaptureQualityNotice.truncatedArchiveDetails(inTranscriptAt: url)
        #expect(details == ["23.4 s of 60.0 s readable"])
        let body = CaptureQualityNotice.completionBody(fileName: "a.json", anomalyCount: 0, problemChunkCount: 1, segmentCount: 1,
                                                       truncatedArchives: details)
        #expect(body.contains("1 part's audio was damaged: only 23.4 s of 60.0 s readable; the rest of it is missing"), "\(body)")
        #expect(CaptureQualityNotice.truncatedArchiveLine([]) == nil)
        #expect(CaptureQualityNotice.truncatedArchiveLine(["1.0 s of 2.0 s readable", "3.0 s readable"])
                == "2 parts' audio was damaged: only 1.0 s of 2.0 s readable, 3.0 s readable; the rest of them is missing")
    }

    @Test func echoNotRemovedCountsDistinctChunksThatFailedOrRemovedNothing() throws {
        let url = try writeTranscript(["metadata": ["processing_issues": [
            ["chunk": 0, "code": "echo_cancel_ineffective", "track": "local", "detail": "0.1 dB removed, delay 16128 samples"],
            ["chunk": 0, "code": "echo_cancel_reverted", "track": "local", "count": 3],
            ["chunk": 2, "code": "echo_cancel_failed", "track": "local", "detail": "nonFiniteOutput"],
            ["chunk": 3, "code": "echo_cancel_reverted", "track": "local", "count": 1],
        ]], "segments": [["start": 0, "end": 1, "text": "x", "speaker": "S"]]])
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(CaptureQualityNotice.echoNotRemovedChunkCount(inTranscriptAt: url) == 2)
        // Informational: neither is a processing problem.
        #expect(CaptureQualityNotice.problemChunkCount(inTranscriptAt: url) == 0)

        let none = try writeTranscript(["metadata": [:] as [String: Any], "segments": [] as [Any]])
        defer { try? FileManager.default.removeItem(at: none) }
        #expect(CaptureQualityNotice.echoNotRemovedChunkCount(inTranscriptAt: none) == 0)
        #expect(CaptureQualityNotice.echoNotRemovedChunkCount(inTranscriptAt: none.appendingPathExtension("missing"))
                == CaptureQualityNotice.unreadable)
    }

    // MARK: - The per-side verdict (final review R-I2)

    /// A side that delivered nothing — a crashed helper's undrained ring, a sub-5 s recording — carries no ring anomaly,
    /// yet the record's own per-side verdict says it was not captured: never a plain "Transcription Complete".
    @Test func aSideNeverDeliveredChangesTheTitleWithoutAnomalies() {
        #expect(CaptureQualityNotice.completionTitle(anomalyCount: 0, problemChunkCount: 0, segmentCount: 12,
                                                     remoteStatus: "neverDelivered", localStatus: "healthy")
                == "Transcription Complete — the other side was not captured")
        #expect(CaptureQualityNotice.completionBody(fileName: "m.json", anomalyCount: 0, problemChunkCount: 0, segmentCount: 12,
                                                    remoteStatus: "neverDelivered", localStatus: "healthy")
                == "m.json — remote audio not captured")
        #expect(CaptureQualityNotice.completionTitle(anomalyCount: 0, problemChunkCount: 0, segmentCount: 12,
                                                     remoteStatus: "healthy", localStatus: "neverDelivered")
                == "Transcription Complete — your microphone was not captured")
        #expect(CaptureQualityNotice.completionBody(fileName: "m.json", anomalyCount: 0, problemChunkCount: 0, segmentCount: 12,
                                                    remoteStatus: "healthy", localStatus: "neverDelivered")
                == "m.json — microphone not captured")
    }

    /// Precedence: an empty transcript still leads — "no speech" is the most misleading thing to leave out — and the
    /// body still names the side.
    @Test func noSpeechStillBeatsASideStatus() {
        #expect(CaptureQualityNotice.completionTitle(anomalyCount: 0, problemChunkCount: 0, segmentCount: 0,
                                                     remoteStatus: "neverDelivered", localStatus: nil)
                == "Transcription Complete — no speech was transcribed")
        #expect(CaptureQualityNotice.completionBody(fileName: "m.json", anomalyCount: 0, problemChunkCount: 0, segmentCount: 0,
                                                    remoteStatus: "neverDelivered", localStatus: nil)
                == "m.json — no speech was transcribed; remote audio not captured")
    }

    /// Precedence: a side not captured > a side partly captured > capture anomalies > processing problems; the body names
    /// every one.
    @Test func aSideStatusBeatsCaptureAnomalies() {
        #expect(CaptureQualityNotice.completionTitle(anomalyCount: 2, problemChunkCount: 1, segmentCount: 12,
                                                     remoteStatus: "healthy", localStatus: "compromised")
                == "Transcription Complete — capture compromised")
        #expect(CaptureQualityNotice.completionBody(fileName: "m.json", anomalyCount: 2, problemChunkCount: 1, segmentCount: 12,
                                                    remoteStatus: "healthy", localStatus: "compromised")
                == "m.json — microphone partly captured; 2 capture anomalies recorded; audio may be affected; 1 chunk had processing problems")
        #expect(CaptureQualityNotice.completionTitle(anomalyCount: 2, problemChunkCount: 0, segmentCount: 12,
                                                     remoteStatus: "compromised", localStatus: "neverDelivered")
                == "Transcription Complete — your microphone was not captured", "not captured beats partly captured")
    }

    /// `idle` (nothing played on this Mac) and `healthy` are not problems — and an absent status invents nothing.
    @Test func idleAndHealthySidesSayNothing() {
        for (remote, local) in [("idle", "healthy"), ("healthy", "healthy"), (nil, nil), ("idle", nil)] as [(String?, String?)] {
            #expect(CaptureQualityNotice.completionTitle(anomalyCount: 0, problemChunkCount: 0, segmentCount: 3,
                                                         remoteStatus: remote, localStatus: local) == "Transcription Complete")
            #expect(CaptureQualityNotice.completionBody(fileName: "m.json", anomalyCount: 0, problemChunkCount: 0, segmentCount: 3,
                                                        remoteStatus: remote, localStatus: local) == "m.json")
        }
    }

    /// The fact the summary banner uses, read back off the artifact: `capture_provenance.<side>_coverage.status`.
    @Test func readsSideStatusesFromProvenance() throws {
        let url = try writeTranscript([
            "metadata": ["capture_provenance": [
                "quality_anomaly_count": 0,
                "remote_coverage": ["status": "neverDelivered", "expected_seconds": 42.0, "delivered_seconds": 0.0],
                "local_coverage": ["status": "healthy", "expected_seconds": 42.0, "delivered_seconds": 42.0],
            ]],
            "segments": [["start": 0, "end": 1, "text": "x", "speaker": "S"]],
        ])
        defer { try? FileManager.default.removeItem(at: url) }
        let statuses = try #require(CaptureQualityNotice.sideStatuses(inTranscriptAt: url))
        #expect(statuses.remote == "neverDelivered" && statuses.local == "healthy")

        // Absent: nil each — never an invented alarm. Unreadable: nil — the caller says it could not check.
        let bare = try writeTranscript(["metadata": ["capture_provenance": ["quality_anomaly_count": 0]], "segments": [] as [Any]])
        defer { try? FileManager.default.removeItem(at: bare) }
        let none = try #require(CaptureQualityNotice.sideStatuses(inTranscriptAt: bare))
        #expect(none.remote == nil && none.local == nil)
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("does-not-exist-\(UUID().uuidString).json")
        #expect(CaptureQualityNotice.sideStatuses(inTranscriptAt: missing) == nil)
    }
}
