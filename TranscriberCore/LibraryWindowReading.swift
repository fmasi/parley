import Foundation

/// A `.json` in a day folder that is not named like a recording (`HHMMSS[-name].json`, `LibraryReconcile.skipped`): the
/// library cannot key it (#152), so it is never read as a meeting — and never silently dropped either. The index lists
/// it; the Meetings window shows it.
public struct LibrarySkippedFile: Equatable, Hashable, Sendable {
    /// The day folder's name.
    public let day: String
    /// The file's name in it.
    public let name: String

    public init(day: String, name: String) {
        self.day = day
        self.name = name
    }

    /// `<day>/<name>`, under the recordings folder.
    public var relativePath: String { "\(day)/\(name)" }

    public func url(in root: URL) -> URL {
        root.appendingPathComponent(day, isDirectory: true).appendingPathComponent(name, isDirectory: false)
    }
}

/// The library as the Meetings window reads it: `MeetingLibraryReading`, and the files the index skipped. A protocol of
/// the window's own, so the reading contract the MCP server shares stays as it is.
public protocol LibraryWindowReading: MeetingLibraryReading {
    /// The files in day folders the index could not key, oldest day first.
    func skipped() async throws -> [LibrarySkippedFile]
}

extension LibraryReader: LibraryWindowReading {
    public func skipped() async throws -> [LibrarySkippedFile] { try await read { try $0.skipped() } }
}
