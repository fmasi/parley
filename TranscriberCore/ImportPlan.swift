import Foundation

/// Transcribing an existing audio or video file from the app ("Transcribe a File…"): the pure decisions.
/// The I/O (probe, audio extraction, the run) is `ImportedRecording`; the lifecycle is
/// `RecordingCoordinator.importRecording(from:)`.
///
/// The output is a normal Parley recording: `<recordings>/<yyyy-MM-dd>/HHmmss-<file name>.json` (+ `.txt`/`.srt`) and a
/// stereo `.m4a` archive in Parley's layout (L = mic, R = system). The day folder and the time are the IMPORT's, not
/// the file's: a file's creation date is whatever the last copy, download or AirDrop made it, so it would file a meeting
/// under a day it never happened on, silently; the import time is true, and puts the recording at the top of the
/// picker, where the user looks next. The file's own dates are kept in the transcript (`metadata.import`).
public enum ImportMode: String, Sendable, Equatable {
    /// Any audio or video: its audio mixed to one stream, transcribed and diarized as the remote ("system") side —
    /// exactly what a recording with no mic stream is. Never guessed into two sides.
    case singleStream = "single_stream"
    /// A Parley archive (stereo AAC `.m4a` named like one, `HHmmss[-name].m4a`): L = mic, R = system, split back into
    /// the two streams it was recorded as.
    case parleyArchive = "parley_archive"

    /// The mode for a file, from its name and its first audio track's format. Only a file that looks like a Parley
    /// archive in every respect is split: a stereo podcast or interview split into "you" and "them" would be a silent
    /// wrong answer, while mixing a Parley archive's two sides would only lose the side labels.
    public static func decide(fileName: String, channelCount: Int?, isAAC: Bool) -> ImportMode {
        guard isAAC, channelCount == 2, StorageManager.isArchiveName(fileName.lowercasedExtension(".m4a")) else {
            return .singleStream
        }
        return .parleyArchive
    }
}

/// Where an imported file goes and what it is called. Pure: the caller lists the day folder.
public struct ImportPlan: Sendable, Equatable {
    public let source: URL
    public let dayFolder: URL
    /// The session id: `HHmmss-<name>` (`HHmmss-Imported` when the file's name leaves nothing).
    public let baseName: String
    public let mode: ImportMode

    /// The extensions the open panel offers. Anything AVFoundation reads is accepted when dropped; these are the
    /// common ones.
    public static let offeredExtensions = ["wav", "m4a", "mp3", "aac", "caf", "aif", "aiff", "mp4", "mov", "m4v"]

    /// The day folder's name and the time prefix for `now`, as a recording started then would have them.
    public static func dayAndTime(_ now: Date) -> (day: String, time: String) {
        let day = DateFormatter(), time = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX"); time.locale = day.locale
        day.dateFormat = "yyyy-MM-dd"; time.dateFormat = "HHmmss"
        return (day.string(from: now), time.string(from: now))
    }

    /// The recording's name from the file's: its stem, sanitized as a typed session name is. A Parley archive's own
    /// time prefix and chunk suffix are dropped (`101500-standup-3.m4a` → `standup`). A trailing `-<digits>` on any other
    /// name becomes ` <digits>`: left as it is, every part of Parley that strips a segment suffix (`stripSegmentSuffix`)
    /// would read `Interview-2` as segment 2 of `Interview`.
    public static func recordingName(fileName: String, mode: ImportMode) -> String {
        var stem = (fileName as NSString).deletingPathExtension
        if mode == .parleyArchive {
            stem = String(stem.dropFirst(6))
            if stem.hasPrefix("-") { stem.removeFirst() }
            stem = stem.replacingOccurrences(of: #"-\d+$"#, with: "", options: .regularExpression)
        } else {
            stem = stem.replacingOccurrences(of: #"-(\d+)$"#, with: " $1", options: .regularExpression)
        }
        return sanitizeFilename(stem).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether `baseName` is taken in a folder holding `existingNames`: any file of that session (`<base>.json`,
    /// `<base>.m4a`, `<base>-2.m4a`, `<base>_mic.wav`, `<base>-summary.md`, …).
    public static func isTaken(_ baseName: String, in existingNames: [String]) -> Bool {
        existingNames.contains { name in
            name == baseName || name.hasPrefix(baseName + ".") || name.hasPrefix(baseName + "-") || name.hasPrefix(baseName + "_")
        }
    }

    /// The plan for importing `source` at `now`. `existingNames`: the day folder's entries (empty when it does not exist
    /// yet). A name already taken there — the same file imported twice in one second — gets " 2", " 3", … after it.
    public static func make(source: URL, recordingRoot: URL, now: Date, mode: ImportMode, existingNames: [String]) -> ImportPlan {
        let (day, time) = dayAndTime(now)
        let name = recordingName(fileName: source.lastPathComponent, mode: mode)
        // Room for " NN" after the name, and every file named from the session fits in 255 bytes (as `startNaming`).
        // A name that leaves nothing is "Imported": a bare `HHmmss` would collide with the second's recordings, and a
        // numbered one (`HHmmss-2`) would read as a segment.
        let fitted = fittedFilename(name.isEmpty ? "Imported" : name, maxBytes: maxSessionIdBytes - time.utf8.count - 1 - 4)
        func base(_ n: Int) -> String { n == 1 ? "\(time)-\(fitted)" : "\(time)-\(fitted) \(n)" }
        var n = 1
        while isTaken(base(n), in: existingNames), n < 999 { n += 1 }
        return ImportPlan(source: source, dayFolder: recordingRoot.appendingPathComponent(day, isDirectory: true),
                          baseName: base(n), mode: mode)
    }

    /// The import's work files in the day folder: the streams the pipeline transcribes (`<base>.wav`, and for an archive
    /// `<base>_mic.wav`, the names a recording's single-file pair has), archived to `<base>.m4a` afterwards.
    public var systemWAV: URL { dayFolder.appendingPathComponent(baseName + ".wav") }
    public var micWAV: URL { dayFolder.appendingPathComponent(baseName + "_mic.wav") }
    public var archive: URL { dayFolder.appendingPathComponent(baseName + ".m4a") }
    public var transcript: URL { dayFolder.appendingPathComponent(baseName + ".json") }
}

/// Whether "Transcribe a File…" can start now, and if not, the one line the menu says why.
public enum ImportAvailability {
    public static func blockedReason(isRecording: Bool, isTranscribing: Bool, startInFlight: Bool, recoveryRunning: Bool) -> String? {
        if isRecording || startInFlight { return "Not while recording" }
        if isTranscribing { return "Wait until the current transcription finishes" }
        if recoveryRunning { return "Wait until the previous recording is recovered" }
        return nil
    }
}

/// Why an import was refused or failed: every message names the file and what to do.
public enum ImportError: LocalizedError, Equatable {
    case notFound(String)
    case unreadable(String, reason: String)
    case noAudioTrack(String)
    case emptyAudio(String)
    case busy(String)

    public var errorDescription: String? {
        switch self {
        case .notFound(let name): return "“\(name)” could not be found."
        case .unreadable(let name, let reason): return "“\(name)” could not be read as audio or video (\(reason))."
        case .noAudioTrack(let name): return "“\(name)” has no audio track, so there is nothing to transcribe."
        case .emptyAudio(let name): return "“\(name)” has an audio track with no sound in it, so there is nothing to transcribe."
        case .busy(let reason): return "A file can't be transcribed right now: \(reason.prefix(1).lowercased() + reason.dropFirst())."
        }
    }
}

private extension String {
    /// The name with a `.M4A`-style extension lower-cased, so `isArchiveName`'s check is case-blind on it.
    func lowercasedExtension(_ ext: String) -> String {
        hasSuffix(ext) || !lowercased().hasSuffix(ext) ? self : String(dropLast(ext.count)) + ext
    }
}
