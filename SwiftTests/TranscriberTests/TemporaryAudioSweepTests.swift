import Foundation
import Testing
@testable import TranscriberCore

/// The launch sweep of decoded audio a crashed run left in the temp folder (perf/safety-gates): FluidAudio's streaming
/// copies and Parley's own split / echo-cancel scratch WAVs, up to ~0.7 GB per two-hour call. Exact names only, the
/// temp folder only, only what is older than this process.
@Suite struct TemporaryAudioSweepTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private var before: Date { start.addingTimeInterval(-3600) }
    private var after: Date { start.addingTimeInterval(60) }
    private let uuid = "0E0B1C5A-6A5B-4F43-9B0F-2D0F3A8C9E11"

    private func entry(_ name: String, dir: Bool = false, link: Bool = false, modified: Date?) -> TemporaryAudioSweep.Entry {
        .init(name: name, isDirectory: dir, isSymlink: link, modified: modified)
    }

    // MARK: Names

    @Test func theNamesParleyAndFluidAudioMake() {
        #expect(TemporaryAudioSweep.isOwned(name: "fluidaudio-streaming-\(uuid).raw", isDirectory: false))
        #expect(TemporaryAudioSweep.isOwned(name: "120000-standup-chunk-001_split_mic.wav", isDirectory: false))
        #expect(TemporaryAudioSweep.isOwned(name: "x_split_system.wav", isDirectory: false))
        #expect(TemporaryAudioSweep.isOwned(name: "parley-mic-aec-\(uuid).wav", isDirectory: false))
        #expect(TemporaryAudioSweep.isOwned(name: "parley-mic-aec-3-\(uuid).wav", isDirectory: false))
        #expect(TemporaryAudioSweep.isOwned(name: "parley-archive-\(uuid)", isDirectory: true))
    }

    @Test func nothingElseIsOwned() {
        for name in ["fluidaudio-streaming-notauuid.raw", "fluidaudio-streaming-\(uuid).wav", "fluidaudio-streaming-\(uuid).raw.bak",
                     "_split_mic.wav", "split_mic.wav", "a_split_mic.wav.tmp", "a_split_mic.m4a",
                     "parley-mic-aec-\(uuid).m4a", "parley-archive-notauuid", "notes.wav", "Parley.log", ".DS_Store",
                     "speaker-preview-\(uuid).wav", "../fluidaudio-streaming-\(uuid).raw", "x/fluidaudio-streaming-\(uuid).raw"] {
            #expect(!TemporaryAudioSweep.isOwned(name: name, isDirectory: false), "\(name)")
        }
    }

    @Test func aFolderIsOwnedOnlyAsAnArchiveScratchFolder() {
        // The archive scratch is a folder; a FILE of that name, or a folder named like a stream file, is not Parley's.
        #expect(!TemporaryAudioSweep.isOwned(name: "parley-archive-\(uuid)", isDirectory: false))
        #expect(!TemporaryAudioSweep.isOwned(name: "fluidaudio-streaming-\(uuid).raw", isDirectory: true))
        #expect(!TemporaryAudioSweep.isOwned(name: "x_split_mic.wav", isDirectory: true))
    }

    // MARK: Which are removed

    @Test func onlyThoseOlderThanTheProcessGo() {
        let old = "fluidaudio-streaming-\(uuid).raw"
        let new = "fluidaudio-streaming-1\(uuid.dropFirst()).raw"
        let removable = TemporaryAudioSweep.removable(
            [entry(old, modified: before), entry(new, modified: after)], processStart: start, otherInstanceRunning: false)
        #expect(removable == [old])
    }

    @Test func aFileThatIsExactlyAsOldAsTheProcessStaysAndOneWithoutADateStays() {
        let name = "a_split_mic.wav"
        #expect(TemporaryAudioSweep.removable([entry(name, modified: start)], processStart: start, otherInstanceRunning: false).isEmpty)
        #expect(TemporaryAudioSweep.removable([entry(name, modified: nil)], processStart: start, otherInstanceRunning: false).isEmpty)
    }

    @Test func aLinkIsNeverFollowedOrRemoved() {
        #expect(TemporaryAudioSweep.removable([entry("a_split_mic.wav", link: true, modified: before)],
                                               processStart: start, otherInstanceRunning: false).isEmpty)
    }

    @Test func anotherRunningParleyMeansNothingIsSwept() {
        // A CLI transcription started before this launch owns files older than this process.
        #expect(TemporaryAudioSweep.removable([entry("a_split_mic.wav", modified: before)],
                                               processStart: start, otherInstanceRunning: true).isEmpty)
    }

    @Test func strangersAreLeftAlone() {
        let all = [entry("Parley.log", modified: before), entry("com.apple.foo", dir: true, modified: before),
                   entry("a_split_mic.wav", modified: before), entry("parley-archive-\(uuid)", dir: true, modified: before)]
        #expect(TemporaryAudioSweep.removable(all, processStart: start, otherInstanceRunning: false)
                == ["a_split_mic.wav", "parley-archive-\(uuid)"])
    }

    // MARK: On disk

    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sweep-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func make(_ name: String, in folder: URL, bytes: Int = 1000, modified: Date) throws {
        let url = folder.appendingPathComponent(name)
        try Data(count: bytes).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }

    @Test func sweepsOnlyWhatItOwnsAndOlderIntoTheGivenFolder() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try make("fluidaudio-streaming-\(uuid).raw", in: dir, bytes: 4000, modified: before)
        try make("a_split_system.wav", in: dir, bytes: 2000, modified: before)
        try make("fluidaudio-streaming-AAAAAAAA-6A5B-4F43-9B0F-2D0F3A8C9E11.raw", in: dir, modified: after)   // this run's own
        try make("keep.wav", in: dir, modified: before)
        let archive = dir.appendingPathComponent("parley-archive-\(uuid)", isDirectory: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        try Data(count: 500).write(to: archive.appendingPathComponent("x_split_mic.wav"))
        try FileManager.default.setAttributes([.modificationDate: before], ofItemAtPath: archive.path)

        let outcome = TemporaryAudioSweep.sweep(directory: dir, processStart: start, otherInstanceRunning: false)

        let left = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
        #expect(left == ["fluidaudio-streaming-AAAAAAAA-6A5B-4F43-9B0F-2D0F3A8C9E11.raw", "keep.wav"])
        #expect(outcome.removed == 3)
        #expect(outcome.bytes >= 6500)
    }

    @Test func aFolderThatIsNotThereIsNothingToSweep() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("no-such-\(UUID().uuidString)")
        #expect(TemporaryAudioSweep.sweep(directory: missing, processStart: start, otherInstanceRunning: false).removed == 0)
    }

    @Test func theProcessStartIsReadableAndInThePast() throws {
        let started = try #require(ProcessInspection.startTime())
        #expect(started < Date())
        #expect(started > Date().addingTimeInterval(-60 * 60 * 24 * 366))
    }
}
