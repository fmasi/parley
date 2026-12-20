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
        #expect(ImportMode.decide(fileName: "101500-standup.m4a", channelCount: 2, isAAC: true, audioTrackCount: 2) == .singleStream,
                "an archive has one track: a second one is mixed in, never dropped")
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

    @Test func noNameEverEndsAsASegmentSuffix() {
        // Each of these left a base `HHmmss-…` that `stripSegmentSuffix` cut (review item 8). One space, never two (gotcha 121).
        for (file, mode, expected) in [("2024.wav", ImportMode.singleStream, "Imported 2024"), ("001.WAV", .singleStream, "Imported 001"),
                                       ("Interview-2 .wav", .singleStream, "Interview 2"), ("101500-2.m4a", .parleyArchive, ""),
                                       ("101500-call-2-3.m4a", .parleyArchive, "call 2"), ("x-12 -3.wav", .singleStream, "x-12 3")] {
            #expect(ImportPlan.recordingName(fileName: file, mode: mode) == expected, "\(file)")
            let plan = ImportPlan.make(source: URL(fileURLWithPath: "/x/" + file), recordingRoot: root, now: now, mode: mode, existingNames: [])
            #expect(stripSegmentSuffix(plan.baseName) == plan.baseName, "\(file) → \(plan.baseName)")
        }
        // Fitting a long name cuts it and adds `-<8 hex digits>`: never back to a `-<digits>` end. This name's hash is
        // all digits (56600981).
        let long = String(repeating: "a", count: 200) + "6.wav"
        let plan = ImportPlan.make(source: URL(fileURLWithPath: "/x/" + long), recordingRoot: root, now: now, mode: .singleStream,
                                   existingNames: [])
        #expect(stripSegmentSuffix(plan.baseName) == plan.baseName)
        #expect(plan.baseName.utf8.count <= maxSessionIdBytes - 4)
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
        #expect(ImportAvailability.blockedReason(isRecording: false, isTranscribing: false, startInFlight: false, recoveryRunning: false,
                                                 namingRecording: true) == "Not while a recording is being named")
    }

    @Test func onlyWhatTheDiskAndAWAVHoldIsImported() {
        // Three hours: an import is one run through the pipeline, its memory growing with the file.
        #expect(ImportLimits.maxImportHours == 3)
        #expect(ImportLimits.maxSeconds(streamRate: 48_000) == 3 * 3600)
        #expect(ImportLimits.refusal(fileName: "a.mov", seconds: 3 * 3600, mode: .singleStream, sourceRate: nil, freeBytes: .max) == nil)
        #expect(ImportLimits.refusal(fileName: "a.mov", seconds: 3.5 * 3600, mode: .singleStream, sourceRate: nil, freeBytes: .max)
                == .tooLong("a.mov", hours: 3.5))
        // A WAV at a rate that holds less than three hours is the lower limit (a 384 kHz archive: 1.55 h).
        #expect(abs(ImportLimits.maxSeconds(streamRate: 384_000) / 3600 - 1.554) < 0.01)
        #expect(ImportLimits.refusal(fileName: "a.mov", seconds: 3600, mode: .singleStream, sourceRate: 44_100, freeBytes: .max) == nil)
        #expect(ImportLimits.refusal(fileName: "a.mov", seconds: 13 * 3600, mode: .singleStream, sourceRate: nil, freeBytes: .max)
                == .tooLong("a.mov", hours: 13))
        // An archive's streams are written at its own rate: at 384 kHz two hours do not fit, written at 48 kHz they do.
        #expect(ImportLimits.refusal(fileName: "101500.m4a", seconds: 2 * 3600, mode: .parleyArchive, sourceRate: 384_000, freeBytes: .max)
                == .tooLong("101500.m4a", hours: 2))
        #expect(ImportLimits.refusal(fileName: "101500.m4a", seconds: 2 * 3600, mode: .singleStream, sourceRate: 384_000, freeBytes: .max) == nil)
        // One hour: 345.6 MB of WAV, 115.2 MB of archive at most, 200 MB headroom.
        #expect(ImportLimits.bytesNeeded(seconds: 3600, streamRate: 48_000, streams: 1) == 345_600_000 + 115_200_000 + 200_000_000)
        #expect(ImportLimits.bytesNeeded(seconds: 3600, streamRate: 48_000, streams: 2) == 2 * 345_600_000 + 115_200_000 + 200_000_000)
        #expect(ImportLimits.refusal(fileName: "a.mov", seconds: 3600, mode: .singleStream, sourceRate: nil, freeBytes: 660_799_999)
                == .notEnoughSpace("a.mov", neededMB: 660, freeMB: 660))
        #expect(ImportLimits.refusal(fileName: "a.mov", seconds: 3600, mode: .singleStream, sourceRate: nil, freeBytes: 660_800_000) == nil)
        #expect(ImportLimits.refusal(fileName: "a.mov", seconds: 3600, mode: .parleyArchive, sourceRate: 48_000, freeBytes: 660_800_000) != nil)
        // Unknown length or free space: the write's own checks stand.
        #expect(ImportLimits.refusal(fileName: "a.mov", seconds: nil, mode: .singleStream, sourceRate: nil, freeBytes: 0) == nil)
        #expect(ImportLimits.refusal(fileName: "a.mov", seconds: 3600, mode: .singleStream, sourceRate: nil, freeBytes: nil) == nil)
    }

    @Test func everyRefusalNamesTheFile() {
        #expect(ImportError.tooLong("a.mov", hours: 13).localizedDescription.contains("13.0 hours long"))
        #expect(ImportError.tooLong("a.mov", hours: 13).localizedDescription.contains("up to 3 hours"))
        #expect(ImportError.tooLong("a.mov", hours: nil).localizedDescription.contains("up to 3 hours"))
        #expect(ImportError.notEnoughSpace("a.mov", neededMB: 660, freeMB: 12).localizedDescription.contains("Only 12 MB free"))
        for error in [ImportError.notFound("a.mov"), .noAudioTrack("a.mov"), .emptyAudio("a.mov"), .unreadable("a.mov", reason: "x"),
                      .tooLong("a.mov", hours: nil), .writeFailed("a.mov"), .notAnswering("a.mov"),
                      .notEnoughSpace("a.mov", neededMB: 1, freeMB: 0)] {
            #expect(error.localizedDescription.contains("a.mov"))
        }
        #expect(ImportError.noAudioTrack("a.mov").localizedDescription.contains("no audio track"))
        #expect(ImportError.busy("Not while recording").localizedDescription.hasSuffix("not while recording."))
    }
}
