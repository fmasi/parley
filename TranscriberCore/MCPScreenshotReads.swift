import CoreGraphics
import Foundation

/// `get_screenshots` (#209, spec §7.1): which images an agent is given and how, pure where it can be.
///
/// - The path is built lexically: the index's recordings folder, the meeting's day folder, and a file name that must be
///   exactly `<session id>.shot-<digits>.heic` (a `/`, `..` or another session's id from a tampered transcript is refused).
/// - The file is opened `O_NOFOLLOW` (a symbolic link is refused), never over 32 MB, on a `FolderReads` of its own,
///   bounded at 10 s.
/// - Its SHA-256 must be the record's: a file changed since it was taken is not served (`cut: changed_since_taken`).
/// - Served as JPEG (≤ 1568 px, quality 0.7, no metadata). At most 4 images and 1.5 MB of image bytes per answer: an
///   image that would pass the cap ends the page (`next_from`), and a single image over it is re-encoded smaller once,
///   then left out (`cut: too_large`).
/// - Never sent: the file's name or path, its digest, a window title (none is stored), EXIF/HEIC metadata.
public enum MCPScreenshotReads {
    public static let maxFileBytes = 32 * 1024 * 1024
    public static let maxImagesPerAnswer = 4
    public static let maxImageBytesPerAnswer = 1_500_000
    static let readSeconds: Double = 10
    /// The one smaller try for an image over the byte cap.
    static let smallerLongEdge = 1024
    static let smallerQuality = 0.5

    /// The file calls the read makes, so a refused link, a tampered name and a slow share can be tested.
    public struct Files: Sendable {
        /// The file's bytes, or nil when it is missing, not a regular file, a symbolic link or over `maxFileBytes`.
        public var read: @Sendable (URL) async -> ReadResult

        public init(read: @escaping @Sendable (URL) async -> ReadResult) { self.read = read }

        public static var disk: Files {
            let reads = FolderReads(label: "eu.fmasi.parley.mcp-screenshot-reads")
            return Files { url in
                await reads.read("mcp: screenshot", folder: url.deletingLastPathComponent().path, key: url.path,
                                 seconds: readSeconds) { readNoFollow(url) } ?? .notAnswering
            }
        }
    }

    public enum ReadResult: Equatable, Sendable {
        case data(Data)
        case missing
        case refused
        case notAnswering
    }

    /// `<root>/<day>/<file>`, or nil when `file` is not exactly one of the meeting's image names.
    public static func path(root: URL, key: MeetingKey, file: String) -> URL? {
        guard ScreenshotFiles.imageNumber(file, sessionID: key.sessionId) != nil else { return nil }
        return root.appendingPathComponent(key.day, isDirectory: true).appendingPathComponent(file, isDirectory: false)
    }

    static func readNoFollow(_ url: URL) -> ReadResult {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return errno == ENOENT ? .missing : .refused }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= off_t(maxFileBytes) else { return .refused }
        var data = Data(count: Int(info.st_size))
        let count = data.count
        let read = data.withUnsafeMutableBytes { buffer -> Int in
            var offset = 0
            while offset < count {
                let n = Darwin.read(fd, buffer.baseAddress! + offset, count - offset)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { break }
                offset += n
            }
            return offset
        }
        return read == count ? .data(data) : .refused
    }

    /// One image to send.
    public struct Image: Equatable, Sendable {
        public let jpeg: Data
        public let width: Int
        public let height: Int
    }

    public struct Page: Equatable, Sendable {
        /// Per screenshot asked for, in order, the JSON the agent gets.
        public var rows: [Row] = []
        public var images: [Image] = []
        public var nextFrom: Int?
    }

    public struct Row: Equatable, Sendable {
        public let shot: MeetingScreenshot
        /// The served size; nil when no image was served for it.
        public let served: (width: Int, height: Int)?
        /// Why no image: `missing`, `changed_since_taken`, `too_large`, `not_readable`, `folder_not_answering`.
        public let cut: String?

        public static func == (a: Row, b: Row) -> Bool {
            a.shot == b.shot && a.served?.width == b.served?.width && a.served?.height == b.served?.height && a.cut == b.cut
        }
    }

    /// The page of `shots` from number `from` on, at most `limit` (≤ 4), within the byte cap.
    public static func page(_ shots: [MeetingScreenshot], key: MeetingKey, root: URL?, from: Int, limit: Int,
                            files: Files) async -> Page {
        let wanted = shots.sorted { $0.number < $1.number }.filter { $0.number >= from }
        var page = Page()
        var bytes = 0
        let cap = min(max(1, limit), maxImagesPerAnswer)
        for shot in wanted {
            guard page.rows.count < cap else {
                page.nextFrom = shot.number
                break
            }
            guard let root, let url = path(root: root, key: key, file: shot.file) else {
                page.rows.append(Row(shot: shot, served: nil, cut: "not_readable"))
                continue
            }
            let data: Data
            switch await files.read(url) {
            case .data(let read): data = read
            case .missing: page.rows.append(Row(shot: shot, served: nil, cut: "missing")); continue
            case .refused: page.rows.append(Row(shot: shot, served: nil, cut: "not_readable")); continue
            case .notAnswering: page.rows.append(Row(shot: shot, served: nil, cut: "folder_not_answering")); continue
            }
            guard let sha = shot.sha256, ScreenshotEncoder.sha256(data) == sha else {
                page.rows.append(Row(shot: shot, served: nil, cut: "changed_since_taken"))
                continue
            }
            guard var image = try? ScreenshotEncoder.jpeg(fromStored: data) else {
                page.rows.append(Row(shot: shot, served: nil, cut: "not_readable"))
                continue
            }
            if image.data.count > maxImageBytesPerAnswer {
                guard let smaller = try? ScreenshotEncoder.jpeg(fromStored: data, maxLongEdge: smallerLongEdge,
                                                                 quality: smallerQuality),
                      smaller.data.count <= maxImageBytesPerAnswer else {
                    page.rows.append(Row(shot: shot, served: nil, cut: "too_large"))
                    continue
                }
                image = smaller
            }
            // An image that would pass the answer's byte cap ends the page; the first always fits (checked above).
            if bytes + image.data.count > maxImageBytesPerAnswer, !page.images.isEmpty {
                page.nextFrom = shot.number
                break
            }
            bytes += image.data.count
            page.images.append(Image(jpeg: image.data, width: image.pixelWidth, height: image.pixelHeight))
            page.rows.append(Row(shot: shot, served: (image.pixelWidth, image.pixelHeight), cut: nil))
        }
        return page
    }
}

/// The Meetings window's thumbnails (#209): the same lexical path and `O_NOFOLLOW` read as the agent's, bounded on the
/// window's own reader, decoded small. A file missing or changed since it was taken is said, never shown as something
/// else.
public enum ScreenshotThumbnails {
    public enum Result {
        case image(CGImage)
        case missing
        case changed
        case unreadable
    }

    private static let reads = FolderReads(label: "eu.fmasi.parley.library-window-shots")

    public static func load(_ shot: MeetingScreenshot, key: MeetingKey, root: URL, maxPixelSize: Int = 480) async -> Result {
        guard let url = MCPScreenshotReads.path(root: root, key: key, file: shot.file) else { return .unreadable }
        let read = await reads.read("library: screenshot", folder: url.deletingLastPathComponent().path, key: url.path,
                                    seconds: MCPScreenshotReads.readSeconds) { () -> Result in
            switch MCPScreenshotReads.readNoFollow(url) {
            case .missing: return .missing
            case .refused, .notAnswering: return .unreadable
            case .data(let data):
                if let sha = shot.sha256, ScreenshotEncoder.sha256(data) != sha { return .changed }
                return ScreenshotEncoder.thumbnail(fromStored: data, maxPixelSize: maxPixelSize).map(Result.image) ?? .unreadable
            }
        }
        return read ?? .unreadable
    }

    /// The file itself, for Quick Look and Reveal in Finder (a user's click, on this Mac).
    public static func fileURL(_ shot: MeetingScreenshot, key: MeetingKey, root: URL) -> URL? {
        MCPScreenshotReads.path(root: root, key: key, file: shot.file)
    }
}
