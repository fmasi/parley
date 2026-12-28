import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import TranscriberCore

/// Meeting screenshots (#209): the journal (§6.1), the record (§6.3, §6.4), the files (§5.1) and the encoder (§5.2).
struct ScreenshotJournalTests {
    static let reading = ScreenshotClockReading(chunk: 1, chunkOffsetSeconds: 123.4567,
                                                capturedAt: Date(timeIntervalSince1970: 1_798_277_354.21))
    static let image = ScreenshotImageFacts(file: "093000-weekly.shot-003.heic", pixelWidth: 2560, pixelHeight: 1440,
                                            bytes: 182_340, sha256: String(repeating: "a", count: 64))
    static let shot = ScreenshotJournal.Entry.shot(.init(number: 3, reading: reading, trigger: .hotkey, rule: .pointer,
                                                         app: "us.zoom.xos", image: image))

    @Test func aShotLineHasTheSpecsShapeAndRoundTrips() throws {
        let line = ScreenshotJournal.line(Self.shot)
        #expect(line.last == 0x0A)
        let object = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
        #expect(object["v"] as? Int == 1)
        #expect(object["n"] as? Int == 3)
        #expect(object["chunk_offset_seconds"] as? Double == 123.457)
        let capturedAt = try #require(object["captured_at"] as? String)
        #expect(capturedAt.range(of: #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.210Z\z"#,
                                 options: .regularExpression) != nil, "UTC, to the millisecond: \(capturedAt)")
        #expect(object["pixels"] as? [Int] == [2560, 1440])
        #expect(Set(object.keys) == ["v", "n", "file", "chunk", "chunk_offset_seconds", "captured_at", "trigger", "rule", "app",
                                     "pixels", "bytes", "sha256", "format"], "no title, no path: nothing else")
        let parsed = ScreenshotJournal.parse(line)
        #expect(parsed.entries.count == 1)
        guard case .shot(let back) = parsed.entries.first else { Issue.record("not a shot"); return }
        #expect(back.image == Self.image)
        #expect(back.reading.chunkOffsetSeconds == 123.457)
    }

    @Test func refusalsMarksAndStartsRoundTrip() {
        let entries: [ScreenshotJournal.Entry] = [
            .start(.appleEvent),
            .refused(.init(reason: .screenRecordingNotGranted, chunk: 0, chunkOffsetSeconds: 3, trigger: .menu)),
            .mark(.init(number: 2, chunk: 1, chunkOffsetSeconds: 9.5, trigger: .appleEvent)),
        ]
        let data = entries.map(ScreenshotJournal.line).reduce(Data(), +)
        #expect(ScreenshotJournal.parse(data).entries == entries)
    }

    @Test func aTornLastLineIsSkippedAndCountedAndAnotherVersionKeptAside() {
        var data = ScreenshotJournal.line(Self.shot)
        data += Data(#"{"v":2,"future":true}"#.utf8) + Data([0x0A])
        data += Data(#"{"v":1,"n":4,"file":"x.shot-004.he"#.utf8)   // a crash mid-write
        let parsed = ScreenshotJournal.parse(data)
        #expect(parsed.entries.count == 1)
        #expect(parsed.skipped == 1)
        #expect(parsed.keptAside == [#"{"v":2,"future":true}"#])
    }

    @Test func aLineMissingWhatItsKindNeedsIsSkipped() {
        let data = Data(#"{"v":1,"n":1,"chunk":0}"#.utf8 + [0x0A] + #"{"v":1,"n":"1","file":"a","chunk":0,"chunk_offset_seconds":1,"pixels":[1,1],"bytes":1,"sha256":"x"}"#.utf8)
        #expect(ScreenshotJournal.parse(data).skipped == 2)
    }

    @Test func theDiskAppendClosesATornLineFirst() throws {
        let folder = try TemporaryFolder()
        let url = folder.url.appendingPathComponent("s.shots.jsonl")
        try Data(#"{"v":1,"torn"#.utf8).write(to: url)
        try ScreenshotJournal.append(Self.shot, to: url)
        try ScreenshotJournal.append(.mark(.init(number: 1, chunk: 0, chunkOffsetSeconds: 1, trigger: .menu)), to: url)
        let contents = try ScreenshotJournal.read(url)
        #expect(contents.entries.count == 2)
        #expect(contents.skipped == 1)
        #expect(try ScreenshotJournal.read(folder.url.appendingPathComponent("none.jsonl")) == .init(), "no journal: empty")
    }
}

struct ScreenshotFilesTests {
    @Test func namesAreThreeDigitsAndTheSessionsOwn() {
        #expect(ScreenshotFiles.imageName(sessionID: "093000-weekly", number: 3) == "093000-weekly.shot-003.heic")
        #expect(ScreenshotFiles.imageName(sessionID: "093000-weekly", number: 1234) == "093000-weekly.shot-1234.heic")
        #expect(ScreenshotFiles.journalName(sessionID: "093000-weekly") == "093000-weekly.shots.jsonl")
    }

    @Test func onlyTheSessionsOwnImageNamesAreAccepted() {
        let id = "093000-weekly"
        #expect(ScreenshotFiles.imageNumber("093000-weekly.shot-003.heic", sessionID: id) == 3)
        #expect(ScreenshotFiles.imageNumber("093000-weekly.shot-1001.heic", sessionID: id) == 1001)
        for bad in ["../093000-weekly.shot-003.heic", "/abs/093000-weekly.shot-003.heic", "093000-other.shot-003.heic",
                    "093000-weekly.shot-03.heic", "093000-weekly.shot-003.heic.tmp", "093000-weekly.shot-..3.heic",
                    "093000-weekly.shot-003.jpg", "093000-weekly.shot-٣٣٣.heic", "093000-weekly.shots.jsonl"] {
            #expect(ScreenshotFiles.imageNumber(bad, sessionID: id) == nil, "\(bad)")
        }
    }

    /// The images and the journal are the session's files: a rename moves them, never another session's.
    @Test func theRenamerTakesTheImagesAndTheJournal() {
        #expect(SessionRenamer.belongs("093000-weekly.shot-001.heic", to: "093000-weekly"))
        #expect(SessionRenamer.belongs("093000-weekly.shots.jsonl", to: "093000-weekly"))
        #expect(!SessionRenamer.belongs("093000-weekly.shot-001.heic.tmp", to: "093000-weekly"))
        #expect(!SessionRenamer.belongs("093000-weeklyx.shot-001.heic", to: "093000-weekly"))
    }

    @Test func theRenamerRewritesTheItemsFiles() {
        let json: [String: Any] = ["metadata": ["screenshots": ["version": 1, "items": [
            ["n": 1, "file": "093000-weekly.shot-001.heic"], ["n": 2, "file": "093000-other.shot-002.heic"],
        ]]]]
        let plan = SessionRenamer.Plan(folder: URL(fileURLWithPath: "/tmp/x"), oldId: "093000-weekly", newId: "093000-review",
                                       moves: [])
        let out = SessionRenamer.updatedTranscript(json, plan: plan)
        let items = ((out["metadata"] as? [String: Any])?["screenshots"] as? [String: Any])?["items"] as? [[String: Any]]
        #expect(items?.map { $0["file"] as? String } == ["093000-review.shot-001.heic", "093000-other.shot-002.heic"])
    }

    @Test func theImageWriteIsDurableAndNeverReplaces() throws {
        let folder = try TemporaryFolder()
        try ScreenshotFolder.writeImage(Data("one".utf8), named: "s.shot-001.heic", in: folder.url)
        #expect(throws: ScreenshotFolder.WriteFailure.exists) {
            try ScreenshotFolder.writeImage(Data("two".utf8), named: "s.shot-001.heic", in: folder.url)
        }
        #expect(try Data(contentsOf: folder.url.appendingPathComponent("s.shot-001.heic")) == Data("one".utf8))
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.url.path)
        #expect(names == ["s.shot-001.heic"], "no temporary left")
        #expect(ScreenshotFolder.nextNumber(sessionID: "s", in: folder.url) == 2)
    }

    /// The storage limit deletes `.m4a` archives only: an image beside a candidate archive survives a pass.
    @Test func theStorageLimitNeverDeletesAScreenshot() throws {
        let folder = try TemporaryFolder()
        let day = folder.url.appendingPathComponent("2026-01-02")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let archive = day.appendingPathComponent("090000-old.m4a")
        try Data(count: 2_000_000).write(to: archive)
        let shot = day.appendingPathComponent("090000-old.shot-001.heic")
        try Data(count: 1000).write(to: shot)
        _ = try StorageManager.enforceQuotaReport(scope: .folder(day), limitHours: 0, bitrateKbps: 64, protectedFiles: [],
                                                  deadline: .now + .seconds(10))
        #expect(!FileManager.default.fileExists(atPath: archive.path), "the archive went (the pass ran)")
        #expect(FileManager.default.fileExists(atPath: shot.path))
    }
}

struct ScreenshotMetadataTests {
    static let meetingStart = Date(timeIntervalSince1970: 1_700_000_000)
    static let starts: [Int: Date] = [0: meetingStart, 1: meetingStart.addingTimeInterval(1800)]

    static func shot(_ n: Int, chunk: Int, offset: Double) -> ScreenshotJournal.Entry {
        .shot(.init(number: n, reading: .init(chunk: chunk, chunkOffsetSeconds: offset, capturedAt: meetingStart),
                    trigger: .hotkey, rule: .pointer, app: "us.zoom.xos",
                    image: .init(file: "s.shot-\(String(format: "%03d", n)).heic", pixelWidth: 10, pixelHeight: 5, bytes: 9,
                                 sha256: "ab")))
    }

    @Test func theJournalFoldsIntoTheRecordPlacedAndInOrder() throws {
        let journal = ScreenshotJournal.Contents(entries: [
            .start(.menu),
            Self.shot(2, chunk: 1, offset: 123.456),
            Self.shot(1, chunk: 0, offset: 60),
            .refused(.init(reason: .screenRecordingNotGranted, chunk: 1, chunkOffsetSeconds: 211.2, trigger: .hotkey)),
            .mark(.init(number: 1, chunk: 1, chunkOffsetSeconds: 123.4, trigger: .appleEvent)),
            Self.shot(3, chunk: 7, offset: 1),
        ], skipped: 1)
        let folded = ScreenshotMetadata.fold(.init(journal: journal, imagesOnDisk: [], journalExists: true), sessionID: "s",
                                             chunkStarts: Self.starts, meetingStart: Self.meetingStart)
        let block = try #require(folded.screenshots)
        let items = try #require(block["items"] as? [[String: Any]])
        #expect(items.map { $0["n"] as? Int } == [1, 2, 3], "time order, the unplaced one at the end")
        #expect(items[1]["offset_seconds"] as? Double == 1923.456)
        #expect(items[2]["time_source"] as? String == "unplaced")
        #expect(items[2]["offset_seconds"] == nil)
        let refused = try #require(block["refused"] as? [[String: Any]])
        #expect(refused.first?["reason"] as? String == "screen_recording_not_granted")
        #expect(refused.first?["offset_seconds"] as? Double == 2011.2)
        #expect(block["journal_lines_skipped"] as? Int == 1)
        #expect(folded.marks?.first?["offset_seconds"] as? Double == 1923.4)
        #expect(folded.startTrigger == "menu")
        #expect(!items.contains { $0.keys.contains("title") || $0.keys.contains("path") })
    }

    @Test func anImageWithNoLineIsListedByItsFileDateMarkedApproximate() throws {
        let orphan = ScreenshotMetadata.OrphanImage(name: "s.shot-004.heic", created: Self.meetingStart.addingTimeInterval(90),
                                                    bytes: 7, sha256: "cd")
        let other = ScreenshotMetadata.OrphanImage(name: "t.shot-001.heic", created: Self.meetingStart, bytes: 1, sha256: nil)
        let folded = ScreenshotMetadata.fold(.init(journal: .init(), imagesOnDisk: [orphan, other], journalExists: false),
                                             sessionID: "s", chunkStarts: Self.starts, meetingStart: Self.meetingStart)
        let items = try #require(folded.screenshots?["items"] as? [[String: Any]])
        #expect(items.count == 1, "another session's image is never this one's")
        #expect(items[0]["time_source"] as? String == "file_date")
        #expect(items[0]["approximate"] as? Bool == true)
        #expect(items[0]["offset_seconds"] as? Double == 90)
    }

    @Test func nothingToSayWritesNoBlock() {
        let folded = ScreenshotMetadata.fold(.empty, sessionID: "s", chunkStarts: Self.starts, meetingStart: Self.meetingStart)
        #expect(folded.screenshots == nil)
        #expect(folded.marks == nil)
    }

    /// A finalize run again after the first one deleted the journal keeps what the transcript already holds.
    /// Review of f3034fb9: a finalize run again with no journal (the first deleted it) keeps the block on disk whole —
    /// trigger, rule, app, pixels, the refused presses — with its images on disk, and adds only an image it does not list.
    @Test func aRerunWithNoJournalKeepsTheBlocksOnDisk() {
        var metadata: [String: Any] = [:]
        let item: [String: Any] = ["n": 1, "file": "s.shot-001.heic", "trigger": "hotkey", "rule": "pointer",
                                   "app": "us.zoom.xos", "pixels": [2560, 1440], "offset_seconds": 12.0, "time_source": "clock"]
        let previous: [String: Any] = ["screenshots": ["version": 1, "items": [item],
                                                       "refused": [["reason": "disk_low", "offset_seconds": 20.0]]],
                                       "marks": [["n": 1]], "start_trigger": "apple_event"]
        let look = ScreenshotMetadata.FolderLook(imagesOnDisk: [
            .init(name: "s.shot-001.heic", created: Self.meetingStart.addingTimeInterval(12), bytes: 10, sha256: "aa"),
            .init(name: "s.shot-002.heic", created: Self.meetingStart.addingTimeInterval(30), bytes: 11, sha256: "bb"),
        ])
        ScreenshotMetadata.apply(look, sessionID: "s", chunkStarts: [:], meetingStart: Self.meetingStart,
                                 previousMetadata: previous, to: &metadata)
        let record = ScreenshotMetadata.read(metadata)
        #expect(record.items.map(\.number) == [1, 2])
        #expect(record.items[0].rule == .pointer)
        #expect(record.items[0].app == "us.zoom.xos")
        #expect(record.items[0].pixelWidth == 2560)
        #expect(record.items[0].timeSource == "clock", "never made an orphan")
        #expect(record.items[1].timeSource == "file_date")
        #expect(record.refused.map(\.reason) == [.diskLow])
        #expect(record.marks.count == 1)
        #expect(metadata["start_trigger"] as? String == "apple_event")
    }

    @Test func aJournalThatCannotBeReadIsKeptAndTheBlockOnDiskStands() throws {
        let folder = try TemporaryFolder()
        // A directory where the journal should be: there, and unreadable as a file.
        try FileManager.default.createDirectory(at: folder.url.appendingPathComponent("s.shots.jsonl"), withIntermediateDirectories: true)
        let transcript = folder.url.appendingPathComponent("s.json")
        let previous: [String: Any] = ["screenshots": ["version": 1, "items": [["n": 1, "file": "s.shot-001.heic", "rule": "display"]]]]
        try JSONSerialization.data(withJSONObject: ["metadata": previous]).write(to: transcript)
        let look = ScreenshotFolder.look(sessionID: "s", in: folder.url, transcriptURL: transcript)
        #expect(look.look.journalExists)
        #expect(look.look.journalReadFailed)
        #expect(!look.look.journalMayBeDeleted, "a journal that failed to read is never deleted")
        var metadata: [String: Any] = [:]
        ScreenshotMetadata.apply(look.look, sessionID: "s", chunkStarts: [:], meetingStart: Self.meetingStart,
                                 previousMetadata: look.previousMetadata, to: &metadata)
        #expect(ScreenshotMetadata.read(metadata).items.first?.rule == .display)
        #expect((metadata["screenshots"] as? [String: Any])?["journal_unreadable"] as? Bool == true)
    }

    @Test func aWriteWhoseLookDidNotAnswerCarriesTheBlocksOnDisk() throws {
        let folder = try TemporaryFolder()
        let transcript = folder.url.appendingPathComponent("s.json")
        let old: [String: Any] = ["metadata": ["screenshots": ["version": 1, "items": [["n": 1, "file": "s.shot-001.heic"]]],
                                               "marks": [["n": 1]], "start_trigger": "menu"]]
        try JSONSerialization.data(withJSONObject: old).write(to: transcript)
        let fresh = try TranscriptAssembler.encode(["segments": [] as [Any], "metadata": ["language": "en"]])
        let carried = ScreenshotMetadata.carryingBlocks(onDiskAt: transcript, into: fresh)
        let metadata = try #require((try JSONSerialization.jsonObject(with: carried) as? [String: Any])?["metadata"] as? [String: Any])
        #expect(ScreenshotMetadata.read(metadata).items.count == 1)
        #expect(metadata["start_trigger"] as? String == "menu")
        #expect(metadata["language"] as? String == "en")
        #expect(ScreenshotMetadata.carryingBlocks(onDiskAt: folder.url.appendingPathComponent("none.json"), into: fresh) == fresh)
    }

    @Test func theRecordReadsBackTolerantly() {
        let metadata: [String: Any] = ["screenshots": ["items": [
            ["n": 1, "file": "s.shot-001.heic", "offset_seconds": 12.5, "app": "us.zoom.xos", "pixels": [10, 5]],
            ["file": "no-number"], "not an object",
        ], "refused": [["reason": "something_new"]]]]
        let record = ScreenshotMetadata.read(metadata)
        #expect(record.items.count == 1)
        #expect(record.items[0].appDisplayName == "Zoom")
        #expect(record.items[0].pixelWidth == 10)
        #expect(record.refused.first?.reason == .captureFailed)
    }

    @Test func theFolderLookFindsTheJournalAndTheOrphans() throws {
        let folder = try TemporaryFolder()
        try ScreenshotJournal.append(Self.shot(1, chunk: 0, offset: 5), to: folder.url.appendingPathComponent("s.shots.jsonl"))
        try Data("img1".utf8).write(to: folder.url.appendingPathComponent("s.shot-001.heic"))
        try Data("img2".utf8).write(to: folder.url.appendingPathComponent("s.shot-002.heic"))
        let look = ScreenshotFolder.look(sessionID: "s", in: folder.url, transcriptURL: folder.url.appendingPathComponent("s.json"))
        #expect(look.look.journalExists)
        #expect(look.look.journal.entries.count == 1)
        #expect(look.look.imagesOnDisk.map(\.name) == ["s.shot-001.heic", "s.shot-002.heic"])
        #expect(look.look.imagesOnDisk[0].sha256 == nil, "a journal line carries its own digest")
        #expect(look.look.imagesOnDisk[1].sha256 == ScreenshotEncoder.sha256(Data("img2".utf8)))
        #expect(ScreenshotFolder.counts(sessionID: "s", in: folder.url) == (1, 0))
        #expect(ScreenshotFolder.nextNumber(sessionID: "s", in: folder.url) == 3)
    }
}

struct ScreenshotEncoderTests {
    static func image(width: Int, height: Int) -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.displayP3)!
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.9, green: 0.9, blue: 0.95, alpha: 0.5))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        for row in stride(from: 20, to: height - 20, by: 40) {
            context.fill(CGRect(x: 20, y: row, width: width / 2, height: 12))
        }
        return context.makeImage()!
    }

    static func properties(_ data: Data) -> [String: Any] {
        let source = CGImageSourceCreateWithData(data as CFData, nil)!
        return (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]) ?? [:]
    }

    @Test func theRecordsHEICIsCappedAndCarriesNoMetadata() throws {
        let encoded = try ScreenshotEncoder.heic(Self.image(width: 3024, height: 1964))
        #expect(encoded.pixelWidth == 2560)
        #expect(encoded.pixelHeight == 1663)
        let source = try #require(CGImageSourceCreateWithData(encoded.data as CFData, nil))
        #expect(CGImageSourceGetType(source) as String? == "public.heic")
        let props = Self.properties(encoded.data)
        #expect(props[kCGImagePropertyPixelWidth as String] as? Int == 2560)
        #expect(props[kCGImagePropertyGPSDictionary as String] == nil)
        #expect((props[kCGImagePropertyTIFFDictionary as String] as? [String: Any])?[kCGImagePropertyTIFFImageDescription as String] == nil)
        #expect(props[kCGImagePropertyHasAlpha as String] as? Bool != true)
        #expect(encoded.sha256.count == 64)
    }

    @Test func anAgentsCopyIsAJPEGAtMost1568Pixels() throws {
        let stored = try ScreenshotEncoder.heic(Self.image(width: 2560, height: 1440))
        let jpeg = try ScreenshotEncoder.jpeg(fromStored: stored.data)
        #expect(max(jpeg.pixelWidth, jpeg.pixelHeight) <= 1568)
        let source = try #require(CGImageSourceCreateWithData(jpeg.data as CFData, nil))
        #expect(CGImageSourceGetType(source) as String? == "public.jpeg")
        // ImageIO writes the pixel size and colour space into EXIF; nothing else (no date, no description, no device).
        let exif = (Self.properties(jpeg.data)[kCGImagePropertyExifDictionary as String] as? [String: Any]) ?? [:]
        let allowed: Set<String> = [kCGImagePropertyExifPixelXDimension as String, kCGImagePropertyExifPixelYDimension as String,
                                    kCGImagePropertyExifColorSpace as String]
        #expect(Set(exif.keys).isSubset(of: allowed), "\(exif.keys.sorted())")
        #expect(Self.properties(jpeg.data)[kCGImagePropertyGPSDictionary as String] == nil)
        #expect(throws: ScreenshotEncoder.Failure.cannotDecode) { try ScreenshotEncoder.jpeg(fromStored: Data("not an image".utf8)) }
    }

    @Test func theQualityAndTheEdgeAreClamped() throws {
        let tiny = try ScreenshotEncoder.heic(Self.image(width: 6000, height: 100), maxLongEdge: 100, quality: 5)
        #expect(tiny.pixelWidth == 1280, "the edge is clamped to 1280…5120")
    }
}

/// A folder in the test home, removed at the end.
final class TemporaryFolder {
    let url: URL
    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("shots-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
}

/// The transcript's other writers keep `metadata.screenshots`, `metadata.marks` and `metadata.start_trigger` (#209):
/// each reads the whole file and writes it back with its one change.
struct ScreenshotWriterCarryTests {
    static let blocks: [String: Any] = [
        "screenshots": ["version": 1, "items": [["n": 1, "file": "100000-x.shot-001.heic", "offset_seconds": 2.0]],
                        "refused": [] as [Any]],
        "marks": [["n": 1, "offset_seconds": 3.0]],
        "start_trigger": "apple_event",
    ]

    func transcript(in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent("100000-x.json")
        var metadata = Self.blocks
        metadata["audio_files"] = ["100000-x.m4a"]
        metadata["speaker_names"] = [String: String]()
        let json: [String: Any] = ["segments": [["start": 0.0, "end": 2.0, "speaker": "Remote Speaker 1", "text": "hi",
                                                 "source": "remote"]],
                                   "metadata": metadata]
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        return url
    }

    func kept(_ url: URL) throws {
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let metadata = try #require(root["metadata"] as? [String: Any])
        #expect(ScreenshotMetadata.read(metadata).items.map(\.number) == [1])
        #expect(ScreenshotMetadata.read(metadata).marks.count == 1)
        #expect(metadata["start_trigger"] as? String == "apple_event")
    }

    @Test func theDisclosureStampKeepsThem() throws {
        let folder = try TemporaryFolder()
        let url = try transcript(in: folder.url)
        _ = try TranscriptDisclosure.add(.init(agent: .init(firstAt: Date(), clients: ["x"], kinds: ["screenshot"])), to: url)
        try kept(url)
    }

    @Test func aSpeakerRenameKeepsThem() throws {
        let folder = try TemporaryFolder()
        let url = try transcript(in: folder.url)
        #expect(TranscriptRenamer.applyRenames(["Remote Speaker 1": "Ana"], jsonPath: url))
        try kept(url)
    }

    @Test func theStorageMarkKeepsThem() throws {
        let folder = try TemporaryFolder()
        let url = try transcript(in: folder.url)
        _ = TranscriptAudioMark.mark(deleted: [folder.url.appendingPathComponent("100000-x.m4a")], at: Date())
        let metadata = try #require((try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])?["metadata"]
            as? [String: Any])
        #expect(metadata["audio_removed"] != nil, "the mark was written")
        try kept(url)
    }
}

/// Airgap guard (§10): a transcript's screenshots, marks and start trigger never reach the summary's prompt.
struct ScreenshotSummaryGuardTests {
    @Test func theSummaryPromptIsTheSameWithAndWithoutScreenshots() throws {
        let folder = try TemporaryFolder()
        func prompt(_ extra: [String: Any]) throws -> String {
            var metadata: [String: Any] = ["recorded_at": "2026-12-01T10:00:00Z", "duration_seconds": 10.0]
            metadata.merge(extra) { $1 }
            let url = folder.url.appendingPathComponent("100000-call.json")
            let json: [String: Any] = ["segments": [["start": 0.0, "end": 2.0, "speaker": "Ana", "text": "the slide"]],
                                       "metadata": metadata]
            try JSONSerialization.data(withJSONObject: json).write(to: url)
            let (segments, parsed) = try MeetingSummarizer.parseTranscriptForTesting(at: url)
            return SummaryPromptBuilder.userMessage(metadata: parsed, segments: segments)
        }
        #expect(try prompt(ScreenshotWriterCarryTests.blocks) == prompt([:]))
    }
}
