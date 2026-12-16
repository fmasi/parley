import AVFoundation
import CoreMedia
import Foundation
import os

/// The I/O of an imported file (see `ImportPlan`): what the file holds, its audio written as the streams the pipeline
/// transcribes, the single-stream archive, and the transcript's `metadata.import` stamp. Every function here reads or
/// writes files and decodes audio: callers run it off the main actor. The user's file is only ever read.
public enum ImportedRecording {

    /// What a file holds, read before anything is written.
    public struct Probe: Sendable, Equatable {
        /// The FIRST audio track's channels and codec: what decides a Parley archive (which has exactly one track).
        public let channelCount: Int?
        public let isAAC: Bool
        public let created: Date?
        public let modified: Date?
        /// Every audio track in the file: all of them are mixed into a single-stream import, never only the first.
        public let audioTrackCount: Int
        /// The file's length; nil when AVFoundation gives none (then the write itself is the check).
        public let durationSeconds: Double?
        /// The first audio track's sample rate: an archive's split streams are written at it.
        public let sampleRate: Double?

        public init(channelCount: Int?, isAAC: Bool, created: Date?, modified: Date?, audioTrackCount: Int = 1,
                    durationSeconds: Double? = nil, sampleRate: Double? = nil) {
            self.channelCount = channelCount
            self.isAAC = isAAC
            self.created = created
            self.modified = modified
            self.audioTrackCount = audioTrackCount
            self.durationSeconds = durationSeconds
            self.sampleRate = sampleRate
        }
    }

    /// The rate a single-stream import's WAV is written at.
    public static let singleStreamRate = 48_000

    /// Reads what the file holds. Throws `ImportError`: missing, not media AVFoundation reads, no audio track.
    public static func probe(_ source: URL) async throws -> Probe {
        let name = source.lastPathComponent
        guard FileManager.default.fileExists(atPath: source.path) else { throw ImportError.notFound(name) }
        let asset = AVURLAsset(url: source)
        let tracks: [AVAssetTrack]
        do {
            tracks = try await asset.loadTracks(withMediaType: .audio)
        } catch {
            throw ImportError.unreadable(name, reason: error.localizedDescription)
        }
        guard let track = tracks.first else {
            let readable = (try? await asset.load(.isReadable)) ?? false
            let anyTrack = !((try? await asset.load(.tracks)) ?? []).isEmpty
            throw noAudioVerdict(name: name, readable: readable, hasAnyTrack: anyTrack)
        }
        let description = (try? await track.load(.formatDescriptions))?.first
        let asbd = description.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
        let duration = (try? await asset.load(.duration)).map(CMTimeGetSeconds)
        let values = try? source.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        return Probe(channelCount: asbd.map { Int($0.mChannelsPerFrame) }, isAAC: asbd?.mFormatID == kAudioFormatMPEG4AAC,
                     created: values?.creationDate, modified: values?.contentModificationDate,
                     audioTrackCount: tracks.count,
                     durationSeconds: duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil },
                     sampleRate: asbd.flatMap { $0.mSampleRate > 0 ? $0.mSampleRate : nil })
    }

    /// A file that showed no audio track: one AVFoundation cannot open at all also shows none, and is said to be
    /// unreadable — "no audio track" only for media that is readable or has other tracks (a silent screen recording).
    static func noAudioVerdict(name: String, readable: Bool, hasAnyTrack: Bool) -> ImportError {
        if !readable && !hasAnyTrack { return .unreadable(name, reason: "not a format macOS can read") }
        return .noAudioTrack(name)
    }

    /// The streams the pipeline transcribes, written into the plan's day folder: `(system, mic)`. Single stream: the
    /// file's audio — every audio track — mixed to mono 48 kHz 16-bit at `<base>.wav`, mic nil. A Parley archive: split
    /// into `<base>.wav` (R, system) and `<base>_mic.wav` (L, mic). On a throw nothing of the import is left behind. `token`
    /// stops it part-way (a Record, a Quit) and hears of its progress (the stall watch).
    public static func writeStreams(for plan: ImportPlan, token: ImportToken = ImportToken()) async throws -> (system: URL, mic: URL?) {
        do {
            try OutputDirectory.ensureExists(plan.dayFolder)
            switch plan.mode {
            case .singleStream:
                try await extractMono(from: plan.source, to: plan.systemWAV, token: token)
                return (plan.systemWAV, nil)
            case .parleyArchive:
                let split: (local: URL, remote: URL)
                do {
                    split = try await AudioSourceResolver.splitChannels(stereoAac: plan.source, outputDirectory: plan.dayFolder,
                                                                        workName: plan.baseName) {
                        token.noteProgress()
                        return !token.isCancelled
                    }
                } catch let error as AudioSourceResolverError {
                    throw ImportError(error, name: plan.source.lastPathComponent)
                }
                try FileManager.default.moveItem(at: split.remote, to: plan.systemWAV)
                try FileManager.default.moveItem(at: split.local, to: plan.micWAV)
                return (plan.systemWAV, plan.micWAV)
            }
        } catch {
            removeWorkFiles(of: plan)
            if token.isCancelled { throw ImportCancelled() }
            throw error
        }
    }

    /// The import's own work files: the streams, and a split's intermediate names. Never the user's file, never a
    /// transcript or an archive.
    public static func removeWorkFiles(of plan: ImportPlan) {
        for url in workFiles(of: plan) where url.standardizedFileURL != plan.source.standardizedFileURL {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Every file an import of `plan` may have written before its transcript, all named from its own `baseName` (unique in
    /// its day folder): what `removeWorkFiles` and the launch's sweep (`ImportRecord`) remove. A single stream writes one
    /// WAV; an archive's split writes its two intermediates, then the two streams.
    static func workFiles(of plan: ImportPlan) -> [URL] {
        switch plan.mode {
        case .singleStream:
            return [plan.systemWAV]
        case .parleyArchive:
            return [plan.systemWAV, plan.micWAV,
                    plan.dayFolder.appendingPathComponent("\(plan.baseName)_split_mic.wav"),
                    plan.dayFolder.appendingPathComponent("\(plan.baseName)_split_system.wav")]
        }
    }

    /// Every audio track of `source` (audio or video), mixed together and to mono, as a 48 kHz 16-bit WAV. A file whose
    /// voice is on its second track (a screen recording's mic, a dub) is never imported as the silence of its first.
    /// Throws `noAudioTrack` without one, `emptyAudio` when it decodes to no samples, and see `writeMono`.
    static func extractMono(from source: URL, to output: URL, token: ImportToken = ImportToken()) async throws {
        let name = source.lastPathComponent
        let asset = AVURLAsset(url: source)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw ImportError.noAudioTrack(name) }
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch { throw ImportError.unreadable(name, reason: error.localizedDescription) }
        let mixed = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: singleStreamRate,
        ])
        // `add` raises an Objective-C exception for an output the reader refuses: asked first, refused as unreadable.
        guard reader.canAdd(mixed) else { throw ImportError.unreadable(name, reason: "its audio tracks can't be mixed") }
        reader.add(mixed)
        let frames = try writeMono(PCMSource.reading(reader, mixed), to: output, sampleRate: singleStreamRate, name: name, token: token)
        Logger.files.info("Import: extracted \(frames, privacy: .public) frames from \(tracks.count, privacy: .public) audio tracks")
    }

    /// Writes what `source` decodes (mono 16-bit) to a WAV at `output`, and returns the frames written. Refuses — never a
    /// shorter file that looks complete — a reader that does not start, one that stops part-way, no samples at all, a
    /// write the disk refused, and fewer frames written than decoded (the WAV format's 4 GB clamp). Stops when `token` is
    /// cancelled. On a throw the WAV may be left: the caller removes its work files.
    /// `configureWriter`: the tests' hold on the writer (a lower capacity, a write failure).
    static func writeMono(_ source: PCMSource, to output: URL, sampleRate: Int, name: String, token: ImportToken,
                          maxSamples: Int? = nil, configureWriter: (WavFileWriter) -> Void = { _ in }) throws -> Int {
        // A file whose length was not known up front is stopped at the limit here, never transcribed past it.
        let most = maxSamples ?? Int(ImportLimits.maxImportHours * 3600) * sampleRate
        guard source.start() else {
            throw ImportError.unreadable(name, reason: source.failure() ?? "the audio could not be decoded")
        }
        let writer = try WavFileWriter(path: output.path)
        var writeFailed = false
        writer.onWriteFailure = { _ in writeFailed = true }
        writer.setSampleRate(UInt32(sampleRate))
        writer.setChannelCount(1)
        configureWriter(writer)
        var decoded = 0
        do {
            while let samples = try source.next() {
                guard !token.isCancelled else { throw ImportCancelled() }
                token.noteProgress()
                samples.withUnsafeBufferPointer { writer.appendInt16($0) }
                decoded += samples.count
                if writeFailed { break }
                guard decoded <= most else { throw ImportError.tooLong(name, hours: nil) }
            }
        } catch {
            writer.finalize()
            if error is ImportCancelled || error is ImportError { throw error }
            throw ImportError.unreadable(name, reason: error.localizedDescription)
        }
        writer.finalize()   // its header write and close fail through `onWriteFailure` too
        if writeFailed { throw ImportError.writeFailed(name) }
        if let failure = source.failure() { throw ImportError.unreadable(name, reason: failure) }
        guard decoded > 0 else { throw ImportError.emptyAudio(name) }
        let written = writer.bytesWritten / MemoryLayout<Int16>.size
        guard written == decoded else {
            Logger.files.error("Import: \(decoded, privacy: .public) frames decoded, \(written, privacy: .public) written")
            throw ImportError.tooLong(name, hours: nil)
        }
        return decoded
    }

    /// Runs `body` (detached) while it makes progress: when `token` hears of none for `stallSeconds` of awake time — a
    /// file on a share or a drive that stopped answering — the wait is abandoned with `notAnswering` and the token
    /// cancelled, so the body stops at its next buffer if it ever gets one. The body itself cannot be interrupted.
    static func watched<T: Sendable>(_ name: String, token: ImportToken, stallSeconds: Double,
                                     _ body: @escaping @Sendable () async throws -> T) async throws -> T {
        // The stall window starts here: the time the probe and the folder read took before it is not the body's.
        token.noteProgress()
        let outcome: Result<T, any Error> = await withCheckedContinuation { cont in
            let once = ResumeOnce(cont)
            let watch = Task {
                while true {
                    let left = stallSeconds - token.awakeSecondsSinceProgress()
                    if left <= 0 { break }
                    do { try await Task.sleep(for: .milliseconds(Int64(min(left, 1) * 1000) + 1)) } catch { return }
                }
                token.cancel()
                once.resume(.failure(ImportError.notAnswering(name)))
            }
            Task.detached {
                do { once.resume(.success(try await body())) } catch { once.resume(.failure(error)) }
                watch.cancel()
            }
        }
        return try outcome.get()
    }

    /// A single-stream import's archive: `<base>.wav` → `<base>.m4a` in Parley's layout (the audio on R, the system side;
    /// L silent), as a recording with no mic stream is archived, and the transcript's audio paths moved onto it. A
    /// failure keeps the WAV, which the transcript already names. Returns the archive, nil when it failed.
    @discardableResult
    public static func archiveSingleStream(_ plan: ImportPlan, config: Config) async -> URL? {
        do {
            let result = try await AudioArchiver.archiveSystemOnly(
                systemAudio: plan.systemWAV, outputDirectory: plan.dayFolder, bitrateKbps: config.archiveBitrateKbps,
                preserveSourceWAV: config.preserveSourceWAV ?? false)
            TranscriptAssembler.reconcileAudioPaths(in: plan.transcript, to: [result.archivePath])
            return result.archivePath
        } catch {
            Logger.files.error("Import: archiving failed, the WAV is kept: \(error.localizedDescription, privacy: .private)")
            return nil
        }
    }

    /// Stamps `metadata.import` in the transcript: where it came from (the file's name and its own dates, which the
    /// day folder does not carry), when, and how it was read. Under `TranscriptWrites`' lock. Returns whether it landed.
    @discardableResult
    public static func stamp(_ transcript: URL, plan: ImportPlan, probe: Probe, importedAt: Date) -> Bool {
        TranscriptWrites.exclusive(transcript) {
            guard let data = try? Data(contentsOf: transcript),
                  var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  var metadata = json["metadata"] as? [String: Any] else { return false }
            metadata["import"] = importDictionary(plan: plan, probe: probe, importedAt: importedAt)
            json["metadata"] = metadata
            guard let updated = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]),
                  (try? DurableFile.replace(transcript, with: updated)) != nil else { return false }
            return true
        }
    }

    /// `metadata.import`'s content. Dates ISO 8601; a date the file system did not give is left out.
    public static func importDictionary(plan: ImportPlan, probe: Probe, importedAt: Date) -> [String: Any] {
        let iso = ISO8601DateFormatter()
        var entry: [String: Any] = [
            "source_name": plan.source.lastPathComponent,
            "mode": plan.mode.rawValue,
            "imported_at": iso.string(from: importedAt),
            "source_audio_tracks": probe.audioTrackCount,
        ]
        if let created = probe.created { entry["source_created"] = iso.string(from: created) }
        if let modified = probe.modified { entry["source_modified"] = iso.string(from: modified) }
        if let channels = probe.channelCount { entry["source_channels"] = channels }
        return entry
    }
}

/// One import's stop switch and its progress, shared with the work running off the main actor: the coordinator cancels
/// it (a Record, a Quit, a stall), the decode loops read it once per buffer and note their progress.
public final class ImportToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var lastProgress = SuspendingClock.now

    public init() {}

    public func cancel() { lock.withLock { cancelled = true } }
    public var isCancelled: Bool { lock.withLock { cancelled } }
    func noteProgress() { lock.withLock { lastProgress = .now } }
    /// Awake time since the last progress (or since the token was made).
    func awakeSecondsSinceProgress() -> Double {
        let since = lock.withLock { lastProgress }.duration(to: .now)
        return Double(since.components.seconds) + Double(since.components.attoseconds) / 1e18
    }
}

/// The import was stopped on purpose (a Record, a Quit): not a failure to report as one.
public struct ImportCancelled: Error {}

/// The import in flight, on disk beside the recovery file (`import.json`): what the next launch sweeps when this process
/// ends mid-import — a Quit during its transcription, an outside quit, a crash. Written once the plan is made, deleted once
/// the import ended either way.
public struct ImportRecord: Codable, Equatable, Sendable {
    public let dayFolder: String
    public let baseName: String
    /// The user's file: never removed, even should a work file's name be its own.
    public let sourcePath: String
    /// Which work files the import makes (`ImportedRecording.workFiles`): the sweep removes those and nothing else.
    public let mode: ImportMode

    public init(plan: ImportPlan) {
        dayFolder = plan.dayFolder.path
        baseName = plan.baseName
        sourcePath = plan.source.path
        mode = plan.mode
    }

    var plan: ImportPlan {
        ImportPlan(source: URL(fileURLWithPath: sourcePath), dayFolder: URL(fileURLWithPath: dayFolder, isDirectory: true),
                   baseName: baseName, mode: mode)
    }

    public enum SweepAction: Equatable, Sendable {
        /// No transcript: the work files are an unfinished import's, removed.
        case removeWorkFiles
        /// A transcript names them: kept, as a finished recording's audio.
        case keepWorkFiles
    }

    /// What the launch does with an import left in flight.
    public static func sweepAction(transcriptExists: Bool) -> SweepAction {
        transcriptExists ? .keepWorkFiles : .removeWorkFiles
    }

    /// The sweep itself (blocking file work: on the day folder's reader).
    func sweep() -> SweepAction {
        let plan = plan
        let action = Self.sweepAction(transcriptExists: FileManager.default.fileExists(atPath: plan.transcript.path))
        if action == .removeWorkFiles { ImportedRecording.removeWorkFiles(of: plan) }
        return action
    }

    private static let fileName = "import.json"
    private static func fileURL(directory: URL?) -> URL { (directory ?? AppPaths.dataDirectory).appendingPathComponent(fileName) }

    public static func write(_ record: ImportRecord, directory: URL? = nil) throws {
        let url = fileURL(directory: directory)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: url, options: .atomic)
    }

    public static func read(directory: URL? = nil) -> ImportRecord? {
        guard let data = try? Data(contentsOf: fileURL(directory: directory)) else { return nil }
        return try? JSONDecoder().decode(ImportRecord.self, from: data)
    }

    public static func delete(directory: URL? = nil) {
        try? FileManager.default.removeItem(at: fileURL(directory: directory))
    }
}
