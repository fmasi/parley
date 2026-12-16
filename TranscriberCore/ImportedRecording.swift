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
        public let channelCount: Int?
        public let isAAC: Bool
        public let created: Date?
        public let modified: Date?
    }

    /// Reads the file's first audio track. Throws `ImportError`: missing, not media AVFoundation reads, no audio track.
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
            // A file AVFoundation cannot open at all also has no tracks: say which it is.
            let readable = (try? await asset.load(.isReadable)) ?? false
            let anyTrack = !((try? await asset.load(.tracks)) ?? []).isEmpty
            if !readable && !anyTrack { throw ImportError.unreadable(name, reason: "not a format macOS can read") }
            throw ImportError.noAudioTrack(name)
        }
        let description = (try? await track.load(.formatDescriptions))?.first
        let asbd = description.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
        let values = try? source.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        return Probe(channelCount: asbd.map { Int($0.mChannelsPerFrame) }, isAAC: asbd?.mFormatID == kAudioFormatMPEG4AAC,
                     created: values?.creationDate, modified: values?.contentModificationDate)
    }

    /// The streams the pipeline transcribes, written into the plan's day folder: `(system, mic)`. Single stream: the
    /// file's audio mixed to mono 48 kHz 16-bit at `<base>.wav`, mic nil. A Parley archive: split into `<base>.wav`
    /// (R, system) and `<base>_mic.wav` (L, mic). On a throw nothing of the import is left behind.
    public static func writeStreams(for plan: ImportPlan) async throws -> (system: URL, mic: URL?) {
        try OutputDirectory.ensureExists(plan.dayFolder)
        do {
            switch plan.mode {
            case .singleStream:
                try await extractMono(from: plan.source, to: plan.systemWAV)
                return (plan.systemWAV, nil)
            case .parleyArchive:
                let split = try await AudioSourceResolver.splitChannels(stereoAac: plan.source, outputDirectory: plan.dayFolder)
                try FileManager.default.moveItem(at: split.remote, to: plan.systemWAV)
                try FileManager.default.moveItem(at: split.local, to: plan.micWAV)
                return (plan.systemWAV, plan.micWAV)
            }
        } catch {
            removeWorkFiles(of: plan)
            throw error
        }
    }

    /// The import's own work files: the streams, and a split's intermediate names. Never the user's file, never a
    /// transcript or an archive.
    public static func removeWorkFiles(of plan: ImportPlan) {
        let stem = plan.source.deletingPathExtension().lastPathComponent
        let leftovers = [plan.systemWAV, plan.micWAV,
                         plan.dayFolder.appendingPathComponent("\(stem)_split_mic.wav"),
                         plan.dayFolder.appendingPathComponent("\(stem)_split_system.wav")]
        for url in leftovers where url.standardizedFileURL != plan.source.standardizedFileURL {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// The first audio track of `source` (audio or video), every channel mixed to mono, as a 48 kHz 16-bit WAV.
    /// Throws `noAudioTrack` without one and `emptyAudio` when it decodes to no samples.
    static func extractMono(from source: URL, to output: URL) async throws {
        let name = source.lastPathComponent
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw ImportError.noAudioTrack(name) }
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch { throw ImportError.unreadable(name, reason: error.localizedDescription) }
        let sampleRate = 48_000
        let output16 = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: sampleRate,
        ])
        reader.add(output16)
        guard reader.startReading() else {
            throw ImportError.unreadable(name, reason: reader.error?.localizedDescription ?? "the audio could not be decoded")
        }
        let writer = try WavFileWriter(path: output.path)
        writer.setSampleRate(UInt32(sampleRate))
        writer.setChannelCount(1)
        var frames = 0
        while let buffer = output16.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            guard length > 0 else { continue }
            var samples = [Int16](repeating: 0, count: length / MemoryLayout<Int16>.size)
            samples.withUnsafeMutableBytes { raw in
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: raw.count, destination: raw.baseAddress!)
            }
            samples.withUnsafeBufferPointer { writer.appendInt16($0) }
            frames += samples.count
        }
        writer.finalize()
        if reader.status == .failed {
            throw ImportError.unreadable(name, reason: reader.error?.localizedDescription ?? "decoding stopped")
        }
        guard frames > 0 else { throw ImportError.emptyAudio(name) }
        Logger.files.info("Import: extracted \(frames, privacy: .public) frames to \(output.lastPathComponent, privacy: .sensitive)")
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
        ]
        if let created = probe.created { entry["source_created"] = iso.string(from: created) }
        if let modified = probe.modified { entry["source_modified"] = iso.string(from: modified) }
        if let channels = probe.channelCount { entry["source_channels"] = channels }
        return entry
    }
}
