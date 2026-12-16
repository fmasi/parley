import Testing
import Foundation
@testable import TranscriberCore

/// The completion notice's facts read from an already parsed transcript (#152), so the library reads a file once: each
/// JSON reader answers what its file reader answers for the same document, and the one quality line a meeting's header
/// shows is the notice body's own wording, said only when the body has something to say. Synthetic documents only.
@Suite struct CaptureQualityNoticeJSONTests {

    private func segments(_ count: Int, flagged: Int = 0) -> [[String: Any]] {
        (0..<count).map { ["start": Double($0), "end": Double($0) + 1, "speaker": "A", "text": "w\($0)"] }
            + (0..<flagged).map { ["start": 100.0 + Double($0), "end": 101.0 + Double($0), "speaker": "A", "text": "f", "echo": true] }
    }

    private var documents: [[String: Any]] {
        [
            ["metadata": [:], "segments": segments(2)],
            ["segments": segments(0)],
            ["metadata": ["capture_provenance": ["quality_anomaly_count": 3]], "segments": segments(1, flagged: 2)],
            ["metadata": ["processing_issues": [["chunk": 0, "code": "asr_failed", "track": "local"],
                                                ["chunk": 1, "code": "asr_failed", "track": "remote"],
                                                ["chunk": 1, "code": "archive_failed"],
                                                ["chunk": 2, "code": "echo_cancel_ineffective", "track": "local"]]],
             "segments": segments(1)],
            ["metadata": ["capture_provenance": [
                "remote_coverage": ["status": "healthy", "exact_zero_unproven_seconds": 400.0, "exact_zero_seconds": 400.0,
                                    "expected_seconds": 600.0, "delivered_seconds": 600.0, "exact_zero_seconds_is_lower_bound": true],
                "local_coverage": ["status": "neverDelivered"]]],
             "segments": segments(1)],
            ["metadata": ["echo_clusters": [["label": "Local Speaker 2", "verdict": "echo", "track": "local", "segments": 4,
                                             "matched_segments": 3, "seconds": 10.0, "matched_seconds": 8.0]],
                          "echo_segments_flagged": 3],
             "segments": segments(2, flagged: 3)],
            ["metadata": "not a dictionary", "segments": segments(1)],
            ["metadata": [:]],
        ]
    }

    @Test func eachJSONReaderAnswersWhatItsFileReaderAnswers() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("quality-json-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        for (index, document) in documents.enumerated() {
            try JSONSerialization.data(withJSONObject: document).write(to: url)
            #expect(CaptureQualityNotice.anomalyCount(json: document) == CaptureQualityNotice.anomalyCount(inTranscriptAt: url), "\(index)")
            #expect(CaptureQualityNotice.problemChunkCount(json: document) == CaptureQualityNotice.problemChunkCount(inTranscriptAt: url), "\(index)")
            #expect(CaptureQualityNotice.segmentCount(json: document) == CaptureQualityNotice.segmentCount(inTranscriptAt: url), "\(index)")
            #expect(CaptureQualityNotice.echoNotRemovedChunkCount(json: document)
                    == CaptureQualityNotice.echoNotRemovedChunkCount(inTranscriptAt: url), "\(index)")
            #expect(CaptureQualityNotice.recognitionFailedChunkCount(json: document)
                    == CaptureQualityNotice.recognitionFailedChunkCount(inTranscriptAt: url), "\(index)")
            #expect(CaptureQualityNotice.otherProblemChunkCount(json: document)
                    == CaptureQualityNotice.otherProblemChunkCount(inTranscriptAt: url), "\(index)")
            let fromFile = try #require(CaptureQualityNotice.sideStatuses(inTranscriptAt: url))
            let fromJSON = CaptureQualityNotice.sideStatuses(json: document)
            #expect(fromJSON.remote == fromFile.remote && fromJSON.local == fromFile.local, "\(index)")
            #expect(fromJSON.remoteUncertainSeconds == fromFile.remoteUncertainSeconds, "\(index)")
            #expect(fromJSON.remoteUncertainIsLowerBound == fromFile.remoteUncertainIsLowerBound, "\(index)")
        }
    }

    /// The notice's facts, gathered from one parse, are the ones the completion notice is built from: the title and
    /// body the coordinator would post for the same file.
    @Test func theFactsBuildTheSameTitleAndBodyAsTheFileReaders() throws {
        for document in documents {
            let facts = CaptureQualityNotice.Facts(json: document)
            let echoLines = EchoNotice.Findings(json: document).completionLines
            #expect(facts.echoLines == echoLines)
            let title = CaptureQualityNotice.completionTitle(
                anomalyCount: CaptureQualityNotice.anomalyCount(json: document),
                problemChunkCount: CaptureQualityNotice.problemChunkCount(json: document),
                segmentCount: CaptureQualityNotice.segmentCount(json: document),
                remoteStatus: CaptureQualityNotice.sideStatuses(json: document).remote,
                localStatus: CaptureQualityNotice.sideStatuses(json: document).local, echoLines: echoLines,
                remoteUncertainSeconds: CaptureQualityNotice.sideStatuses(json: document).remoteUncertainSeconds,
                echoNotRemovedChunks: CaptureQualityNotice.echoNotRemovedChunkCount(json: document),
                recognitionFailedChunks: CaptureQualityNotice.recognitionFailedChunkCount(json: document))
            #expect(facts.title == title)
            let sides = CaptureQualityNotice.sideStatuses(json: document)
            let body = CaptureQualityNotice.completionBody(
                fileName: "m.json", anomalyCount: CaptureQualityNotice.anomalyCount(json: document),
                problemChunkCount: CaptureQualityNotice.problemChunkCount(json: document),
                segmentCount: CaptureQualityNotice.segmentCount(json: document), remoteStatus: sides.remote, localStatus: sides.local,
                echoLines: echoLines, removedRecordings: 2, remoteUncertainSeconds: sides.remoteUncertainSeconds,
                remoteUncertainIsLowerBound: sides.remoteUncertainIsLowerBound,
                echoNotRemovedChunks: CaptureQualityNotice.echoNotRemovedChunkCount(json: document),
                recognitionFailedChunks: CaptureQualityNotice.recognitionFailedChunkCount(json: document),
                otherProblemChunks: CaptureQualityNotice.otherProblemChunkCount(json: document))
            #expect(facts.body(fileName: "m.json", removedRecordings: 2) == body)
        }
    }

    private let oneLine: [[String: Any]] = [["start": 0.0, "end": 1.0, "text": "a"]]

    @Test func aCleanRecordHasNoQualityLine() {
        #expect(CaptureQualityNotice.qualityLine(json: ["metadata": ["capture_provenance": ["quality_anomaly_count": 0]],
                                                        "segments": segments(2)]) == nil)
        #expect(CaptureQualityNotice.qualityLine(json: ["metadata": ["capture_provenance": [
            "remote_coverage": ["status": "healthy"], "local_coverage": ["status": "idle"]]], "segments": segments(1)]) == nil)
    }

    /// A transcript with no capture record — an older build's, or the CLI's — is not a clean one: nil would read as clean.
    /// Said in the header only; the completion notice, posted for the app's own recordings, is unchanged.
    @Test func aRecordWithoutACaptureRecordSaysSo() {
        for metadata: [String: Any] in [[:], ["capture_provenance": "yes"], ["capture": ["remote": ["status": "healthy"]]]] {
            let document: [String: Any] = ["metadata": metadata, "segments": segments(2)]
            #expect(CaptureQualityNotice.qualityLine(json: document) == "Capture quality not recorded")
            #expect(CaptureQualityNotice.Facts(json: document).title == "Transcription Complete")
        }
        #expect(CaptureQualityNotice.qualityLine(json: ["segments": segments(2)]) == "Capture quality not recorded")
        #expect(CaptureQualityNotice.qualityLine(json: ["segments": [[String: Any]]()])
                == "No speech was transcribed; capture quality not recorded")
    }

    /// One line, the body's own words without the file name, starting with a capital: the header of a meeting. The
    /// documents are built here, not passed as arguments: `[String: Any]` is not Sendable.
    @Test func aRecordWithAProblemSaysItInOneLine() {
        let provenance: [String: Any] = ["quality_anomaly_count": 0]
        let cases: [([String: Any], String)] = [
            (["metadata": ["capture_provenance": provenance], "segments": [[String: Any]]()], "No speech was transcribed"),
            (["metadata": ["capture_provenance": ["quality_anomaly_count": 1]], "segments": oneLine],
             "1 capture anomaly recorded; audio may be affected"),
            (["metadata": ["capture_provenance": ["remote_coverage": ["status": "neverDelivered"]]], "segments": oneLine],
             "Remote audio not captured"),
            (["metadata": ["capture_provenance": provenance,
                           "processing_issues": [["chunk": 3, "code": "asr_failed", "track": "local"]]], "segments": oneLine],
             "Speech recognition failed on 1 chunk; its audio is kept"),
            (["metadata": [:]], "Parley couldn't re-read the transcript to check it"),
            (["metadata": ["capture_provenance": provenance]], "Parley couldn't re-read the transcript to check it"),
        ]
        for (document, expected) in cases {
            #expect(CaptureQualityNotice.qualityLine(json: document) == expected)
        }
    }

    /// Echo that was found and marked is said too: the notice body says it, and a reader of the meeting should know why
    /// some of its lines are hidden.
    @Test func markedEchoIsSaid() throws {
        let document: [String: Any] = documents[5]
        let line = try #require(CaptureQualityNotice.qualityLine(json: document))
        #expect(line.hasPrefix("It looks like part of the other side's voice came through your microphone"))
    }

    /// The file readers keep their contract: a file that cannot be read is `unreadable`, never a clean 0.
    @Test func theFileReadersStillSayUnreadable() {
        let missing = URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString).json")
        #expect(CaptureQualityNotice.anomalyCount(inTranscriptAt: missing) == CaptureQualityNotice.unreadable)
        #expect(CaptureQualityNotice.problemChunkCount(inTranscriptAt: missing) == CaptureQualityNotice.unreadable)
        #expect(CaptureQualityNotice.segmentCount(inTranscriptAt: missing) == CaptureQualityNotice.unreadable)
        #expect(CaptureQualityNotice.echoNotRemovedChunkCount(inTranscriptAt: missing) == CaptureQualityNotice.unreadable)
        #expect(CaptureQualityNotice.recognitionFailedChunkCount(inTranscriptAt: missing) == CaptureQualityNotice.unreadable)
        #expect(CaptureQualityNotice.otherProblemChunkCount(inTranscriptAt: missing) == CaptureQualityNotice.unreadable)
        #expect(CaptureQualityNotice.sideStatuses(inTranscriptAt: missing) == nil)
    }
}
