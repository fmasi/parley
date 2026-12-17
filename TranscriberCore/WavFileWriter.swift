import Foundation
import os

public final class WavFileWriter {
    private let fileHandle: FileHandle
    public let path: String
    private var dataByteCount: UInt32 = 0
    private var sampleRate: UInt32 = 0
    private var channelCount: UInt16 = 1
    private var firstWriteLogged = false
    private var overflowWarned = false
    /// Once finalized the FileHandle is closed; every further write/flush/finalize is a no-op.
    /// All mutators run on the single capture audio queue, so a plain flag is sufficient (no lock).
    /// This makes finalize() idempotent so a double-finalize (e.g. a fatal teardown racing a chunk
    /// rotation's swapWriters) can't write to a closed descriptor and SIGABRT the helper.
    private var finalized = false
    // WAV format uses 32-bit size fields; max data payload is ~4.29 GB.
    static let maxDataBytes: UInt32 = UInt32.max - 36
    /// The payload this writer accepts before it clamps (`maxDataBytes`). Internal: the tests lower it, so the clamp is
    /// reached without writing 4 GB.
    var dataCapacityBytes: UInt32 = WavFileWriter.maxDataBytes
    /// The sample bytes written so far (the header excluded): what reached the file, not what was appended — a write
    /// that failed or was clamped is not counted.
    public var bytesWritten: Int { Int(dataByteCount) }
    private var lastSyncTime: ContinuousClock.Instant = .now
    /// How often an append also rewrites the header and `fsync`s. Internal: the tests shorten it.
    var syncInterval: Duration = .milliseconds(500)
    /// DIAGNOSTIC ONLY (`debug_skip_wav_sync`, #247): leave the periodic `fsync` out. The header is
    /// still rewritten on the same cadence, so the file stays readable after a helper crash; what is
    /// lost is the bound on how much audio a power cut or a kernel panic can take (0.5 s with the
    /// `fsync`, whatever the OS had not flushed yet without it). Set before the first append, on the
    /// capture queue's side of the writer like every other mutator.
    public var skipPeriodicSync = false
    /// Host-clock ticks (`mach_absolute_time`) this writer has spent in its periodic `fsync` (#247).
    /// Cumulative; read on the capture queue. Two clock reads per `fsync`, none per append.
    public private(set) var syncTicks: UInt64 = 0

    /// Invoked once per failure episode (re-armed by the next successful write) when a modern
    /// throwing `FileHandle` call fails — disk full
    /// or another I/O error (#196). Before this conversion, the legacy `FileHandle` write/seek/sync
    /// API raised an uncatchable Objective-C exception on the same fault, which could abort the
    /// whole helper process mid-meeting. Now the failure is caught, logged, and surfaced here
    /// instead of crashing; the caller (`AudioCaptureService`) wires this to the capture-quality
    /// anomaly channel. Writing itself still silently drops the failed bytes — same behavior as
    /// before for the file's contents, just without the process abort.
    public var onWriteFailure: ((String) -> Void)?
    private var writeFailureReported = false
    /// Invoked on every transition into "writing OK": the writer's FIRST successful sample write, and
    /// the first successful one after `onWriteFailure` fired (§6.2). The first write matters on its
    /// own: a NEW helper has had no failure, yet its first write must disprove the OLD helper's stale
    /// `diskWriteFailure`. Same audio-queue confinement as every other mutator.
    public var onWriteSucceeded: (() -> Void)?
    private var writingOK = false
    /// After a failure, a success counts as recovery only once this long has passed without another
    /// failure (H2 council, B-M10): a volume where every `synchronize()` fails but writes succeed
    /// otherwise raised and cleared `diskWriteFailure` twice a second, flooding the ring and the app.
    /// A writer's FIRST success is never held. Internal: the tests shorten it.
    var recoveryHold: Duration = .seconds(5)
    private var lastFailureAt: ContinuousClock.Instant?

    /// Internal, not private: the test seam for a write failure (a real one needs a full disk).
    func noteWriteFailure(_ error: Error, context: String) {
        Logger.files.error("WAV write failure (\(context, privacy: .public)): \(self.path, privacy: .sensitive): \(error, privacy: .private)")
        writingOK = false
        lastFailureAt = .now
        guard !writeFailureReported else { return }
        writeFailureReported = true
        // `error.localizedDescription` is bridged from NSError for a POSIX write failure and can
        // embed the file URL — which contains the user's session name — so it must never reach the
        // user-visible menu-bar banner (onWriteFailure -> onQualityAnomaly -> interruptionWarning).
        // The full error, path included, is already captured above in the private log.
        onWriteFailure?("Recording write failed (\(context)) — the disk may be full or unavailable.")
    }

    private func noteWriteSucceeded() {
        guard !writingOK else { return }
        if let last = lastFailureAt, last.duration(to: .now) < recoveryHold { return }
        writingOK = true
        writeFailureReported = false
        onWriteSucceeded?()
    }

    public init(path: String) throws {
        self.path = path
        FileManager.default.createFile(atPath: path, contents: nil)
        do {
            fileHandle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
            try writeHeader(sampleRate: 16000, channels: 1, dataSize: 0)
        } catch {
            // Don't leave an empty/headerless stub file on disk if the very first write (the 44-byte
            // header) fails — e.g. disk-full at the moment of creation. Nothing else owns this path
            // yet (init hasn't returned), so nothing else will clean it up.
            try? FileManager.default.removeItem(atPath: path)
            throw error
        }
        Logger.files.debug("WAV writer created: \(path, privacy: .sensitive)")
    }

    public func setSampleRate(_ rate: UInt32) {
        sampleRate = rate
    }

    public func setChannelCount(_ channels: UInt16) {
        channelCount = channels
    }

    public func append(_ samples: UnsafeBufferPointer<Float32>) {
        guard !finalized else { return }
        var pcm = [Int16](repeating: 0, count: samples.count)
        for i in 0..<samples.count {
            let clamped = max(-1.0, min(1.0, samples[i]))
            pcm[i] = Int16(clamped * 32767.0)
        }
        let bytes = pcm.withUnsafeBytes { Data($0) }
        guard let toWrite = clampedData(bytes) else { return }
        do {
            try fileHandle.write(contentsOf: toWrite)
        } catch {
            noteWriteFailure(error, context: "append")
            return
        }
        dataByteCount += UInt32(toWrite.count)
        noteWriteSucceeded()
        logFirstWrite()
        syncIfNeeded()
    }

    /// Write Int16 PCM samples directly (no conversion needed).
    public func appendInt16(_ samples: UnsafeBufferPointer<Int16>) {
        guard !finalized else { return }
        let bytes = samples.withMemoryRebound(to: UInt8.self) { Data($0) }
        guard let toWrite = clampedData(bytes) else { return }
        do {
            try fileHandle.write(contentsOf: toWrite)
        } catch {
            noteWriteFailure(error, context: "appendInt16")
            return
        }
        dataByteCount += UInt32(toWrite.count)
        noteWriteSucceeded()
        logFirstWrite()
        syncIfNeeded()
    }

    /// Returns data clamped to remaining WAV capacity, or nil if full.
    private func clampedData(_ bytes: Data) -> Data? {
        guard dataByteCount < dataCapacityBytes else {
            if !overflowWarned {
                Logger.audio.warning("WAV 4 GB limit reached, dropping samples: \(self.path, privacy: .sensitive)")
                overflowWarned = true
            }
            return nil
        }
        let remaining = dataCapacityBytes - dataByteCount
        if bytes.count > remaining {
            if !overflowWarned {
                Logger.audio.warning("WAV 4 GB limit reached, truncating final write: \(self.path, privacy: .sensitive)")
                overflowWarned = true
            }
            return bytes.prefix(Int(remaining))
        }
        return bytes
    }

    private func syncIfNeeded() {
        let now = ContinuousClock.Instant.now
        guard now - lastSyncTime >= syncInterval else { return }
        flushHeader()
        if !skipPeriodicSync {
            let start = mach_absolute_time()
            do {
                try fileHandle.synchronize()
            } catch {
                noteWriteFailure(error, context: "synchronize")
            }
            syncTicks &+= IOCycleStats.elapsed(from: start, to: mach_absolute_time())
        }
        lastSyncTime = now
    }

    /// Rewrite the header in place to reflect the bytes written so far, then
    /// resume appending. Called periodically so that a crash before `finalize()`
    /// still leaves a readable WAV (loss bounded to the last sync interval).
    public func flushHeader() {
        guard !finalized else { return }
        let rate = sampleRate > 0 ? sampleRate : Self.fallbackSampleRate
        do {
            try fileHandle.seek(toOffset: 0)
            // `seekToEnd` must run even if `writeHeader` throws, or the file
            // pointer is left near offset 0 and the next append writes audio samples into the
            // RIFF header area, overwriting it with PCM data. If `seekToEnd` itself fails (rare —
            // a degraded volume) the same corruption risk applies on the NEXT write, at whatever
            // offset writeHeader left the pointer at (byte 44 on the common case where writeHeader
            // itself succeeded) — surface it exactly like any other write failure. The
            // `onWriteFailure` latch is NOT yet spent here when `writeHeader` succeeded, so this
            // reaches the user-visible banner before that next write makes the corruption worse.
            defer {
                do { try fileHandle.seekToEnd() } catch {
                    Logger.files.error("WAV seekToEnd after header flush failed: \(error, privacy: .private)")
                    noteWriteFailure(error, context: "seekToEnd")
                }
            }
            try writeHeader(sampleRate: rate, channels: channelCount, dataSize: dataByteCount)
        } catch {
            noteWriteFailure(error, context: "flushHeader")
        }
    }

    private func logFirstWrite() {
        guard !firstWriteLogged else { return }
        firstWriteLogged = true
        guard sampleRate > 0 else {
            // Writing before the rate is known means the header will claim the 16000 fallback while
            // the data is almost certainly 48 kHz — a 3x slow-motion file that is structurally valid
            // and passes every check. `repairHeader` deliberately preserves format fields, so a crash
            // here immortalises the wrong rate. There is no legitimate write before setSampleRate, so
            // make it loud rather than letting it look ordinary. (The downstream consequence — a
            // rate-divergent pair reaching the archiver — is now refused there rather than silently
            // encoded and the sources deleted.)
            Logger.files.error(
                "WAV first write with NO sample rate set — header will claim the \(WavFileWriter.fallbackSampleRate) fallback and the audio will play at the wrong speed: \(self.path, privacy: .sensitive)"
            )
            return
        }
        Logger.files.info("WAV first write — sampleRate: \(self.sampleRate), channels: \(self.channelCount), path: \(self.path, privacy: .sensitive)")
    }

    /// Header rate used when a writer is finalized/flushed before anything told it the real one.
    /// Only reachable on an early-crash orphan; see `logFirstWrite`.
    static let fallbackSampleRate: UInt32 = 16000

    public func finalize() {
        guard !finalized else { return }   // idempotent — a second finalize must not touch the closed fd
        flushHeader()                       // runs while `finalized` is still false
        do {
            try fileHandle.close()
        } catch {
            // Still mark finalized below — a close failure must not leave the writer thinking it can
            // retry against what may now be an invalid descriptor (#196).
            noteWriteFailure(error, context: "close")
        }
        finalized = true
        Logger.files.info("WAV finalized: \(self.path, privacy: .sensitive), size: \(self.dataByteCount) bytes")
    }

    /// Repair a WAV whose header underreports its payload — the signature of a
    /// file orphaned by a crash before `finalize()`/`flushHeader()` ran. The
    /// format fields (sample rate, channels, bit depth) are preserved as-is; only
    /// the RIFF and data size fields are rebuilt from the actual file length.
    ///
    /// Returns `true` if the header was rewritten, `false` if the file was already
    /// consistent or could not be repaired (missing, too short, not a WAV).
    @discardableResult
    public static func repairHeader(path: String) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let fileSize = (attrs[.size] as? NSNumber)?.uint64Value,
              fileSize > 44 else { return false }
        guard let handle = try? FileHandle(forUpdating: URL(fileURLWithPath: path)) else { return false }
        defer { try? handle.close() }

        guard let header = try? handle.read(upToCount: 44), header.count == 44,
              header[0..<4].elementsEqual(Array("RIFF".utf8)),
              header[36..<40].elementsEqual(Array("data".utf8)) else { return false }

        let actualDataSize = UInt32(min(fileSize - 44, UInt64(UInt32.max - 36)))
        let declaredDataSize = header[40...43].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
        guard actualDataSize > declaredDataSize else { return false }

        // Preserve the format block; rewrite only the two size fields in place.
        do {
            try handle.seek(toOffset: 4)
            try handle.write(contentsOf: le32(36 + actualDataSize))   // RIFF chunk size
            try handle.seek(toOffset: 40)
            try handle.write(contentsOf: le32(actualDataSize))        // data chunk size
            Logger.files.info("WAV header repaired: \(path, privacy: .sensitive), data size \(declaredDataSize) → \(actualDataSize) bytes")
            return true
        } catch {
            Logger.files.error("WAV header repair failed: \(path, privacy: .sensitive): \(error, privacy: .private)")
            return false
        }
    }

    private static func le32(_ v: UInt32) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 4) }

    private func writeHeader(sampleRate: UInt32, channels: UInt16, dataSize: UInt32) throws {
        let blockAlign = channels * 2  // 16-bit samples
        let byteRate = sampleRate * UInt32(blockAlign)
        var h = Data()
        h += "RIFF".data(using: .ascii)!;  h += Self.le32(36 + dataSize)
        h += "WAVE".data(using: .ascii)!
        h += "fmt ".data(using: .ascii)!;  h += Self.le32(16)
        h += Self.le16(1);  h += Self.le16(channels)
        h += Self.le32(sampleRate);  h += Self.le32(byteRate)
        h += Self.le16(blockAlign);  h += Self.le16(16)
        h += "data".data(using: .ascii)!;  h += Self.le32(dataSize)
        try fileHandle.write(contentsOf: h)
    }

    private static func le16(_ v: UInt16) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 2) }
}
