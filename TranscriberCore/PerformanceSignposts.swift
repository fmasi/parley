import os

/// `os_signpost` intervals around Parley's expensive stages, for Instruments (docs/profiling.md): subsystem
/// `eu.fmasi.parley`, category `performance`. Each costs about one log line, a handful per chunk; none is emitted per
/// audio buffer, and the capture helper emits none.
///
/// Privacy: an interval carries its stage's static name and, at most, a count (a chunk index, seconds of audio) marked
/// `.public`. Never a name, a path, a label or any text of a meeting.
public enum PerformanceSignposts {
    public static let signposter = OSSignposter(subsystem: "eu.fmasi.parley", category: "performance")

    /// The stage names, in one place, so a trace's lanes read the same everywhere.
    public enum Stage {
        public static let chunk: StaticString = "chunk"
        public static let transcribe: StaticString = "transcribe"
        public static let diarize: StaticString = "diarize"
        public static let vad: StaticString = "vad"
        public static let echoCancel: StaticString = "echo-cancel"
        public static let farEndLift: StaticString = "far-end-lift"
        public static let archive: StaticString = "archive"
        public static let finalize: StaticString = "finalize"
        public static let redetectDecode: StaticString = "redetect-decode"
        public static let redetectPrepare: StaticString = "redetect-prepare"
        public static let redetectCluster: StaticString = "redetect-cluster"
        public static let redetectDiarize: StaticString = "redetect-diarize"
        public static let libraryPass: StaticString = "library-pass"
        public static let summary: StaticString = "summary"
    }

    /// Runs `body` inside an interval named `name`; `count` (a chunk index, a number of files) goes with its start.
    public static func interval<T>(_ name: StaticString, count: Int? = nil, _ body: () async throws -> T) async rethrows -> T {
        let state = begin(name, count: count)
        defer { signposter.endInterval(name, state) }
        return try await body()
    }

    /// The synchronous form.
    public static func interval<T>(_ name: StaticString, count: Int? = nil, _ body: () throws -> T) rethrows -> T {
        let state = begin(name, count: count)
        defer { signposter.endInterval(name, state) }
        return try body()
    }

    /// Starts an interval by hand, for a stage that does not fit in a closure; `end` it with the same name.
    public static func begin(_ name: StaticString, count: Int? = nil) -> OSSignpostIntervalState {
        let id = signposter.makeSignpostID()
        if let count {
            return signposter.beginInterval(name, id: id, "\(count, privacy: .public)")
        }
        return signposter.beginInterval(name, id: id)
    }

    public static func end(_ name: StaticString, _ state: OSSignpostIntervalState) {
        signposter.endInterval(name, state)
    }
}
