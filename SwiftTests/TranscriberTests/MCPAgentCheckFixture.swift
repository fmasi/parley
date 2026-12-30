import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import TranscriberCore

/// The made-up library `scripts/mcp-agent-check.sh` gives a real agent (#209): the newest meeting has two screenshots whose
/// facts nobody says aloud, and one marked moment. Always checked here in a temporary folder; the script asks for it in a
/// folder of its own with `PARLEY_AGENT_CHECK_HOME`, which must hold the script's marker file and nothing else: the
/// fixture writes a config.json and an index, so it never writes into a folder that could be a real home.
struct MCPAgentCheckFixture {
    private typealias F = LibraryFixture
    static let newest = "2026-12-10/100000-warehouse-planning"

    static let marker = ".parley-agent-check"

    /// The folder `PARLEY_AGENT_CHECK_HOME` names, only when the script made it for this and it is still empty.
    static func isMadeForThis(_ home: URL) -> Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: home.path)) == [marker]
    }

    @Test func aFolderTheScriptDidNotMakeIsRefused() throws {
        let folder = try F.temporaryFolder("agent-check-refused")
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(!Self.isMadeForThis(folder), "no marker")
        try Data().write(to: folder.appendingPathComponent(Self.marker))
        #expect(Self.isMadeForThis(folder))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Library"), withIntermediateDirectories: true)
        #expect(!Self.isMadeForThis(folder), "a home in use, marker or not")
        #expect(!Self.isMadeForThis(folder.appendingPathComponent("missing")))
    }

    @Test func theFixtureIsAMeetingWhoseScreenshotsSayWhatNobodySaid() async throws {
        let asked = ProcessInfo.processInfo.environment["PARLEY_AGENT_CHECK_HOME"].flatMap { $0.isEmpty ? nil : $0 }
        let home = try asked.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? F.temporaryFolder("agent-check")
        defer { if asked == nil { try? FileManager.default.removeItem(at: home) } }
        if asked != nil {
            try #require(Self.isMadeForThis(home), "PARLEY_AGENT_CHECK_HOME is not a folder mcp-agent-check.sh made: nothing written")
        }
        try await Self.write(in: home)

        let reader = LibraryReader(url: LibraryDatabase.url(in: Self.dataFolder(in: home)))
        let rows = try await reader.list(MeetingListRequest()).meetings
        #expect(rows.map(\.key.rawValue).first == Self.newest)
        #expect(rows.first?.screenshotCount == 2)
        #expect(rows.first?.markCount == 1)
        guard case .found(let detail, _) = try await reader.meeting(F.key(Self.newest)) else { Issue.record("not found"); return }
        let page = await MCPScreenshotReads.page(detail.screenshots, key: detail.listing.key, root: try await reader.libraryRoot(),
                                                 from: 1, limit: 2, files: .disk)
        #expect(page.images.count == 2, "both images are served")
        await reader.close()
    }

    static func dataFolder(in home: URL) -> URL { home.appendingPathComponent("Library/Application Support/Parley", isDirectory: true) }

    static func write(in home: URL) async throws {
        let data = dataFolder(in: home), recordings = home.appendingPathComponent("Recordings", isDirectory: true)
        let key = try F.key(newest)
        let day = recordings.appendingPathComponent(key.day, isDirectory: true)
        for folder in [data, day] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try Data(#"{"agent_access":"read"}"#.utf8).write(to: data.appendingPathComponent("config.json"))

        let said: [(String, String)] = [
            ("Ana", "Morning. Let's go through the move to the new warehouse."),
            ("Marc", "I have the plan here, I will share my screen."),
            ("Ana", "Good, I can see it."),
            ("Marc", "So these are the dates and the budget, as you can see on the slide."),
            ("Ana", "That is later than I expected, but fine."),
            ("Marc", "The racking has to be in before we move anything."),
            ("Ana", "I will not sign off the move until the fire inspection has passed."),
            ("Marc", "Understood. I will book the inspection this week."),
            ("Ana", "And the open risks?"),
            ("Marc", "These three. The first one worries me the most."),
            ("Ana", "Agreed. Let's look at it again on Monday."),
        ]
        var record = try F.record(newest, said.enumerated().map { F.line($1.0, $1.1, at: Double($0) * 8, for: 6) },
                                  recordedAt: Date(timeIntervalSince1970: 1_796_896_800))
        let slides: [(line: Int, text: [String])] = [
            (3, ["Warehouse move", "Racking installed: 14 March", "Move weekend: 28 March", "Budget: EUR 86,500"]),
            (9, ["Open risks", "1. Forklift lease ends 20 March", "2. No loading dock permit yet", "3. Two staff on leave"]),
        ]
        record.screenshots = try slides.enumerated().map { index, slide in
            let encoded = try ScreenshotEncoder.heic(image(slide.text))
            let name = ScreenshotFiles.imageName(sessionID: key.sessionId, number: index + 1)
            try encoded.data.write(to: day.appendingPathComponent(name))
            return MeetingScreenshot(number: index + 1, file: name, offsetSeconds: Double(slide.line) * 8 + 2, line: slide.line,
                                     app: "us.zoom.xos", pixelWidth: 1600, pixelHeight: 900, bytes: encoded.data.count,
                                     sha256: encoded.sha256, timeSource: "clock")
        }
        record.marks = [MeetingMark(number: 1, offsetSeconds: 50, line: 6)]
        let stamp = SourceStamp(size: 1, modifiedNanoseconds: 1)
        let older = try F.entry("2026-12-03/090000-weekly", [F.line("Ana", "Nothing new this week.", at: 0)],
                                recordedAt: Date(timeIntervalSince1970: 1_796_288_400))
        let writer = LibraryIndexConnection(url: LibraryDatabase.url(in: data), mode: .writer)
        let entry = LibraryEntry(record: record, source: stamp, summary: nil)
        try await writer.perform { database in
            try database.replace(entry, indexedAt: F.indexedAt)
            try database.replace(older, indexedAt: F.indexedAt)
            try database.setMeta(.root, recordings.path)
            try database.setMeta(.state, LibraryStatus.State.current.rawValue)
        }
        await writer.close()
    }

    /// A white slide with `lines` in black.
    static func image(_ lines: [String]) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: 1600, height: 900, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1600, height: 900))
        let font = CTFontCreateWithName("Helvetica" as CFString, 64, nil)
        for (index, text) in lines.enumerated() {
            let attributes = [kCTFontAttributeName: font] as CFDictionary
            let string = try #require(CFAttributedStringCreate(nil, text as CFString, attributes))
            context.textPosition = CGPoint(x: 100, y: 720 - index * 150)
            CTLineDraw(CTLineCreateWithAttributedString(string), context)
        }
        return try #require(context.makeImage())
    }
}
