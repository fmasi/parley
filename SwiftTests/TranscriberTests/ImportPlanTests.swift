import Foundation
import Testing
@testable import TranscriberCore

/// "Transcribe a File…" (import): the pure decisions — which mode, which name, which folder, when it is allowed.
@Suite struct ImportPlanTests {
    private let root = URL(fileURLWithPath: "/tmp/rec", isDirectory: true)
    /// 2026-03-04 09:08:07 local time.
    private let now: Date = {
        var c = DateComponents(); c.year = 2026; c.month = 3; c.day = 4; c.hour = 9; c.minute = 8; c.second = 7
        return Calendar.current.date(from: c)!
    }()

    // MARK: Mode

    @Test func anOrdinaryFileIsOneStream() {
        #expect(ImportMode.decide(fileName: "team sync.mp4", channelCount: 2, isAAC: true) == .singleStream)
        #expect(ImportMode.decide(fileName: "memo.wav", channelCount: 1, isAAC: false) == .singleStream)
        #expect(ImportMode.decide(fileName: "podcast.m4a", channelCount: 2, isAAC: true) == .singleStream,
                "a stereo file is never guessed into two sides by its channels alone")
    }

    @Test func onlyAStereoAACNamedLikeAParleyArchiveIsSplit() {
        #expect(ImportMode.decide(fileName: "101500-standup.m4a", channelCount: 2, isAAC: true) == .parleyArchive)
        #expect(ImportMode.decide(fileName: "101500.m4a", channelCount: 2, isAAC: true) == .parleyArchive)
        #expect(ImportMode.decide(fileName: "101500-standup.M4A", channelCount: 2, isAAC: true) == .parleyArchive)
        #expect(ImportMode.decide(fileName: "101500-standup.m4a", channelCount: 1, isAAC: true) == .singleStream, "mono")
        #expect(ImportMode.decide(fileName: "101500-standup.m4a", channelCount: 2, isAAC: false) == .singleStream, "ALAC")
        #expect(ImportMode.decide(fileName: "101500-standup.m4a", channelCount: nil, isAAC: true) == .singleStream)
        #expect(ImportMode.decide(fileName: "101500-standup.mp4", channelCount: 2, isAAC: true) == .singleStream)
        #expect(ImportMode.decide(fileName: "1015-standup.m4a", channelCount: 2, isAAC: true) == .singleStream)
    }

    // MARK: Name

    @Test func theRecordingIsNamedAfterTheFile() {
        #expect(ImportPlan.recordingName(fileName: "team sync.mp4", mode: .singleStream) == "team sync")
        #expect(ImportPlan.recordingName(fileName: "10:30 call.wav", mode: .singleStream) == "1030 call")
        #expect(ImportPlan.recordingName(fileName: "a.b.mp3", mode: .singleStream) == "a.b")
    }

    @Test func aTrailingNumberNeverReadsAsASegment() {
        let name = ImportPlan.recordingName(fileName: "Interview-2.mp3", mode: .singleStream)
        #expect(name == "Interview 2")
        let plan = ImportPlan.make(source: URL(fileURLWithPath: "/x/Interview-2.mp3"), recordingRoot: root, now: now,
                                   mode: .singleStream, existingNames: [])
        #expect(stripSegmentSuffix(plan.baseName) == plan.baseName)
    }

    @Test func aParleyArchiveLosesItsOwnTimeAndChunkSuffix() {
        #expect(ImportPlan.recordingName(fileName: "101500-standup-3.m4a", mode: .parleyArchive) == "standup")
        #expect(ImportPlan.recordingName(fileName: "101500-standup.m4a", mode: .parleyArchive) == "standup")
        #expect(ImportPlan.recordingName(fileName: "101500.m4a", mode: .parleyArchive) == "")
    }

    // MARK: Plan

    @Test func theImportGoesInTodaysDayFolderAtTheImportTime() {
        let plan = ImportPlan.make(source: URL(fileURLWithPath: "/Users/x/Movies/team sync.mp4"), recordingRoot: root,
                                   now: now, mode: .singleStream, existingNames: [])
        #expect(plan.dayFolder.lastPathComponent == "2026-03-04")
        #expect(plan.dayFolder.deletingLastPathComponent().path == root.path)
        #expect(plan.baseName == "090807-team sync")
        #expect(plan.transcript.lastPathComponent == "090807-team sync.json")
        #expect(plan.archive.lastPathComponent == "090807-team sync.m4a")
        #expect(plan.systemWAV.lastPathComponent == "090807-team sync.wav")
        #expect(plan.micWAV.lastPathComponent == "090807-team sync_mic.wav")
        #expect(StorageManager.isArchiveName(plan.archive.lastPathComponent), "the archive is a Parley archive by name")
    }

    @Test func aNameThatLeavesNothingIsImported() {
        let plan = ImportPlan.make(source: URL(fileURLWithPath: "/x/   .wav"), recordingRoot: root, now: now,
                                   mode: .singleStream, existingNames: [])
        #expect(plan.baseName == "090807-" + "Imported")
        let archive = ImportPlan.make(source: URL(fileURLWithPath: "/x/101500.m4a"), recordingRoot: root, now: now,
                                      mode: .parleyArchive, existingNames: [])
        #expect(archive.baseName == "090807-" + "Imported")
    }

    @Test func aTakenNameGetsANumber() {
        let source = URL(fileURLWithPath: "/x/call.mp3")
        let first = ImportPlan.make(source: source, recordingRoot: root, now: now, mode: .singleStream,
                                    existingNames: ["090807-call.json", "090807-call.m4a"])
        #expect(first.baseName == "090807-call 2")
        let second = ImportPlan.make(source: source, recordingRoot: root, now: now, mode: .singleStream,
                                     existingNames: ["090807-call_mic.wav", "090807-call 2.json"])
        #expect(second.baseName == "090807-call 3")
        #expect(stripSegmentSuffix(second.baseName) == second.baseName)
    }

    @Test func whatTakesAName() {
        #expect(ImportPlan.isTaken("090807-call", in: ["090807-call-summary.md"]))
        #expect(ImportPlan.isTaken("090807-call", in: ["090807-call-2.m4a"]))
        #expect(ImportPlan.isTaken("090807-call", in: ["090807-call"]))
        #expect(!ImportPlan.isTaken("090807-call", in: ["090807-call 2.json", "090807-callback.json", "090806-call.json"]))
        #expect(!ImportPlan.isTaken("090807-call", in: []))
    }

    @Test func aLongNameFitsTheFileSystem() {
        let long = String(repeating: "é", count: 300) + ".wav"
        let plan = ImportPlan.make(source: URL(fileURLWithPath: "/x/" + long), recordingRoot: root, now: now,
                                   mode: .singleStream, existingNames: [])
        #expect(plan.baseName.utf8.count <= maxSessionIdBytes - 4)
        #expect(plan.baseName.hasPrefix("090807-é"))
    }

    // MARK: Availability

    @Test func onlyIdleCanImport() {
        #expect(ImportAvailability.blockedReason(isRecording: false, isTranscribing: false, startInFlight: false, recoveryRunning: false) == nil)
        #expect(ImportAvailability.blockedReason(isRecording: true, isTranscribing: false, startInFlight: false, recoveryRunning: false) == "Not while recording")
        #expect(ImportAvailability.blockedReason(isRecording: false, isTranscribing: false, startInFlight: true, recoveryRunning: false) == "Not while recording")
        #expect(ImportAvailability.blockedReason(isRecording: false, isTranscribing: true, startInFlight: false, recoveryRunning: false)?
            .contains("transcription") == true)
        #expect(ImportAvailability.blockedReason(isRecording: false, isTranscribing: false, startInFlight: false, recoveryRunning: true)?
            .contains("recovered") == true)
    }

    @Test func everyRefusalNamesTheFile() {
        for error in [ImportError.notFound("a.mov"), .noAudioTrack("a.mov"), .emptyAudio("a.mov"), .unreadable("a.mov", reason: "x")] {
            #expect(error.localizedDescription.contains("a.mov"))
        }
        #expect(ImportError.noAudioTrack("a.mov").localizedDescription.contains("no audio track"))
        #expect(ImportError.busy("Not while recording").localizedDescription.hasSuffix("not while recording."))
    }
}
