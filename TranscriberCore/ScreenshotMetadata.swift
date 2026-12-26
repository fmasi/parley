import Foundation

/// `metadata.screenshots` and `metadata.marks` (§6.3, §6.4): the journal folded into the record at finalize, read back by
/// the Meetings window, the index and the MCP server, rewritten by a session rename, and carried as found by every
/// later writer of the transcript.
public enum ScreenshotMetadata {
    public static let key = "screenshots"
    public static let marksKey = "marks"
    public static let startTriggerKey = "start_trigger"
    public static let version = 1

    /// An image in the folder that no journal line names (a crash between its rename and its line): placed by its
    /// creation date, marked approximate.
    public struct OrphanImage: Equatable, Sendable {
        public let name: String
        public let created: Date
        public let bytes: Int
        public let sha256: String?

        public init(name: String, created: Date, bytes: Int, sha256: String?) {
            self.name = name
            self.created = created
            self.bytes = bytes
            self.sha256 = sha256
        }
    }

    /// What finalize looked at in the folder, off main and bounded.
    public struct FolderLook: Equatable, Sendable {
        public var journal: ScreenshotJournal.Contents
        /// The session's images on disk, by name (journal lines' or not).
        public var imagesOnDisk: [OrphanImage]
        public var journalExists: Bool
        /// The journal is there but could not be read: it is kept (never deleted), and the record keeps what it held.
        public var journalReadFailed: Bool

        public init(journal: ScreenshotJournal.Contents = .init(), imagesOnDisk: [OrphanImage] = [], journalExists: Bool = false,
                    journalReadFailed: Bool = false) {
            self.journal = journal
            self.imagesOnDisk = imagesOnDisk
            self.journalExists = journalExists
            self.journalReadFailed = journalReadFailed
        }

        /// Whether finalize may delete the journal once the transcript is written: it was there and was read.
        public var journalMayBeDeleted: Bool { journalExists && !journalReadFailed }

        public static let empty = FolderLook()
    }

    public struct Folded {
        public var screenshots: [String: Any]?
        public var marks: [[String: Any]]?
        /// `metadata.start_trigger`: the journal's first start line.
        public var startTrigger: String?
    }

    /// The journal (and the images no line names) as the record's two blocks. nil blocks when there is nothing to say.
    public static func fold(_ look: FolderLook, sessionID: String, chunkStarts: [Int: Date], meetingStart: Date) -> Folded {
        var items: [[String: Any]] = []
        var refused: [[String: Any]] = []
        var marks: [[String: Any]] = []
        var named: Set<String> = []
        var startTrigger: String?

        func place(_ chunk: Int, _ offset: Double, into object: inout [String: Any]) {
            switch ScreenshotTimeline.place(chunk: chunk, chunkOffsetSeconds: offset, chunkStarts: chunkStarts,
                                            meetingStart: meetingStart) {
            case .clock(let seconds):
                object["offset_seconds"] = rounded(seconds)
                object["time_source"] = "clock"
            case .unplaced:
                object["time_source"] = "unplaced"
            }
        }

        for entry in look.journal.entries {
            switch entry {
            case .shot(let shot):
                // The same image twice (a line appended again after a retry): the first line stands.
                guard named.insert(shot.image.file).inserted else { continue }
                var item: [String: Any] = [
                    "n": shot.number, "file": shot.image.file, "trigger": shot.trigger.rawValue, "rule": shot.rule.rawValue,
                    "pixels": [shot.image.pixelWidth, shot.image.pixelHeight], "bytes": shot.image.bytes,
                    "sha256": shot.image.sha256, "format": shot.image.format,
                ]
                if let app = shot.app { item["app"] = app }
                place(shot.reading.chunk, shot.reading.chunkOffsetSeconds, into: &item)
                items.append(item)
            case .refused(let refusal):
                var item: [String: Any] = ["reason": refusal.reason.rawValue, "trigger": refusal.trigger.rawValue]
                if refusal.count > 1 { item["count"] = refusal.count }
                place(refusal.chunk, refusal.chunkOffsetSeconds, into: &item)
                refused.append(item)
            case .mark(let mark):
                var item: [String: Any] = ["n": mark.number, "trigger": mark.trigger.rawValue]
                place(mark.chunk, mark.chunkOffsetSeconds, into: &item)
                marks.append(item)
            case .start(let trigger):
                if startTrigger == nil { startTrigger = trigger.rawValue }
            }
        }

        for image in look.imagesOnDisk where !named.contains(image.name) {
            guard let number = ScreenshotFiles.imageNumber(image.name, sessionID: sessionID) else { continue }
            var item: [String: Any] = ["n": number, "file": image.name, "bytes": image.bytes, "format": "heic",
                                       "time_source": "file_date", "approximate": true,
                                       "offset_seconds": rounded(max(0, image.created.timeIntervalSince(meetingStart)))]
            if let sha = image.sha256 { item["sha256"] = sha }
            items.append(item)
        }

        // Shown in time order, unplaced ones at the end (never dropped); ties by number.
        func sortKey(_ item: [String: Any]) -> (Double, Int) {
            ((item["offset_seconds"] as? Double) ?? .infinity, (item["n"] as? Int) ?? 0)
        }
        items.sort { sortKey($0) < sortKey($1) }
        refused.sort { sortKey($0).0 < sortKey($1).0 }
        marks.sort { sortKey($0) < sortKey($1) }

        var folded = Folded()
        if !items.isEmpty || !refused.isEmpty || look.journal.skipped > 0 || !look.journal.keptAside.isEmpty
            || look.journalReadFailed {
            var block: [String: Any] = ["version": version, "items": items, "refused": refused,
                                        "journal_lines_skipped": look.journal.skipped]
            if look.journalReadFailed { block[journalUnreadableKey] = true }
            if !look.journal.keptAside.isEmpty { block["journal_lines_kept_aside"] = look.journal.keptAside }
            folded.screenshots = block
        }
        if !marks.isEmpty { folded.marks = marks }
        folded.startTrigger = startTrigger
        return folded
    }

    /// Puts the folded blocks into `metadata`. With no journal (a finalize run again after the first one deleted it), or
    /// one that could not be read, the blocks the transcript on disk already holds are kept as they are — every item with
    /// its trigger, rule, app and pixels, every refused press — and only an image on disk the block does not list is added
    /// (as found, by its file date), so a re-run never turns a recording's screenshots into orphans.
    public static func apply(_ look: FolderLook, sessionID: String, chunkStarts: [Int: Date], meetingStart: Date,
                             previousMetadata: [String: Any]?, to metadata: inout [String: Any]) {
        if !look.journalExists || look.journalReadFailed, var block = previousMetadata?[key] as? [String: Any] {
            var items = (block["items"] as? [Any] ?? [])
            let listed = Set(items.compactMap { ($0 as? [String: Any])?["file"] as? String })
            let unlisted = FolderLook(imagesOnDisk: look.imagesOnDisk.filter { !listed.contains($0.name) })
            let orphans = fold(unlisted, sessionID: sessionID, chunkStarts: chunkStarts, meetingStart: meetingStart)
            items += (orphans.screenshots?["items"] as? [[String: Any]] ?? []) as [Any]
            block["items"] = items
            if look.journalReadFailed { block[journalUnreadableKey] = true }
            metadata[key] = block
            for other in [marksKey, startTriggerKey] where metadata[other] == nil {
                if let previous = previousMetadata?[other] { metadata[other] = previous }
            }
            return
        }
        let folded = fold(look, sessionID: sessionID, chunkStarts: chunkStarts, meetingStart: meetingStart)
        if look.journalExists || folded.screenshots != nil || folded.marks != nil {
            if let screenshots = folded.screenshots { metadata[key] = screenshots }
            if let marks = folded.marks { metadata[marksKey] = marks }
        }
        if let trigger = folded.startTrigger { metadata[startTriggerKey] = trigger }
        if metadata[startTriggerKey] == nil, let previous = previousMetadata?[startTriggerKey] { metadata[startTriggerKey] = previous }
        if metadata[key] == nil, let previous = previousMetadata?[key] { metadata[key] = previous }
        if metadata[marksKey] == nil, let previous = previousMetadata?[marksKey] { metadata[marksKey] = previous }
    }

    /// `data` (a transcript about to be written) with the screenshot blocks the transcript at `url` holds, for the ones it
    /// lacks: finalize's write when its look at the folder did not answer, so a re-run never drops them. `data` unchanged
    /// when there is no file there, it holds none, or either does not parse. Blocking: on the write's folder queue.
    public static func carryingBlocks(onDiskAt url: URL, into data: Data) -> Data {
        guard let disk = try? Data(contentsOf: url),
              let old = (try? JSONSerialization.jsonObject(with: disk) as? [String: Any])?["metadata"] as? [String: Any],
              var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return data }
        var metadata = json["metadata"] as? [String: Any] ?? [:]
        var changed = false
        for name in [key, marksKey, startTriggerKey] where metadata[name] == nil {
            if let value = old[name] { metadata[name] = value; changed = true }
        }
        guard changed else { return data }
        json["metadata"] = metadata
        return (try? TranscriptAssembler.encode(json)) ?? data
    }

    /// The journal was there and could not be read at this finalize (it is kept beside the recording, never deleted).
    public static let journalUnreadableKey = "journal_unreadable"

    // MARK: - Reading

    /// One screenshot as the record lists it.
    public struct Item: Equatable, Sendable {
        public let number: Int
        public let file: String
        /// nil when unplaced.
        public let offsetSeconds: Double?
        public let timeSource: String
        public let app: String?
        public let rule: ScreenshotTargetRule?
        public let pixelWidth: Int?
        public let pixelHeight: Int?
        public let bytes: Int?
        public let sha256: String?

        public init(number: Int, file: String, offsetSeconds: Double?, timeSource: String, app: String?,
                    rule: ScreenshotTargetRule?, pixelWidth: Int?, pixelHeight: Int?, bytes: Int?, sha256: String?) {
            self.number = number
            self.file = file
            self.offsetSeconds = offsetSeconds
            self.timeSource = timeSource
            self.app = app
            self.rule = rule
            self.pixelWidth = pixelWidth
            self.pixelHeight = pixelHeight
            self.bytes = bytes
            self.sha256 = sha256
        }

        /// "Zoom" for `us.zoom.xos`; "other app" when no meeting family has it; nil for a display.
        public var appDisplayName: String? {
            guard let app else { return nil }
            return MeetingApps.classify(bundleID: app)?.displayName ?? MeetingScreenshot.otherApp
        }
    }

    public struct Refused: Equatable, Sendable {
        public let offsetSeconds: Double?
        public let reason: ScreenshotRefusalReason
        /// The presses the entry stands for (a minute's refusals of one reason are one entry).
        public var count: Int = 1
    }

    public struct Mark: Equatable, Sendable {
        public let number: Int
        public let offsetSeconds: Double?
    }

    public struct Record: Equatable, Sendable {
        public var items: [Item] = []
        public var refused: [Refused] = []
        public var marks: [Mark] = []

        public var isEmpty: Bool { items.isEmpty && refused.isEmpty && marks.isEmpty }
    }

    /// What `metadata` says, read tolerantly: an item missing its number or file is skipped, never the block.
    public static func read(_ metadata: [String: Any]?) -> Record {
        var record = Record()
        let block = metadata?[key] as? [String: Any]
        for raw in (block?["items"] as? [Any]) ?? [] {
            guard let o = raw as? [String: Any], let n = intValue(o["n"]), let file = o["file"] as? String else { continue }
            let pixels = (o["pixels"] as? [Any])?.compactMap(intValue)
            record.items.append(Item(number: n, file: file, offsetSeconds: doubleValue(o["offset_seconds"]),
                                     timeSource: (o["time_source"] as? String) ?? "clock", app: o["app"] as? String,
                                     rule: (o["rule"] as? String).flatMap(ScreenshotTargetRule.init(rawValue:)),
                                     pixelWidth: pixels?.count == 2 ? pixels?[0] : nil,
                                     pixelHeight: pixels?.count == 2 ? pixels?[1] : nil,
                                     bytes: intValue(o["bytes"]), sha256: o["sha256"] as? String))
        }
        for raw in (block?["refused"] as? [Any]) ?? [] {
            guard let o = raw as? [String: Any], let reason = o["reason"] as? String else { continue }
            record.refused.append(Refused(offsetSeconds: doubleValue(o["offset_seconds"]),
                                          reason: ScreenshotRefusalReason(rawValue: reason) ?? .captureFailed,
                                          count: max(1, intValue(o["count"]) ?? 1)))
        }
        for raw in (metadata?[marksKey] as? [Any]) ?? [] {
            guard let o = raw as? [String: Any], let n = intValue(o["n"]) else { continue }
            record.marks.append(Mark(number: n, offsetSeconds: doubleValue(o["offset_seconds"])))
        }
        return record
    }

    // MARK: - A session rename

    /// `items[].file` following a rename, as `audio_files` does (`SessionRenamer.updatedTranscript`).
    static func renamed(_ metadata: inout [String: Any], name: (String) -> String) {
        guard var block = metadata[key] as? [String: Any], let items = block["items"] as? [Any] else { return }
        block["items"] = items.map { raw -> Any in
            guard var item = raw as? [String: Any], let file = item["file"] as? String else { return raw }
            item["file"] = name(file)
            return item
        }
        metadata[key] = block
    }

    // MARK: - Helpers

    private static func rounded(_ value: Double) -> Double { (value * 1000).rounded() / 1000 }

    static func intValue(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue.rounded() == number.doubleValue,
              abs(number.doubleValue) < 1e12 else { return nil }
        return number.intValue
    }

    static func doubleValue(_ raw: Any?) -> Double? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite
        else { return nil }
        return number.doubleValue
    }
}

extension CaptureQualityNotice {
    /// The completion notice's screenshot line (#209, §3.5): "3 screenshots", "1 screenshot not taken (Screen Recording
    /// was off)"; nil for a recording without any. The reason named is the most common one.
    public static func screenshotLine(json root: [String: Any]) -> String? {
        let record = ScreenshotMetadata.read(root["metadata"] as? [String: Any])
        var parts: [String] = []
        if !record.items.isEmpty { parts.append("\(record.items.count) screenshot\(record.items.count == 1 ? "" : "s")") }
        if !record.refused.isEmpty {
            let counts = Dictionary(grouping: record.refused, by: \.reason).mapValues { $0.reduce(0) { $0 + $1.count } }
            let reason = counts.max { $0.value == $1.value ? $0.key.rawValue > $1.key.rawValue : $0.value < $1.value }!.key
            let total = counts.values.reduce(0, +)
            parts.append("\(total) screenshot\(total == 1 ? "" : "s") not taken (\(reason.recordPhrase))")
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    public static func screenshotLine(inTranscriptAt url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return screenshotLine(json: root)
    }
}
