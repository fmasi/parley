import Foundation
import AVFoundation
import CoreMedia
import os

public enum AudioSourceResolverError: LocalizedError, Equatable {
    case noAudioFiles(baseName: String, directory: URL)
    /// The archive's decode did not start, or stopped before its end (a damaged or truncated file): never split short.
    case decodeFailed(fileName: String, reason: String)
    /// A split stream could not be written in full (the disk full, or the WAV format's 4 GB limit).
    case writeFailed(fileName: String)

    public var errorDescription: String? {
        switch self {
        case .noAudioFiles(let baseName, let directory):
            return "No audio files found for '\(baseName)' in \(directory.path)"
        case .decodeFailed(let fileName, let reason):
            return "'\(fileName)' could not be decoded to its end (\(reason))"
        case .writeFailed(let fileName):
            return "The channels of '\(fileName)' could not be written in full — the disk may be full"
        }
    }
}

/// Splits a stereo AAC archive into separate mono WAV streams for the pipeline.
///
/// Channel convention for stereo AAC:
/// - Left channel = local microphone (the user)
/// - Right channel = remote system audio (other participants)
public enum AudioSourceResolver {

    /// One side of a stereo archive: L = local mic, R = remote system (see the type's doc comment).
    public enum Channel: Sendable, Equatable {
        case local
        case remote
    }

    /// Real channel count of an audio file's first audio track.
    ///
    /// `splitChannels` asks the reader for 2 channels, so a MONO source is upmixed to L=R and the
    /// "split" yields two identical streams — the same person transcribed as both sides of the
    /// conversation. Callers offering a split must consult this first rather than inferring stereo
    /// from a file extension. Returns nil when the track carries no readable format description.
    public static func channelCount(of url: URL) async throws -> Int? {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return nil }
        let descriptions = try await track.load(.formatDescriptions)
        guard let description = descriptions.first,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)
        else { return nil }
        return Int(asbd.pointee.mChannelsPerFrame)
    }

    /// Split a stereo AAC file into two mono WAV files.
    /// Returns (local mic, remote system) paths.
    /// L channel → local mic, R channel → remote system.
    public static func splitChannels(
        stereoAac: URL,
        outputDirectory: URL
    ) async throws -> (local: URL, remote: URL) {
        try await splitChannels(stereoAac: stereoAac, outputDirectory: outputDirectory, onBuffer: { true })
    }

    /// `splitChannels`, told of every decoded buffer: `onBuffer` returning false stops the split (`CancellationError`,
    /// its files removed). The import's stop switch and stall watch.
    static func splitChannels(
        stereoAac: URL,
        outputDirectory: URL,
        onBuffer: @escaping () -> Bool
    ) async throws -> (local: URL, remote: URL) {
        let (local, remote) = try await split(
            stereoAac: stereoAac, outputDirectory: outputDirectory, wantLocal: true, wantRemote: true, onBuffer: onBuffer)
        // Both were requested, so both are guaranteed non-nil by `split(...)` — see its contract.
        // A `preconditionFailure` here (rather than a bare force-unwrap) means a future change to
        // that contract crashes with a message naming the violation, not an unlabeled trap.
        guard let local, let remote else {
            preconditionFailure("split(wantLocal:true, wantRemote:true) returned nil — contract violation")
        }
        return (local: local, remote: remote)
    }

    /// Write ONLY the requested channel as a mono WAV, skipping the decode and write of the other
    /// side entirely (#204). The old two-channel path wrote both sides and left the caller to
    /// delete the one it didn't want — half the decode and half the write were pure waste on a
    /// caller (like re-detect) that only ever needed one side.
    public static func splitChannel(
        stereoAac: URL,
        outputDirectory: URL,
        channel: Channel
    ) async throws -> URL {
        let wantLocal = channel == .local
        let (local, remote) = try await split(
            stereoAac: stereoAac, outputDirectory: outputDirectory,
            wantLocal: wantLocal, wantRemote: !wantLocal)
        // Exactly one of these is guaranteed non-nil, matching `wantLocal` — see `split(...)`.
        guard let result = wantLocal ? local : remote else {
            preconditionFailure("split returned nil for the requested channel — contract violation")
        }
        return result
    }

    /// Shared implementation behind `splitChannels` and `splitChannel`.
    ///
    /// - Returns: `(local, remote)` where an entry is `nil` exactly when its `want*` flag was
    ///   `false` — the caller who set that flag never force-unwraps a channel it didn't ask for.
    private static func split(
        stereoAac: URL,
        outputDirectory: URL,
        wantLocal: Bool,
        wantRemote: Bool,
        onBuffer: @escaping () -> Bool = { true }
    ) async throws -> (local: URL?, remote: URL?) {
        // #246: the split WAVs are written into `outputDirectory`, so it has to exist first.
        try OutputDirectory.ensureExists(outputDirectory)

        let baseName = stereoAac.deletingPathExtension().lastPathComponent
        let fileName = stereoAac.lastPathComponent

        let asset = AVURLAsset(url: stereoAac)
        let reader = try AVAssetReader(asset: asset)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw AudioSourceResolverError.noAudioFiles(baseName: baseName, directory: outputDirectory)
        }

        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVNumberOfChannelsKey: 2,
        ]
        let readerOutput = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        guard reader.canAdd(readerOutput) else {
            throw AudioSourceResolverError.decodeFailed(fileName: fileName, reason: "its audio can't be decoded to PCM")
        }
        reader.add(readerOutput)

        // Detect sample rate from track
        let descriptions = try await track.load(.formatDescriptions)
        let sampleRate: Double
        if let desc = descriptions.first {
            let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)
            sampleRate = asbd?.pointee.mSampleRate ?? 48000
        } else {
            sampleRate = 48000
        }
        return try split(PCMSource.reading(reader, readerOutput), fileName: fileName, sampleRate: sampleRate,
                         outputDirectory: outputDirectory, wantLocal: wantLocal, wantRemote: wantRemote, onBuffer: onBuffer)
    }

    /// The split's decode-and-write, from any `PCMSource` of interleaved stereo Int16. A reader that does not start or stops
    /// before the end, and a stream not written in full, throw — and leave neither split file: a damaged archive is never
    /// split into a shorter recording that looks complete. Internal: the tests drive it with a fake source.
    static func split(
        _ source: PCMSource,
        fileName: String,
        sampleRate: Double,
        outputDirectory: URL,
        wantLocal: Bool,
        wantRemote: Bool,
        onBuffer: () -> Bool = { true },
        configureWriter: (WavFileWriter) -> Void = { _ in }
    ) throws -> (local: URL?, remote: URL?) {
        let baseName = (fileName as NSString).deletingPathExtension
        let localPath = outputDirectory.appendingPathComponent("\(baseName)_split_mic.wav")
        let remotePath = outputDirectory.appendingPathComponent("\(baseName)_split_system.wav")
        func removeBoth() {
            if wantLocal { try? FileManager.default.removeItem(at: localPath) }
            if wantRemote { try? FileManager.default.removeItem(at: remotePath) }
        }

        guard source.start() else {
            throw AudioSourceResolverError.decodeFailed(fileName: fileName, reason: source.failure() ?? "the reader did not start")
        }

        var writeFailed = false
        func writer(_ url: URL) throws -> WavFileWriter {
            let w = try WavFileWriter(path: url.path)
            w.setSampleRate(UInt32(sampleRate))
            w.setChannelCount(1)
            w.onWriteFailure = { _ in writeFailed = true }
            configureWriter(w)
            return w
        }
        let localWriter: WavFileWriter?
        let remoteWriter: WavFileWriter?
        do {
            localWriter = wantLocal ? try writer(localPath) : nil
            remoteWriter = wantRemote ? try writer(remotePath) : nil
        } catch {
            removeBoth()
            throw error
        }

        var frames = 0
        do {
            while let samples = try source.next() {
                guard onBuffer() else { throw CancellationError() }
                // Deinterleave stereo Int16: [L0, R0, L1, R1, ...] → separate L and R. Only the
                // wanted side(s) are extracted — the unwanted side is never even copied out.
                let frameCount = samples.count / 2
                samples.withUnsafeBufferPointer { int16Ptr in
                    if let localWriter {
                        var leftSamples = [Int16](repeating: 0, count: frameCount)
                        for i in 0..<frameCount {
                            leftSamples[i] = int16Ptr[i * 2]       // L = local mic
                        }
                        leftSamples.withUnsafeBufferPointer { localWriter.appendInt16($0) }
                    }
                    if let remoteWriter {
                        var rightSamples = [Int16](repeating: 0, count: frameCount)
                        for i in 0..<frameCount {
                            rightSamples[i] = int16Ptr[i * 2 + 1]  // R = remote system
                        }
                        rightSamples.withUnsafeBufferPointer { remoteWriter.appendInt16($0) }
                    }
                }
                frames += frameCount
                if writeFailed { break }
            }
        } catch {
            localWriter?.finalize()
            remoteWriter?.finalize()
            removeBoth()
            if error is CancellationError { throw error }
            throw AudioSourceResolverError.decodeFailed(fileName: fileName, reason: error.localizedDescription)
        }

        localWriter?.finalize()
        remoteWriter?.finalize()

        if let failure = source.failure() {
            removeBoth()
            throw AudioSourceResolverError.decodeFailed(fileName: fileName, reason: failure)
        }
        let written = [localWriter, remoteWriter].compactMap { $0 }.map { $0.bytesWritten / MemoryLayout<Int16>.size }
        guard !writeFailed, written.allSatisfy({ $0 == frames }) else {
            removeBoth()
            throw AudioSourceResolverError.writeFailed(fileName: fileName)
        }

        Logger.files.info("Split stereo AAC → L=\(wantLocal ? localPath.lastPathComponent : "(skipped)", privacy: .sensitive), R=\(wantRemote ? remotePath.lastPathComponent : "(skipped)", privacy: .sensitive)")
        return (local: wantLocal ? localPath : nil, remote: wantRemote ? remotePath : nil)
    }
}
