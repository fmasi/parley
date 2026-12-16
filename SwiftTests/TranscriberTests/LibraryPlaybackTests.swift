import Foundation
import Testing
@testable import TranscriberCore

/// Playing a meeting from a line (#152, spec §4.5): never while Parley records (the tap would record it), only audio
/// that is on disk, from the chunk the line falls in and on into the next ones.
@Suite struct LibraryPlaybackTests {
    private typealias P = LibraryPlayback

    private func timeline(_ paths: [String], durations: [Double]? = nil, offsets: [Double]? = nil) -> LibraryPlaybackTimeline {
        var metadata: [String: Any] = ["audio_paths": paths]
        if let durations { metadata["chunk_durations"] = durations }
        if let offsets { metadata["chunk_offsets"] = offsets }
        return LibraryPlaybackTimeline(metadata: metadata)
    }

    // MARK: - May it play?

    @Test func nothingPlaysWhileParleyRecordsOrTranscribes() {
        #expect(P.decision(isIdle: false, audio: .available) == .disabled(LibraryWindowText.playOffWhileRecording))
        #expect(P.decision(isIdle: true, audio: .available) == .allowed)
    }

    @Test func audioThatIsNotOnDiskIsNotOffered() {
        let gone: [RecordingAudioAvailability.Status] = [.removedByStorageLimit(all: true), .missing(all: true), .notListed]
        for status in gone {
            #expect(P.decision(isIdle: true, audio: RecordingAudioAvailability(status: status, redetectable: [])) == .disabled(LibraryWindowText.noAudio))
        }
        let part: [RecordingAudioAvailability.Status] = [.removedByStorageLimit(all: false), .missing(all: false)]
        for status in part {
            #expect(P.decision(isIdle: true, audio: RecordingAudioAvailability(status: status, redetectable: [])) == .allowed,
                    "part of it plays; a line without audio says so when clicked")
        }
    }

    // MARK: - What plays

    @Test func aLinePlaysFromItsChunkAndOnIntoTheNext() {
        let line = timeline(["/r/a-1.m4a", "/r/a-2.m4a", "/r/a-3.m4a"], durations: [600, 600, 300])
        let plan = P.plan(from: 700, timeline: line, durations: [600, 600, 300], fileExists: { _ in true })
        #expect(plan == [P.Item(url: URL(fileURLWithPath: "/r/a-2.m4a"), from: 100),
                         P.Item(url: URL(fileURLWithPath: "/r/a-3.m4a"), from: 0)])
    }

    @Test func theTimelinesGapsAreFollowed() {
        // A relaunch left a gap: chunk 2 starts at 1000 s, not at 600 s.
        let line = timeline(["/r/a-1.m4a", "/r/a-2.m4a"], durations: [600, 600], offsets: [0, 1_000])
        #expect(P.plan(from: 1_100, timeline: line, durations: [600, 600], fileExists: { _ in true })
                == [P.Item(url: URL(fileURLWithPath: "/r/a-2.m4a"), from: 100)])
        #expect(P.plan(from: 800, timeline: line, durations: [600, 600], fileExists: { _ in true }) == nil, "inside the gap: no audio")
    }

    @Test func itStopsBeforeAChunkThatIsNotThere() {
        let line = timeline(["/r/a-1.m4a", "/r/a-2.m4a", "/r/a-3.m4a"])
        #expect(P.plan(from: 10, timeline: line, durations: [600, 600, 600], fileExists: { $0 != "/r/a-2.m4a" })
                == [P.Item(url: URL(fileURLWithPath: "/r/a-1.m4a"), from: 10)])
        #expect(P.plan(from: 10, timeline: line, durations: [600, nil, 600], fileExists: { _ in true })
                == [P.Item(url: URL(fileURLWithPath: "/r/a-1.m4a"), from: 10)], "an unknown length: nothing after it can be placed")
        #expect(P.plan(from: 700, timeline: line, durations: [600, 600, 600], fileExists: { $0 != "/r/a-2.m4a" }) == nil)
    }

    @Test func nothingIsPlannedWithoutPlaceableAudio() {
        #expect(P.plan(from: 0, timeline: timeline([]), durations: [], fileExists: { _ in true }) == nil)
        #expect(P.plan(from: 5_000, timeline: timeline(["/r/a-1.m4a"]), durations: [600], fileExists: { _ in true }) == nil,
                "past the end")
        #expect(P.plan(from: 10, timeline: timeline(["/r/a.wav", "/r/a_mic.wav"]), durations: [], fileExists: { _ in true }) == nil,
                "an old two-file recording keeps each side apart: not played from a line")
    }

    @Test func aNegativeOrUnfiniteStartPlaysFromTheTop() {
        let line = timeline(["/r/a-1.m4a"])
        #expect(P.plan(from: -4, timeline: line, durations: [600], fileExists: { _ in true })
                == [P.Item(url: URL(fileURLWithPath: "/r/a-1.m4a"), from: 0)])
        #expect(P.plan(from: .nan, timeline: line, durations: [600], fileExists: { _ in true })
                == [P.Item(url: URL(fileURLWithPath: "/r/a-1.m4a"), from: 0)])
    }

    @Test func theTimelineIsReadFromTheTranscriptsMetadata() {
        let line = timeline(["/r/a-1.m4a"], durations: [600], offsets: [0])
        #expect(line.audioPaths == ["/r/a-1.m4a"])
        #expect(line.cachedDurations == [600])
        #expect(line.chunkOffsets == [0])
        #expect(LibraryPlaybackTimeline(metadata: nil).audioPaths.isEmpty)
        #expect(LibraryPlaybackTimeline(metadata: ["audio_paths": 3]).audioPaths.isEmpty)
    }

    @Test func anOldTwoFileRecordingSaysItsFormatIsNotPlayableNotThatItsAudioIsGone() {
        let legacy = LibraryPlaybackTimeline(metadata: ["audio_paths": ["/lib/2026-12-16/140000.wav", "/lib/2026-12-16/140000_mic.wav"]])
        guard case .legacyDualStream = legacy.layout else {
            Issue.record("expected the legacy layout, got \(legacy.layout)")
            return
        }
        #expect(LibraryPlayback.decision(isIdle: true, audio: .available, timeline: legacy)
                == .disabled(LibraryWindowText.playUnsupportedFormat))
        let chunked = LibraryPlaybackTimeline(metadata: ["audio_paths": ["/lib/2026-12-16/140000.m4a"]])
        #expect(LibraryPlayback.decision(isIdle: true, audio: .available, timeline: chunked) == .allowed)
        #expect(LibraryPlayback.decision(isIdle: false, audio: .available, timeline: legacy)
                == .disabled(LibraryWindowText.playOffWhileRecording), "not idle says so first")
    }
}
