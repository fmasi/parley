import Foundation

/// The session's screenshot journal while it records (§6.1): `<id>.shots.jsonl`, one JSON line per shot, refused press
/// or marked moment, appended by one writer, read at finalize and folded into `metadata.screenshots` / `metadata.marks`.
///
/// A shot's line is appended only AFTER its image was renamed into place, so a line never names an image that is not
/// there (an image with no line, a crash between the two, is found by its name at finalize). Lines are written whole
/// (`O_APPEND`, one write loop under `flock`), a torn last line is closed with a newline first, then `fsync`ed.
public enum ScreenshotJournal {
    public static let version = 1

    public enum Entry: Equatable, Sendable {
        case shot(Shot)
        case refused(Refusal)
        case mark(Mark)
        /// How the recording began (`metadata.start_trigger`): one line at the capture's start. A resumed session writes
        /// another; the first stands.
        case start(RecordingStartTrigger)
    }

    public struct Shot: Equatable, Sendable {
        public let number: Int
        public let reading: ScreenshotClockReading
        public let trigger: ScreenshotTrigger
        public let rule: ScreenshotTargetRule
        public let app: String?
        public let image: ScreenshotImageFacts

        public init(number: Int, reading: ScreenshotClockReading, trigger: ScreenshotTrigger, rule: ScreenshotTargetRule,
                    app: String?, image: ScreenshotImageFacts) {
            self.number = number
            self.reading = reading
            self.trigger = trigger
            self.rule = rule
            self.app = app
            self.image = image
        }
    }

    public struct Refusal: Equatable, Sendable {
        public let reason: ScreenshotRefusalReason
        public let chunk: Int
        public let chunkOffsetSeconds: Double
        public let trigger: ScreenshotTrigger
        /// How many presses this line stands for: 1, or the rest of a minute's presses refused for the same reason
        /// (`ScreenshotTaker.refusalWindowSeconds`), placed at the last of them.
        public let count: Int

        public init(reason: ScreenshotRefusalReason, chunk: Int, chunkOffsetSeconds: Double, trigger: ScreenshotTrigger,
                    count: Int = 1) {
            self.reason = reason
            self.chunk = chunk
            self.chunkOffsetSeconds = chunkOffsetSeconds
            self.trigger = trigger
            self.count = max(1, count)
        }
    }

    public struct Mark: Equatable, Sendable {
        public let number: Int
        public let chunk: Int
        public let chunkOffsetSeconds: Double
        public let trigger: ScreenshotTrigger

        public init(number: Int, chunk: Int, chunkOffsetSeconds: Double, trigger: ScreenshotTrigger) {
            self.number = number
            self.chunk = chunk
            self.chunkOffsetSeconds = chunkOffsetSeconds
            self.trigger = trigger
        }
    }

    // MARK: - Lines

    /// The journal line of `entry`, newline included. Keys sorted, so a line is stable byte for byte.
    public static func line(_ entry: Entry) -> Data {
        var object: [String: Any] = ["v": version]
        switch entry {
        case .shot(let shot):
            object["n"] = shot.number
            object["file"] = shot.image.file
            object["chunk"] = shot.reading.chunk
            object["chunk_offset_seconds"] = rounded(shot.reading.chunkOffsetSeconds)
            object["captured_at"] = isoMillis(shot.reading.capturedAt)
            object["trigger"] = shot.trigger.rawValue
            object["rule"] = shot.rule.rawValue
            if let app = shot.app { object["app"] = app }
            object["pixels"] = [shot.image.pixelWidth, shot.image.pixelHeight]
            object["bytes"] = shot.image.bytes
            object["sha256"] = shot.image.sha256
            object["format"] = shot.image.format
        case .refused(let refusal):
            object["refused"] = refusal.reason.rawValue
            object["chunk"] = refusal.chunk
            object["chunk_offset_seconds"] = rounded(refusal.chunkOffsetSeconds)
            object["trigger"] = refusal.trigger.rawValue
            if refusal.count > 1 { object["count"] = refusal.count }
        case .mark(let mark):
            object["kind"] = "mark"
            object["n"] = mark.number
            object["chunk"] = mark.chunk
            object["chunk_offset_seconds"] = rounded(mark.chunkOffsetSeconds)
            object["trigger"] = mark.trigger.rawValue
        case .start(let trigger):
            object["kind"] = "start"
            object["trigger"] = trigger.rawValue
        }
        var data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        data.append(0x0A)
        return data
    }

    /// What a journal held.
    public struct Contents: Equatable, Sendable {
        public var entries: [Entry] = []
        /// Lines that are not JSON objects or lack what their kind needs (a torn last line, a damaged one): skipped.
        public var skipped = 0
        /// Lines of another version: kept aside, whole, never interpreted.
        public var keptAside: [String] = []

        public init(entries: [Entry] = [], skipped: Int = 0, keptAside: [String] = []) {
            self.entries = entries
            self.skipped = skipped
            self.keptAside = keptAside
        }
    }

    public static func parse(_ data: Data) -> Contents {
        var contents = Contents()
        for raw in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            let lineData = Data(raw)
            guard let object = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else {
                contents.skipped += 1
                continue
            }
            guard (object["v"] as? NSNumber)?.intValue == version, isInteger(object["v"]) else {
                contents.keptAside.append(String(decoding: lineData, as: UTF8.self))
                continue
            }
            if let entry = entry(object) { contents.entries.append(entry) } else { contents.skipped += 1 }
        }
        return contents
    }

    private static func entry(_ o: [String: Any]) -> Entry? {
        if o["kind"] as? String == "start" {
            return (o["trigger"] as? String).flatMap(RecordingStartTrigger.init(rawValue:)).map(Entry.start)
        }
        guard let chunk = int(o["chunk"]), chunk >= 0, let offset = number(o["chunk_offset_seconds"]), offset >= 0 else {
            return nil
        }
        let trigger = (o["trigger"] as? String).flatMap(ScreenshotTrigger.init(rawValue:)) ?? .hotkey
        if let reason = o["refused"] as? String {
            // A reason this build does not know is still a press that saved nothing: kept as a capture failure.
            let known = ScreenshotRefusalReason(rawValue: reason) ?? .captureFailed
            return .refused(Refusal(reason: known, chunk: chunk, chunkOffsetSeconds: offset, trigger: trigger,
                                    count: int(o["count"]) ?? 1))
        }
        if o["kind"] as? String == "mark" {
            guard let n = int(o["n"]), n >= 1 else { return nil }
            return .mark(Mark(number: n, chunk: chunk, chunkOffsetSeconds: offset, trigger: trigger))
        }
        guard let n = int(o["n"]), n >= 1, let file = o["file"] as? String, !file.isEmpty,
              let pixels = o["pixels"] as? [Any], pixels.count == 2, let w = int(pixels[0]), let h = int(pixels[1]),
              let bytes = int(o["bytes"]), let sha = o["sha256"] as? String else { return nil }
        let rule = (o["rule"] as? String).flatMap(ScreenshotTargetRule.init(rawValue:)) ?? .pointer
        let capturedAt = (o["captured_at"] as? String).flatMap(parseISOMillis) ?? Date(timeIntervalSince1970: 0)
        return .shot(Shot(number: n, reading: ScreenshotClockReading(chunk: chunk, chunkOffsetSeconds: offset, capturedAt: capturedAt),
                          trigger: trigger, rule: rule, app: o["app"] as? String,
                          image: ScreenshotImageFacts(file: file, pixelWidth: w, pixelHeight: h, bytes: bytes, sha256: sha,
                                                      format: (o["format"] as? String) ?? "heic")))
    }

    // MARK: - IO

    /// The file calls the journal makes, so a failing append can be tested.
    public struct IO: Sendable {
        public var append: @Sendable (URL, Data) throws -> Void
        public var read: @Sendable (URL) throws -> Data?

        public init(append: @escaping @Sendable (URL, Data) throws -> Void, read: @escaping @Sendable (URL) throws -> Data?) {
            self.append = append
            self.read = read
        }

        public static let disk = IO(append: { try DurableLineAppend.append($1, to: $0) }, read: { url in
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return try Data(contentsOf: url)
        })
    }

    public static func append(_ entry: Entry, to journal: URL, io: IO = .disk) throws {
        try io.append(journal, line(entry))
    }

    /// The journal's contents; empty when there is no journal.
    public static func read(_ journal: URL, io: IO = .disk) throws -> Contents {
        guard let data = try io.read(journal) else { return Contents() }
        return parse(data)
    }

    // MARK: - Helpers

    private static func rounded(_ value: Double) -> Double { (value * 1000).rounded() / 1000 }

    private static func isInteger(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
        return number.doubleValue.rounded() == number.doubleValue
    }

    private static func int(_ value: Any?) -> Int? {
        guard isInteger(value), let number = value as? NSNumber, abs(number.doubleValue) < 1e12 else { return nil }
        return number.intValue
    }

    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite
        else { return nil }
        return number.doubleValue
    }

    static func isoMillis(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }

    static func parseISOMillis(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}

/// One whole line appended durably: `O_APPEND | O_NOFOLLOW`, under `flock`, a torn last line closed first, a short write
/// continued, then `F_FULLFSYNC` (else `fsync`). The `AgentAccessLog` pattern, for the screenshot journal.
enum DurableLineAppend {
    struct Failed: Error, Equatable {
        let step: String
        let errno: Int32
    }

    static func append(_ line: Data, to url: URL) throws {
        var line = line
        let fd = open(url.path, O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failed(step: "open", errno: errno) }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else { throw Failed(step: "lock", errno: errno) }
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Failed(step: "stat", errno: errno) }
        if info.st_size > 0 {
            var last: UInt8 = 0
            guard pread(fd, &last, 1, off_t(info.st_size) - 1) == 1 else { throw Failed(step: "read", errno: errno) }
            if last != 0x0A { line.insert(0x0A, at: line.startIndex) }
        }
        try line.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(fd, buffer.baseAddress.map { $0 + offset }, buffer.count - offset)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { throw Failed(step: "write", errno: written < 0 ? errno : 0) }
                offset += written
            }
        }
        if fcntl(fd, F_FULLFSYNC) != 0, fsync(fd) != 0 { throw Failed(step: "sync", errno: errno) }
    }
}
