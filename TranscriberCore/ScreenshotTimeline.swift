import Foundation

/// A screenshot's (or a marked moment's) place on the transcript's timeline (§4), pure.
///
/// Lines are placed at `(chunk.startTime − meetingStart) + segment.start` (`TranscriptMerger.merge`). A shot is stored
/// relative to its own chunk's start (`chunk`, `chunk_offset_seconds`) and placed by the same formula with the same
/// chunk start, so it lines up with the words exactly as well as the words line up with each other, and a relaunch that
/// re-anchors the rotator's clock cannot move it.
public enum ScreenshotTimeline {

    public enum Placement: Equatable, Sendable {
        /// Seconds from the meeting's start, by the rotator's clock.
        case clock(Double)
        /// The chunk it was taken in was never processed (lost to a crash): no start to place it from.
        case unplaced
    }

    /// `chunkStarts`: each processed chunk's `startTime` by index, as the merger reads it.
    public static func place(chunk: Int, chunkOffsetSeconds: Double, chunkStarts: [Int: Date], meetingStart: Date) -> Placement {
        guard let start = chunkStarts[chunk], chunkOffsetSeconds.isFinite else { return .unplaced }
        return .clock(start.timeIntervalSince(meetingStart) + max(0, chunkOffsetSeconds))
    }

    /// The chunk starts of `chunks`, by index: what `place` takes.
    public static func chunkStarts(_ chunks: [ProcessedChunk]) -> [Int: Date] {
        var starts: [Int: Date] = [:]
        for chunk in chunks { starts[chunk.index] = chunk.startTime }
        return starts
    }
}

/// The transcript line a screenshot belongs to, computed when read, never stored (§6.4): a re-detect relabels lines and
/// hidden flags change, so a stored ordinal would go stale.
public enum ScreenshotPlacement {

    public struct Line: Equatable, Sendable {
        public let ordinal: Int
        public let start: Double
        public let end: Double
        /// Hidden as echo, noise or a repeat: never a shot's line.
        public let hidden: Bool

        public init(ordinal: Int, start: Double, end: Double, hidden: Bool) {
            self.ordinal = ordinal
            self.start = start
            self.end = end
            self.hidden = hidden
        }
    }

    /// The visible line whose span holds `offset` (the earliest such when lines overlap), else the last visible line that
    /// starts before it; nil before the first visible line (or with none).
    public static func line(at offset: Double, in lines: [Line]) -> Int? {
        guard offset.isFinite else { return nil }
        let visible = lines.filter { !$0.hidden }.sorted { ($0.start, $0.ordinal) < ($1.start, $1.ordinal) }
        if let holding = visible.first(where: { $0.start <= offset && offset < max($0.end, $0.start) }) {
            return holding.ordinal
        }
        return visible.last(where: { $0.start <= offset })?.ordinal
    }
}

/// `00:12:34` for a timeline offset: the transcript's own line-time format.
public enum ScreenshotTime {
    public static func string(_ seconds: Double) -> String {
        let s = seconds.isFinite ? Int(min(max(0, seconds), 3_600_000_000)) : 0
        return String(format: "%02d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }
}
