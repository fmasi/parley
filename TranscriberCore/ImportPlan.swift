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
public enum ImportMode: String, Sendable, Equatable, Codable {
    /// Any audio or video: its audio mixed to one stream, transcribed and diarized as the remote ("system") side —
    /// exactly what a recording with no mic stream is. Never guessed into two sides.
    case singleStream = "single_stream"
    /// A Parley archive (stereo AAC `.m4a` named like one, `HHmmss[-name].m4a`): L = mic, R = system, split back into
    /// the two streams it was recorded as.
    case parleyArchive = "parley_archive"

    /// The mode for a file, from its name and its audio tracks' format. Only a file that looks like a Parley archive in
    /// every respect is split — one stereo AAC track, named like one: a stereo podcast or interview split into "you" and
    /// "them" would be a silent wrong answer, while mixing a Parley archive's two sides would only lose the side labels.
    public static func decide(fileName: String, channelCount: Int?, isAAC: Bool, audioTrackCount: Int = 1) -> ImportMode {
        guard isAAC, channelCount == 2, audioTrackCount == 1,
              StorageManager.isArchiveName(fileName.lowercasedExtension(".m4a")) else {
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
    /// time prefix and chunk suffix are dropped (`101500-standup-3.m4a` → `standup`, `101500-2.m4a` → nothing). Then the
    /// name is made safe as a session id's tail (`segmentSafe`): no `HHmmss-<name>` may read as a segment of another.
    public static func recordingName(fileName: String, mode: ImportMode) -> String {
        var stem = (fileName as NSString).deletingPathExtension
        if mode == .parleyArchive {
            // The chunk suffix is stripped from what follows the time, its hyphen included, before that hyphen goes:
            // `-2` (chunk 2 of an unnamed recording) leaves nothing, never a name "2".
            stem = String(stem.dropFirst(6)).replacingOccurrences(of: #"-\d+$"#, with: "", options: .regularExpression)
            if stem.hasPrefix("-") { stem.removeFirst() }
        }
        return segmentSafe(sanitizeFilename(stem))
    }

    /// A name that no part of Parley stripping a segment suffix (`stripSegmentSuffix`, `-<digits>` at the end) cuts:
    /// trimmed first (`Interview-2 ` ends in `-2` once trimmed), a trailing `-<digits>` made ` <digits>` (`Interview-2`
    /// → `Interview 2`), and a name of digits only given a word (`2024` → `Imported 2024`), since `HHmmss-2024` would
    /// read as segment 2024 of the bare time. Empty stays empty.
    static func segmentSafe(_ name: String) -> String {
        var safe = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"-(\d+)$"#, with: " $1", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !safe.isEmpty, safe.allSatisfy({ $0.isASCII && $0.isNumber }) { safe = "Imported " + safe }
        return safe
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
        // Fitting can cut a name back to a `-<digits>` end, or to digits only: made safe again (never longer: a `-`
        // becomes a space, and a digits-only name that long was already a word).
        let fitted = segmentSafe(fittedFilename(name.isEmpty ? "Imported" : name, maxBytes: maxSessionIdBytes - time.utf8.count - 1 - 4 - 9))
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
    /// `namingRecording`: the naming dialog is open — a Record is about to be committed, and an import started now would
    /// only be stopped by it.
    public static func blockedReason(isRecording: Bool, isTranscribing: Bool, startInFlight: Bool, recoveryRunning: Bool,
                                     namingRecording: Bool = false) -> String? {
        if isRecording || startInFlight { return "Not while recording" }
        if namingRecording { return "Not while a recording is being named" }
        if isTranscribing { return "Wait until the current transcription finishes" }
        if recoveryRunning { return "Wait until the previous recording is recovered" }
        return nil
    }
}

/// What an import's audio may take, checked before anything is written: no file longer than a WAV stream holds (the
/// format's 32-bit sizes: about 12.4 hours at 48 kHz) — written, it would be clamped and transcribed short — and no
/// import onto a disk that cannot hold its streams and archive with a recording's headroom.
public enum ImportLimits {
    /// The longest file Parley imports, in hours (docs/parameters.md). An import goes through the pipeline as ONE run, and
    /// its memory grows with the file (about 1 GB per hour of audio): past this a long file could take the Mac's memory.
    /// Refused before any work starts when the file's length is known, and at the decode otherwise. A chunked import,
    /// which would lift it, is a follow-up.
    public static let maxImportHours: Double = 3

    /// The sample bytes one stream's WAV holds.
    static let streamCapacityBytes = Double(WavFileWriter.maxDataBytes)

    /// The longest file imported at `streamRate` (16-bit mono streams): `maxImportHours`, or less when a WAV of that rate
    /// holds less.
    public static func maxSeconds(streamRate: Double) -> Double {
        min(maxImportHours * 3600, streamCapacityBytes / (streamRate * 2))
    }

    /// The bytes an import of `seconds` writes: its WAV streams (16-bit mono at `streamRate`) and an archive of at most
    /// 256 kbit/s, plus `DiskSpaceCheck`'s headroom.
    public static func bytesNeeded(seconds: Double, streamRate: Double, streams: Int) -> Int {
        Int((seconds * streamRate * 2 * Double(streams) + seconds * 32_000).rounded(.up)) + DiskSpaceCheck.headroomBytes
    }

    /// Why `fileName` can't be imported, nil when it can. Unknown length or free space: not refused here (the write's
    /// own check — frames written against frames decoded, and the disk's errors — still stands).
    public static func refusal(fileName: String, seconds: Double?, mode: ImportMode, sourceRate: Double?, freeBytes: Int?) -> ImportError? {
        guard let seconds, seconds.isFinite, seconds > 0 else { return nil }
        let rate = mode == .parleyArchive ? (sourceRate ?? Double(ImportedRecording.singleStreamRate)) : Double(ImportedRecording.singleStreamRate)
        let longest = maxSeconds(streamRate: rate)
        if seconds > longest { return .tooLong(fileName, hours: seconds / 3600) }
        let needed = bytesNeeded(seconds: seconds, streamRate: rate, streams: mode == .parleyArchive ? 2 : 1)
        if let freeBytes, freeBytes < needed {
            return .notEnoughSpace(fileName, neededMB: needed / 1_000_000, freeMB: max(0, freeBytes) / 1_000_000)
        }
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
    /// Longer than a stream holds; `hours` nil when only the write found it out.
    case tooLong(String, hours: Double?)
    case notEnoughSpace(String, neededMB: Int, freeMB: Int)
    /// The disk refused a write: the import is not kept short.
    case writeFailed(String)
    /// The file (or its drive or share) stopped answering.
    case notAnswering(String)

    /// The longest file Parley transcribes, in hours (single stream, 48 kHz).
    public static var maxHours: Double { ImportLimits.maxImportHours }

    /// A split's failure, said about the user's file.
    init(_ error: AudioSourceResolverError, name: String) {
        switch error {
        case .noAudioFiles: self = .noAudioTrack(name)
        case .decodeFailed(_, let reason): self = .unreadable(name, reason: reason)
        case .writeFailed: self = .writeFailed(name)
        }
    }

    public var errorDescription: String? {
        let most = String(format: "%g", Self.maxHours)
        switch self {
        case .notFound(let name): return "“\(name)” could not be found."
        case .unreadable(let name, let reason): return "“\(name)” could not be read as audio or video (\(reason))."
        case .noAudioTrack(let name): return "“\(name)” has no audio track, so there is nothing to transcribe."
        case .emptyAudio(let name): return "“\(name)” has an audio track with no sound in it, so there is nothing to transcribe."
        case .busy(let reason): return "A file can't be transcribed right now: \(reason.prefix(1).lowercased() + reason.dropFirst())."
        case .tooLong(let name, let hours?):
            return "“\(name)” is \(String(format: "%.1f", hours)) hours long; Parley transcribes files of up to \(most) hours. Split it into shorter files first."
        case .tooLong(let name, nil):
            return "“\(name)” is longer than Parley can transcribe (up to \(most) hours). Split it into shorter files first."
        case .notEnoughSpace(let name, let needed, let free):
            return "Only \(free) MB free where recordings are kept; transcribing “\(name)” needs about \(needed) MB. Free some space and try again."
        case .writeFailed(let name):
            return "“\(name)” could not be written to the recordings folder — the disk may be full or unavailable. Nothing was kept."
        case .notAnswering(let name):
            return "“\(name)” stopped answering — is the drive or network share it is on still available?"
        }
    }
}

private extension String {
    /// The name with a `.M4A`-style extension lower-cased, so `isArchiveName`'s check is case-blind on it.
    func lowercasedExtension(_ ext: String) -> String {
        hasSuffix(ext) || !lowercased().hasSuffix(ext) ? self : String(dropLast(ext.count)) + ext
    }
}
