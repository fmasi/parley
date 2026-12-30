import AudioToolbox
import AVFoundation
import Foundation
import os
import ScreenCaptureKit
import TranscriberCore

final class AudioOutputHandler: NSObject, SCStreamOutput, SCStreamDelegate {
    private var systemWriter: WavFileWriter
    private var micWriter: WavFileWriter
    private let systemFormatTracker = SystemFormatTracker()
    private var systemFormatInfo: FormatInfo?
    /// Last mic format seen ("<rate>Hz/<ch>ch[/unsupported]"); re-recorded on change so a mid-stream
    /// mic switch (and its format) is captured in diagnostics + provenance, not just the first one.
    private var lastMicFormatKey: String?
    private let micConverter = AudioConverter()

    /// Shared-timeline anchor for mic/system alignment (#96 / council HOL-1). Set to the PTS of the
    /// FIRST buffer of EITHER source; BOTH the mic and system tracks are pinned to it, so whichever
    /// source starts later gets leading silence and any mid-stream gap (AVCaptureSession recovery, a
    /// dropped run, an #86 system in-place restart) is silence-filled — keeping the stereo archive and
    /// echo-dedup aligned. The mic runs on an independent AVCaptureSession, so without this its start
    /// latency and recovery gaps would shift it relative to system audio. Reset per chunk.
    private var timelineAnchorPTS: CMTime?
    /// Mic / system frames (mono) written to the current chunk, INCLUDING inserted silence — each
    /// track's position on the shared timeline. Reset to 0 on each chunk rotation.
    private var micFramesWritten: Int64 = 0
    private var systemFramesWritten: Int64 = 0

    /// How much of each track we fabricated rather than captured. The padder's whole job is to hold
    /// the wall clock, which means it silently repairs the symptom of a device under-delivering — so
    /// the ratio it produces is the one signal that catches that class without knowing the mechanism.
    /// Scoped to the CHUNK, reset by `swapWriters` alongside the timeline anchor and frame counters —
    /// those are chunk-scoped, so accumulating the ratio across rotations would mix anchors and make
    /// the number meaningless. The cost is that a bleed too small to cross the threshold within one
    /// chunk never fires; the benefit is that the ratio always describes a coherent timeline.
    private var systemPadMonitor = PadRatioMonitor()
    private var micPadMonitor = PadRatioMonitor()

    /// Live exact-zero detector on the mic track (#193). Fed the REAL converted mic samples (never
    /// the fabricated timeline padding) in `appendAlignedMic`, which is the single funnel point for
    /// both the normal and multichannel-downmix mic paths.
    private var micExactZeroMonitor = ExactZeroRunMonitor()

    /// Mic / system frames written across the WHOLE SESSION, unlike `micFramesWritten`/
    /// `systemFramesWritten` which are per-CHUNK (reset by `swapWriters`). Used by the finalize
    /// frame-count-vs-wall-clock backstop (#196), which must judge the whole recording, not one
    /// chunk. Never reset.
    private var totalMicFramesWritten: Int64 = 0
    private var totalSystemFramesWritten: Int64 = 0
    /// Of the session totals above, the frames that were timeline padding (fabricated silence), and
    /// the real mic frames that were exact digital zero — per-track coverage (§7.1). Never reset.
    private var totalMicPadFrames: Int64 = 0
    private var totalSystemPadFrames: Int64 = 0
    private var micExactZeroFrames: Int64 = 0
    /// When this handler (and therefore the session — the same handler is reused across chunk
    /// rotations, see `swapWriters`) started, for the finalize wall-clock comparison. A
    /// `ContinuousClock` (monotonic) rather than `Date` (wall clock), so an NTP step-correction
    /// mid-recording can't push `elapsed` ahead or behind and produce a false-positive/false-negative
    /// frame-count-plausibility verdict.
    private let sessionStartTime = ContinuousClock.now

    /// One-shot latch so a converter failure that repeats on every buffer (a format the converter
    /// can't handle) files one anomaly per session, not one per buffer (#196).
    private var micConverterFailureReported = false
    /// One-shot-per-chunk-per-track latch for a persistently-implausible timeline delta (#196);
    /// reset in `swapWriters` alongside the other per-chunk state. Keyed by the track label
    /// (`"mic"`/`"system"`) — a single shared `Bool` would let whichever track hits an implausible
    /// delta first (system, since it's processed before mic in the SCK callback) silently suppress
    /// the OTHER track's report in the same chunk, even though a cross-source PTS clock-epoch
    /// mismatch can affect both tracks independently (e.g. after a sleep/wake cycle).
    private var timelineDeltaImplausibleReported: [String: Bool] = [:]

    /// Anomaly-gated diagnostic ring (set by the service). Records format detections/changes and
    /// stream stop errors so an anomalous session can be reconstructed after the fact (#95).
    var diagnostics: LockedDiagnostics?

    /// Live, user-facing surface for an anomaly worth interrupting the user about WHILE the
    /// recording is still running (exact-zero mic, a liveness gap, a disk-full write failure) —
    /// as opposed to the silent diagnostic ring, which is only read after the fact (#193/#196).
    /// Set by the service; wired to the reverse XPC channel exactly like `onStreamStopped`.
    var onLiveAnomaly: ((CaptureEventKind, String) -> Void)?
    /// The first non-zero mic batch after a REPORTED exact-zero run (once per run): the service
    /// clears `micDigitalSilence` (§6.1). On the audio queue.
    var onMicAudioResumed: (() -> Void)?
    /// The FIRST non-zero real (never padded) sample batch on a track, once per handler (= once per
    /// capture session = once per helper registry): content evidence that disproves a stale content
    /// alarm on the app side (§6.2). On the audio queue.
    var onRealAudio: ((CaptureTrack) -> Void)?
    /// Tracks whose first real audio has been reported. Audio-queue confined.
    private var realAudioReported: Set<CaptureTrack> = []

    /// Real (never padded) frames handed to each track's writer, session-wide. The write-progress
    /// check (H2 council, A-I3) reads it off the audio queue once a second, so it is lock-only.
    private let writtenFrameCounts = OSAllocatedUnfairLock<(mic: Int64, system: Int64)>(initialState: (0, 0))

    /// Real frames written to `track` so far this session. Lock-only: any queue.
    func writtenFrames(_ track: CaptureTrack) -> Int64 {
        writtenFrameCounts.withLock { track == .mic ? $0.mic : $0.system }
    }

    private func noteWritten(_ frames: Int64, track: CaptureTrack) {
        guard frames > 0 else { return }
        writtenFrameCounts.withLock { if track == .mic { $0.mic += frames } else { $0.system += frames } }
    }

    /// Invoked when the SCStream stops with an error, so the service can decide whether to restart
    /// in place (benign route change) or give up on the remote stream (#86). Set by the service.
    var onStreamStopped: ((Error) -> Void)?

    /// Seconds the system track was EXPECTED to deliver so far (the gate-open time, §4.3/§7.1): what
    /// `finalizeAll` judges the system track against. Set by the service; read on the audio queue
    /// (lock-only on the service side).
    var systemExpectedSeconds: (() -> Double)?
    /// Whether the remote is expected right now (the watchdog's last gate reading, lock-only). Read on
    /// the audio queue per system append.
    var systemGateOpen: (() -> Bool)?
    /// The tap append's one gate read: the watchdog's last gate reading and its idle readings since the last tap
    /// append, taken (cleared) by the call (`OutputIdleLatch`), under one lock. Read on the audio queue once per tap append.
    var systemTapGate: (() -> (open: Bool, idle: OutputIdleLatch.Reading))?
    /// System frames (real and padding) written while the gate was open: judged against
    /// `systemExpectedSeconds` at finalize (round 2 item 17). Audio-queue confined. Never reset.
    private var gateOpenSystemFrames = GateOpenFrameCounter()

    /// Monotonic timestamp (`uptimeNanoseconds`) of the last system buffer processed by
    /// `handleSystemAudio`, stamped on EVERY arrival independent of energy/loudness (#86). The
    /// in-place restart's liveness probe reads it from the service's restart task to verify a rebuilt
    /// stream actually delivers frames — a muted remote still delivers buffers, so this never confuses
    /// mute with failure. Written on the serial audio queue, read on another queue: an unfair lock
    /// guards the single `UInt64`.
    private let systemBufferArrival = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    /// Last system-buffer arrival timestamp (`uptimeNanoseconds`), 0 until the first buffer (#86).
    func lastSystemBufferArrivalNanos() -> UInt64 {
        systemBufferArrival.withLock { $0 }
    }

    /// Clear the arrival timestamp so the next restart's liveness probe only counts buffers from the
    /// rebuilt stream — drops any stale in-flight buffer that the just-stopped stream left on the audio
    /// queue (#86 probe hardening). Called by the service right after a rebuild, before the probe wait.
    func resetSystemBufferArrival() {
        systemBufferArrival.withLock { $0 = 0 }
    }

    /// Session-wide frame totals for per-track coverage (§7.1): delivered = real frames (padding
    /// excluded). MUST be read on the audio queue (the service uses `audioQueue.sync` from an XPC thread).
    /// The tap's IO pauses this session (`TapIOPauses`), for the coverage. Audio-queue confined; never reset by a rotation.
    private var systemIOPauses = TapIOPauses()
    func tapIOPauses() -> TapIOPauses { systemIOPauses }

    func trackTotals() -> (micDelivered: Int64, micPad: Int64, micZero: Int64, sysDelivered: Int64, sysPad: Int64) {
        (totalMicFramesWritten - totalMicPadFrames, totalMicPadFrames, micExactZeroFrames,
         totalSystemFramesWritten - totalSystemPadFrames, totalSystemPadFrames)
    }

    // MARK: - IO cycle timing (#247)

    /// Per-stage timing of every tap and mic callback, session-wide (never reset by a rotation).
    /// Audio-queue confined, like the writers. Inline fixed-size storage: recording a cycle is clock
    /// reads and integer arithmetic, with no allocation, lock or log.
    private var systemIOStats = IOCycleStats()
    private var micIOStats = IOCycleStats()
    /// The host clock's tick length, read once here (off the audio queue).
    private let timebase = IOCycleStats.Timebase.host()
    /// Host-clock ticks at the first line of the mic callback being handled. Audio-queue confined.
    private var micCycleStartTicks: UInt64 = 0
    /// DIAGNOSTIC ONLY (`debug_skip_wav_sync`): applied to the start writers and to every rotation's.
    private let skipWavSync: Bool

    /// A copy of both tracks' callback timing. MUST be read on the audio queue.
    func ioCycleStats() -> (mic: IOCycleStats, system: IOCycleStats) { (micIOStats, systemIOStats) }

    /// Close one callback's timing: read the clock, convert the ticks, add the cycle to the track's
    /// histogram and, when it is an overrun the rate limit allows (one per 10 s per track), record the
    /// `ioOverrun` event. MUST be the callback's last act: the reading taken here ends the cycle's total
    /// and its "check" stage (everything since `writeEndTicks`), so work done after this call is work the
    /// HAL waits for and nobody measured.
    /// On the audio queue. The common path is one clock read, eight multiply-divides and the histogram
    /// increments. The event path (rare) builds a small dictionary and takes the ring's lock, as every
    /// other anomaly recorded from this queue does; it runs after the cycle's end was read, so it is
    /// not in the number it reports.
    private func noteIOCycle(
        track: CaptureTrack, startTicks: UInt64, queueWaitTicks: UInt64, convertTicks: UInt64,
        stages: (pad: UInt64, write: UInt64, sync: UInt64), writeEndTicks: UInt64
    ) {
        let endTicks = mach_absolute_time()
        let cycle = timebase.cycle(
            startTicks: startTicks, queueWaitTicks: queueWaitTicks, convertTicks: convertTicks,
            stages: stages, writeEndTicks: writeEndTicks, endTicks: endTicks)
        let now = timebase.nanos(endTicks)
        let report = track == .mic ? micIOStats.record(cycle, nowNanos: now) : systemIOStats.record(cycle, nowNanos: now)
        guard report else { return }
        let overruns = track == .mic ? micIOStats.overrunCount : systemIOStats.overrunCount
        diagnostics?.record(cycle.overrunEvent(track: track, overruns: overruns, at: Date()))
    }

    init(systemWriter: WavFileWriter, micWriter: WavFileWriter, skipWavSync: Bool = false) {
        self.systemWriter = systemWriter
        self.micWriter = micWriter
        self.skipWavSync = skipWavSync
        systemWriter.skipPeriodicSync = skipWavSync
        micWriter.skipPeriodicSync = skipWavSync

        // Mic writer always gets normalized 48kHz mono Int16
        micWriter.setSampleRate(UInt32(AudioConverter.outputSampleRate))
        micWriter.setChannelCount(UInt16(AudioConverter.outputChannelCount))
    }

    private func record(
        _ kind: CaptureEventKind,
        _ severity: CaptureEvent.Severity,
        _ detail: [String: String] = [:]
    ) {
        diagnostics?.record(CaptureEvent(
            timestamp: Date(), origin: .helper, kind: kind, severity: severity, detail: detail
        ))
    }

    /// Set by `finalizeAll`: this handler's session is sealed. Every append returns at once from here,
    /// so a source that is still being stopped (up to the stop bound) writes nothing and raises no
    /// banner or anomaly after the seal (round 2 item 8). Audio-queue confined.
    private var sealed = false
    /// Set from any thread when Stop's bounded seal timed out on a wedged audio queue (round 3 E): the
    /// session has ended, so every append still queued behind the stall is dropped until the late seal.
    private let abandoned = OSAllocatedUnfairLock(initialState: false)

    /// Stop gave up waiting for the seal: drop every later append. Any thread.
    func abandon() { abandoned.withLock { $0 = true } }

    private var accepting: Bool { !sealed && !abandoned.withLock { $0 } }

    func finalizeAll() {
        sealed = true
        // A seal that runs late, after Stop gave up on it and ended the session (round 4 M1): the headers
        // are still written, but nothing reports into whichever session is current now — no write-failure
        // or write-success callback, no end-of-recording backstop.
        let late = abandoned.withLock { $0 }
        if late {
            for writer in [systemWriter, micWriter] {
                writer.onWriteFailure = nil
                writer.onWriteSucceeded = nil
            }
        }
        systemWriter.finalize()
        micWriter.finalize()
        guard !late else { return }
        // Session-wide backstop (#196): compare each track's TOTAL frame count against how long it
        // should hold. Catches gaps that padding itself skipped (an implausible timeline delta) and
        // anything else nobody has thought of yet — the same "don't need to know the mechanism" property
        // that makes PadRatioMonitor useful, at the whole-recording scope. The system track is judged
        // against its EXPECTED (gate-open) time, never elapsed time (H2 council, A-I8): nothing pads the
        // idle after a call ends, and one never expected (gotcha #66) is not judged at all.
        let elapsedComponents = sessionStartTime.duration(to: .now).components
        let elapsed = Double(elapsedComponents.seconds) + Double(elapsedComponents.attoseconds) / 1e18
        let verdicts = FrameCountPlausibility.finalizeVerdicts(
            micFrames: totalMicFramesWritten, micRate: AudioConverter.outputSampleRate,
            systemFrames: gateOpenSystemFrames.frames, systemRate: systemFormatInfo?.rate ?? AudioConverter.outputSampleRate,
            elapsedSeconds: elapsed, systemExpectedSeconds: systemExpectedSeconds?() ?? 0)
        verdicts.forEach(noteFrameCountMismatch)
    }

    /// Surface a track whose total recorded frames diverge implausibly from the time it should hold
    /// (elapsed for the mic, expected for the system track).
    private func noteFrameCountMismatch(_ verdict: FrameCountPlausibility.Verdict) {
        let basis = verdict.track == "system" ? "expected" : "elapsed"
        Logger.audio.error(
            """
            \(verdict.track, privacy: .public) track holds \(Int(verdict.actualSeconds), privacy: .public)s of audio \
            after \(Int(verdict.elapsedSeconds), privacy: .public)s of \(basis, privacy: .public) recording time — \
            \(Int(verdict.deficitSeconds), privacy: .public)s unaccounted for.
            """
        )
        record(.finalizeFrameCountMismatch, .anomaly, [
            "track": verdict.track,
            "actual_seconds": "\(Int(verdict.actualSeconds))",
            "elapsed_seconds": "\(Int(verdict.elapsedSeconds))",
            "deficit_seconds": "\(Int(verdict.deficitSeconds))",
            "basis": basis,
        ])
    }

    /// Swap writers for chunk rotation. MUST be called on the audio callback queue.
    /// Returns the old writers' file paths after finalizing them.
    func swapWriters(
        newSystemWriter: WavFileWriter,
        newMicWriter: WavFileWriter
    ) -> (systemPath: String, micPath: String) {
        // Finalize current writers
        systemWriter.finalize()
        micWriter.finalize()

        let oldSystemPath = systemWriter.path
        let oldMicPath = micWriter.path

        // Configure new writers with detected formats
        if let info = systemFormatInfo {
            newSystemWriter.setSampleRate(UInt32(info.rate))
            newSystemWriter.setChannelCount(UInt16(info.channels))
        }
        newMicWriter.setSampleRate(UInt32(AudioConverter.outputSampleRate))
        newMicWriter.setChannelCount(UInt16(AudioConverter.outputChannelCount))
        newSystemWriter.skipPeriodicSync = skipWavSync
        newMicWriter.skipPeriodicSync = skipWavSync

        // Atomic swap
        systemWriter = newSystemWriter
        micWriter = newMicWriter

        // Re-anchor the shared timeline for the new chunk: the new writers start at frame 0, so the
        // next buffer of either source becomes the new anchor and both tracks re-align (#96 / HOL-1).
        timelineAnchorPTS = nil
        micFramesWritten = 0
        systemFramesWritten = 0
        // Rotation resets only the per-chunk RATIO state; whether a track ever delivered is a
        // property of the whole recording and survives the reset (#179).
        systemPadMonitor.reset()
        micPadMonitor.reset()
        // Same chunk scoping as the pad monitors: without this a drop that fires in chunk 1 latches
        // `stickyDropReported` for the whole session, so a mismatch persisting into later chunks goes
        // unreported even as those chunks are written empty.
        stickyDropCount = 0
        stickyDropReported = false
        // Same reasoning: the timeline anchor itself resets per chunk (above), so a persistently
        // implausible clock across chunk boundaries must be reported per chunk too.
        timelineDeltaImplausibleReported = [:]

        return (oldSystemPath, oldMicPath)
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        // The mic is captured separately via AVCaptureSession (#96); the SCStream delivers system
        // audio only. `.microphone` is no longer registered as an output, so only `.audio` arrives.
        if type == .audio {
            handleSystemAudio(sampleBuffer)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Logger.audio.error("Stream stopped with error: \(error, privacy: .public)")
        // A benign audio-route change (e.g. AirPods HFP↔A2DP) stops the SCStream without a
        // process crash. Record it and hand off to the service's restart decision (#86) instead
        // of treating it as a terminal failure.
        record(.streamStopError, .anomaly, ["error": "\(error.localizedDescription)"])
        onStreamStopped?(error)
    }

    // MARK: - System audio

    private func handleSystemAudio(_ sampleBuffer: CMSampleBuffer) {
        guard accepting else { return }
        // Liveness stamp (#86) moved BELOW the sticky format gate — see the stamp site after it.
        //
        // It used to be stamped here, on every arrival, before any format-drop early return. That
        // made a stream whose buffers were all being DROPPED look perfectly healthy: the #86 restart
        // probe would see fresh arrivals, conclude frames had resumed, reset its restart budget, and
        // bless a stream writing nothing to disk. Liveness has to mean "we are recording", not "the
        // OS is still calling us". A muted remote is still counted as alive, because a muted remote
        // delivers buffers that PASS the gate — only writer-incompatible ones are excluded.

        // Per-buffer format tracking (#94): system audio is pinned to 48kHz mono by the stream
        // config, so the steady state is `.first` once then `.unchanged`. A writer-incompatible
        // `.changed` means a transient route anomaly — record it and DROP the buffer rather than
        // appending mismatched samples under the stale WAV header (council F9). The in-place
        // restart reuses the SAME handler/writers/tracker (it does NOT reset them), so if true
        // mid-stream rotation is ever needed the tracker + writer config must be reset explicitly.
        if let info = formatInfo(from: sampleBuffer) {
            let fmt = AudioStreamFormat(
                sampleRate: info.rate, channelCount: Int(info.channels),
                isFloat: info.isFloat, bitsPerChannel: Int(info.bitsPerChannel)
            )
            switch systemFormatTracker.observe(fmt) {
            case .first(let f):
                systemFormatInfo = info
                systemWriter.setSampleRate(UInt32(f.sampleRate))
                systemWriter.setChannelCount(UInt16(f.channelCount))
                Logger.audio.info("System audio: \(Int(f.sampleRate))Hz, \(f.channelCount)ch, \(f.isFloat ? "Float32" : "Int16", privacy: .public)")
                record(.systemFormatDetected, .info, [
                    "rate": "\(Int(f.sampleRate))", "channels": "\(f.channelCount)",
                    "sample": f.isFloat ? "float32" : "int16",
                ])
            case .unchanged:
                break
            case .changed(let from, let to):
                // Log the transition once (observe() reports `.unchanged` for the buffers that
                // follow, since it advances `current`). The sticky gate below is what actually
                // drops them — not this one-shot branch (council FV3).
                Logger.audio.error("System format changed mid-stream: \(Int(from.sampleRate))Hz/\(from.channelCount)ch → \(Int(to.sampleRate))Hz/\(to.channelCount)ch")
                record(.formatChanged, .anomaly, [
                    "from": "\(Int(from.sampleRate))Hz/\(from.channelCount)ch",
                    "to": "\(Int(to.sampleRate))Hz/\(to.channelCount)ch",
                ])
            }

            // Sticky drop: skip ANY buffer whose format is writer-incompatible with the format the
            // writer is actually configured for (set once in `.first`), independent of observe()'s
            // transient/sustained distinction. A single dropped run is harmless — the paired
            // didStopWithError drives the #86 restart that resumes cleanly (council FV3, F9).
            if let cfg = systemFormatInfo {
                let configured = AudioStreamFormat(
                    sampleRate: cfg.rate, channelCount: Int(cfg.channels),
                    isFloat: cfg.isFloat, bitsPerChannel: Int(cfg.bitsPerChannel)
                )
                if !configured.isWriterCompatible(with: fmt) {
                    noteStickyDrop(configured: configured, incoming: fmt)
                    return
                }
            }
        }

        // Liveness (#86): a buffer we can actually WRITE arrived. Stamped after the gate so dropped
        // buffers can never masquerade as a healthy stream.
        systemBufferArrival.withLock { $0 = DispatchTime.now().uptimeNanoseconds }
        // Re-arm on recovery: a stream that resumes and then fails again in the same chunk is a
        // second, separate event, and swallowing it would hide the later half of the recording
        // going missing. The latch only exists to stop one sustained failure logging per buffer.
        stickyDropCount = 0
        stickyDropReported = false

        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var lengthAtOffset = 0, totalLength = 0
        var rawPtr: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            blockBuffer, atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset, totalLengthOut: &totalLength,
            dataPointerOut: &rawPtr
        )
        guard status == kCMBlockBufferNoErr, let ptr = rawPtr else { return }

        // Pad the system track to its shared-timeline position before appending — fills a dropped or
        // #86-restarted run, and the startup offset when the mic anchored the timeline first (HOL-1).
        let sysRate = systemFormatInfo.map { $0.rate } ?? AudioConverter.outputSampleRate
        let (sysPad, sysGap) = timelineSilencePad(
            into: systemWriter, framesWritten: systemFramesWritten, rate: sysRate,
            pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer), label: "system"
        )
        systemFramesWritten += sysPad
        totalSystemFramesWritten += sysPad
        totalSystemPadFrames += sysPad

        let isFloat = isFloatFormat(from: sampleBuffer)
        var dataFrames: Int64 = 0
        if isFloat {
            let count = totalLength / MemoryLayout<Float32>.size
            ptr.withMemoryRebound(to: Float32.self, capacity: count) { floatPtr in
                systemWriter.append(UnsafeBufferPointer(start: floatPtr, count: count))
            }
            systemFramesWritten += Int64(count)
            totalSystemFramesWritten += Int64(count)
            dataFrames = Int64(count)
        } else {
            let count = totalLength / MemoryLayout<Int16>.size
            ptr.withMemoryRebound(to: Int16.self, capacity: count) { int16Ptr in
                systemWriter.appendInt16(UnsafeBufferPointer(start: int16Ptr, count: count))
            }
            systemFramesWritten += Int64(count)
            totalSystemFramesWritten += Int64(count)
            dataFrames = Int64(count)
        }
        noteWritten(dataFrames, track: .system)
        gateOpenSystemFrames.add(sysPad + dataFrames, gateOpen: systemGateOpen?() ?? true)
        notePadding(
            systemPadMonitor.record(padFrames: sysPad, dataFrames: dataFrames, rate: sysRate, gapFrames: sysGap),
            track: "system")
    }

    /// Append pre-normalized 48 kHz mono Int16 system samples from the Core Audio output tap (#103,
    /// phase 2). Unlike `handleSystemAudio`, there is no per-buffer format tracking: `SystemTapSession`
    /// converts at the source, so the format is a fixed canonical 48 kHz/1ch/Int16 by construction and
    /// the writer is pinned once. Stamps the #86 liveness arrival and timeline-pads exactly like the SCK
    /// path, so the shared mic/system anchor, chunk rotation, and stereo-AAC archive behave identically.
    /// MUST be called on the capture service's audio queue (the tap's IOProc is dispatched there).
    /// `lead` is what the tap callback measured before this call (#247). The cycle is NOT closed here:
    /// the service still runs its tap-guard pass over the samples before the IOProc block returns, and
    /// the HAL waits for that too. The caller hands the returned cycle to `endSystemCycle` as its last
    /// act. nil = nothing was written (sealed, or no samples): no cycle to close.
    func appendSystemSamples(_ samples: [Int16], pts: CMTime, lead: TapCycleLead) -> OpenTapCycle? {
        guard accepting else { return nil }
        // Liveness stamp (#86): a real system buffer arrived, independent of energy. Harmless for the
        // tap (it has no in-place-restart probe), but keeps the field honest for any shared reader.
        systemBufferArrival.withLock { $0 = DispatchTime.now().uptimeNanoseconds }
        noteRealAudio(samples, track: .system)
        guard !samples.isEmpty else { return nil }

        // Pin the writer to the canonical tap format exactly once. swapWriters re-applies systemFormatInfo
        // to each rotated writer, so chunk rotation keeps the format without re-detecting. The
        // systemFormatDetected diagnostic is emitted by SystemTapSession with the REAL source rate — NOT
        // here (a hardcoded 48000 would overwrite that truth in provenance and hide a rate mismatch).
        if systemFormatInfo == nil {
            let rate = AudioConverter.outputSampleRate
            systemFormatInfo = FormatInfo(rate: rate, channels: 1, isFloat: false, bitsPerChannel: 16)
            systemWriter.setSampleRate(UInt32(rate))
            systemWriter.setChannelCount(1)
            Logger.audio.info("System audio (tap): normalized \(Int(rate))Hz, 1ch, Int16")
        }

        let rate = systemFormatInfo?.rate ?? AudioConverter.outputSampleRate
        // Stage timing (#247). The writer counts the ticks it spends in `fsync`; reading that counter
        // around the pad and around the append splits each of them into "write" and "sync".
        let syncBefore = systemWriter.syncTicks
        let padStartTicks = mach_absolute_time()
        let (pad, gap) = timelineSilencePad(
            into: systemWriter, framesWritten: systemFramesWritten, rate: rate, pts: pts, label: "system"
        )
        let padEndTicks = mach_absolute_time()
        let syncAfterPad = systemWriter.syncTicks
        systemFramesWritten += pad
        totalSystemFramesWritten += pad
        totalSystemPadFrames += pad
        samples.withUnsafeBufferPointer { systemWriter.appendInt16($0) }
        let writeEndTicks = mach_absolute_time()
        let syncAfterWrite = systemWriter.syncTicks
        systemFramesWritten += Int64(samples.count)
        totalSystemFramesWritten += Int64(samples.count)
        noteWritten(Int64(samples.count), track: .system)
        // One lock for both: the gate's last reading and the idle readings since the last append (taken).
        let gate = systemTapGate?() ?? (open: true, idle: OutputIdleLatch.Reading())
        gateOpenSystemFrames.add(pad + Int64(samples.count), gateOpen: gate.open)
        // A pause in the tap's IO ends here: counted for the record, raised when no idle reading or sleep explains it.
        if lead.pausedSeconds > 0, systemIOPauses.note(seconds: lead.pausedSeconds, during: gate.idle) {
            record(.tapIOPause, .anomaly, [
                "source": "system-tap",
                "seconds": String(format: "%.2f", lead.pausedSeconds),
                "idle_ticks": "\(gate.idle.idleTicks)",
                "pauses": "\(systemIOPauses.count)",
            ])
        }
        // The tap path is where the 2026-08-04 corruption was written. This is its tripwire. A pad that covers
        // a stretch with nothing playing (the tap's IO stops then, gotcha 78) is not a deficit, up to what the
        // watchdog's ticks saw of it.
        notePadding(
            systemPadMonitor.record(
                padFrames: pad, dataFrames: Int64(samples.count), rate: rate, gapFrames: gap,
                idleSeconds: gate.idle.idleSecondsAtMost),
            track: "system")
        return OpenTapCycle(
            lead: lead,
            stages: IOCycleStats.writeStages(
                padded: pad > 0, padStart: padStartTicks, padEnd: padEndTicks, writeEnd: writeEndTicks,
                syncBefore: syncBefore, syncAfterPad: syncAfterPad, syncAfterWrite: syncAfterWrite),
            writeEndTicks: writeEndTicks)
    }

    /// Close the tap cycle `appendSystemSamples` left open (#247). The tap's sample closure calls this
    /// as its LAST statement, after its guard pass, so the system track's total runs to the point where
    /// the IOProc block returns to the HAL, as the mic's runs to the end of its callback. On the audio queue.
    func endSystemCycle(_ open: OpenTapCycle) {
        noteIOCycle(
            track: .system, startTicks: open.lead.startTicks, queueWaitTicks: open.lead.queueWaitTicks,
            convertTicks: open.lead.convertTicks, stages: open.stages, writeEndTicks: open.writeEndTicks)
    }

    // MARK: - Mic audio (normalized via AudioConverter)

    /// Append a microphone sample buffer captured by the decoupled `AVCaptureSession` (#96). MUST be
    /// called on the capture service's audio queue — the same serial queue as system-audio callbacks,
    /// writer swaps, and finalize — so all writer access stays single-threaded.
    func appendMicSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        // #247: where the mic cycle's total starts. There is no "enqueued at" time for a mic buffer
        // (its PTS is when its first sample was captured), so the mic has no queue-wait stage.
        micCycleStartTicks = mach_absolute_time()
        guard accepting else { return }
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)
        else { return }

        let channels = Int(asbd.pointee.mChannelsPerFrame)
        let rate = asbd.pointee.mSampleRate

        // The mic comes from a dedicated AVCaptureSession now (#96), which hands us the OS-fused MONO
        // for the built-in mic — so its raw 3-capsule beamforming array is no longer exposed here. A
        // multichannel format still arrives from pro USB interfaces (>2ch). Those channels are
        // undifferentiated, so we average them all into mono (see MultichannelDownmix) rather than
        // dropping the buffer or wastefully keeping one; <=2ch takes the normal converter path below.
        if channels > 2 {
            // handleMultichannelMic records the format (supported or not) exactly once — recording it
            // here too would toggle the dedup key every buffer and flood the ring (council REG-1).
            handleMultichannelMic(sampleBuffer, channels: channels, rate: rate, asbd: asbd)
            return
        }

        guard let inputFormat = AVAudioFormat(streamDescription: asbd) else {
            recordMicFormatIfChanged(rate: rate, channels: channels, supported: false)
            Logger.audio.error("Mic audio: unsupported format — rate=\(rate) ch=\(channels) flags=\(asbd.pointee.mFormatFlags)")
            return
        }
        recordMicFormatIfChanged(rate: rate, channels: channels, supported: true)
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0 else { return }

        // Extract AVAudioPCMBuffer from CMSampleBuffer
        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(frameCount)) else {
            Logger.audio.error("Failed to create PCM buffer for mic audio")
            return
        }
        pcmBuffer.frameLength = AVAudioFrameCount(frameCount)

        // Sample width from the format, NOT from which channel-data accessor is non-nil — that
        // inference is what broke stereo mics: interleaved buffers do NOT have nil `floatChannelData`
        // (they expose one interleaved plane), so branching on it sent interleaved stereo down the
        // planar path where the clamp omitted the channel count and dropped half of every buffer.
        // `mBytesPerFrame` rather than `mBitsPerChannel / 8`: a 24-bit-in-4-byte container has 24 bits
        // per channel but occupies 4, and memcpy needs the byte width.
        let asbdPtr = inputFormat.streamDescription
        let planeChannels = max(1, Int(inputFormat.channelCount))
        let frameBytes = Int(asbdPtr.pointee.mBytesPerFrame)
        let bytesPerSample = frameBytes > 0
            ? (inputFormat.isInterleaved ? frameBytes / planeChannels : frameBytes)
            : Int(asbdPtr.pointee.mBitsPerChannel) / 8
        guard bytesPerSample > 0 else { return }

        // Let CoreMedia hand us a structured AudioBufferList instead of reasoning about the block
        // buffer's internal layout ourselves. A `CMBlockBuffer` may be composed of several
        // DISCONTIGUOUS memory blocks — one per plane is a valid layout — and it may 16-byte-align
        // each plane, so computing a plane's address as `base + index * planeCapacity` can read into
        // arbitrary memory. `CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer` exists exactly
        // because that layout is not a contract; it returns one `AudioBuffer` per plane (or a single
        // one when interleaved), each with its own pointer and true byte count. Copying buffer-to-
        // buffer then handles both layouts with no arithmetic and no assumptions.
        var ablSize = 0
        var status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &ablSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: nil
        )
        guard status == noErr, ablSize > 0 else { return }
        let ablRaw = UnsafeMutableRawPointer.allocate(
            byteCount: ablSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { ablRaw.deallocate() }
        let ablPtr = ablRaw.bindMemory(to: AudioBufferList.self, capacity: 1)
        // `retainedBlockBuffer` owns the memory the buffer list points into — it must outlive the copy.
        var retainedBlockBuffer: CMBlockBuffer?
        status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: ablSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &retainedBlockBuffer
        )
        guard status == noErr else { return }

        var copiedBytes = 0
        withExtendedLifetime(retainedBlockBuffer) {
            let source = UnsafeMutableAudioBufferListPointer(ablPtr)
            let destination = UnsafeMutableAudioBufferListPointer(pcmBuffer.mutableAudioBufferList)
            let planes = min(source.count, destination.count)
            guard planes > 0 else { return }
            // A short buffer shortens whichever plane it lands on, so the usable frame count is the
            // MINIMUM across planes — taking plane 0's would leave the others' tails as uninitialised
            // heap, which the converter turns into a noise blip rather than the silence it resembles.
            var minPlaneBytes = Int.max
            for index in 0..<planes {
                // A skipped plane is NOT a smaller copy — it is an unwritten destination plane full
                // of whatever the allocator left there, which the converter would read as audio for
                // the whole (unshrunk) frameLength. There is no partial success worth salvaging on a
                // multi-channel buffer, so drop it.
                guard let srcPtr = source[index].mData,
                      let dstPtr = destination[index].mData else {
                    Logger.audio.error("Mic buffer plane \(index, privacy: .public) has no data pointer — dropping the buffer rather than converting uninitialised memory")
                    minPlaneBytes = 0
                    break
                }
                // Clamp to the destination too: a route change can briefly deliver more bytes than
                // frameLength implies, and an unbounded memcpy would overrun the allocation (#94).
                let bytes = min(Int(source[index].mDataByteSize), Int(destination[index].mDataByteSize))
                memcpy(dstPtr, srcPtr, bytes)
                minPlaneBytes = min(minPlaneBytes, bytes)
            }
            copiedBytes = minPlaneBytes == Int.max ? 0 : minPlaneBytes
        }

        // Trust the bytes that actually arrived, not the frame count the source claimed. A short
        // buffer would otherwise leave an uninitialised tail that the converter turns into a noise
        // blip rather than the silence it looks like.
        let usableFrames = PCMCopyPlan.usableFrames(
            copiedBytes: copiedBytes,
            channelCount: Int(inputFormat.channelCount),
            bytesPerSample: bytesPerSample,
            isInterleaved: inputFormat.isInterleaved)
        guard usableFrames > 0 else { return }
        if usableFrames < Int(pcmBuffer.frameLength) {
            Logger.audio.warning(
                "Mic buffer short: \(copiedBytes, privacy: .public) bytes \(inputFormat.isInterleaved ? "(all channels)" : "(per plane)", privacy: .public) yielded \(usableFrames, privacy: .public) of \(frameCount, privacy: .public) frames"
            )
            pcmBuffer.frameLength = AVAudioFrameCount(usableFrames)
        }

        do {
            let result = try micConverter.convert(pcmBuffer)
            appendAlignedMic(result.samples, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        } catch {
            Logger.audio.error("Mic audio conversion failed: \(error, privacy: .public)")
            noteMicConverterFailure(error)
        }
    }

    /// Surface a converter failure that was previously only logged (#196) — a format the converter
    /// can't handle fails on EVERY buffer, so this fires once per session (not once per buffer,
    /// which would flood the diagnostic ring the way the original pad bug's per-buffer log did).
    private func noteMicConverterFailure(_ error: Error) {
        guard !micConverterFailureReported else { return }
        micConverterFailureReported = true
        record(.converterFailure, .anomaly, ["source": "mic", "error": "\(error)"])
    }

    /// Append converted 48 kHz mono mic samples, first padding the mic track to its shared-timeline
    /// position so it stays aligned with system audio (#96 / council HOL-1).
    private func appendAlignedMic(_ samples: [Int16], pts: CMTime) {
        // #247: both callers come straight from the converter, so this is the end of "convert".
        let convertEndTicks = mach_absolute_time()
        // Liveness is judged on `MicCaptureSession`'s heartbeat (§4.2), not here.
        noteRealAudio(samples, track: .mic)

        let syncBefore = micWriter.syncTicks
        let padStartTicks = mach_absolute_time()
        let (pad, gap) = timelineSilencePad(
            into: micWriter, framesWritten: micFramesWritten,
            rate: AudioConverter.outputSampleRate, pts: pts, label: "mic"
        )
        let padEndTicks = mach_absolute_time()
        let syncAfterPad = micWriter.syncTicks
        micFramesWritten += pad
        totalMicFramesWritten += pad
        totalMicPadFrames += pad
        samples.withUnsafeBufferPointer { micWriter.appendInt16($0) }
        let writeEndTicks = mach_absolute_time()
        let syncAfterWrite = micWriter.syncTicks
        micFramesWritten += Int64(samples.count)
        totalMicFramesWritten += Int64(samples.count)
        noteWritten(Int64(samples.count), track: .mic)
        notePadding(
            micPadMonitor.record(padFrames: pad, dataFrames: Int64(samples.count),
                                 rate: AudioConverter.outputSampleRate, gapFrames: gap),
            track: "mic")
        if !samples.isEmpty, samples.allSatisfy({ $0 == 0 }) { micExactZeroFrames += Int64(samples.count) }
        noteExactZeroMic(
            micExactZeroMonitor.record(samples: samples, rate: AudioConverter.outputSampleRate))
        noteIOCycle(
            track: .mic, startTicks: micCycleStartTicks, queueWaitTicks: 0,
            convertTicks: IOCycleStats.elapsed(from: micCycleStartTicks, to: convertEndTicks),
            stages: IOCycleStats.writeStages(
                padded: pad > 0, padStart: padStartTicks, padEnd: padEndTicks, writeEnd: writeEndTicks,
                syncBefore: syncBefore, syncAfterPad: syncAfterPad, syncAfterWrite: syncAfterWrite),
            writeEndTicks: writeEndTicks)
    }

    /// The mic moved onto an input known to deliver silence and `micDigitalSilence` was raised at once
    /// (#315): the first real audio must clear it even though no run was reported. Audio-queue only.
    func expectMicSilence() {
        micExactZeroMonitor.expectSilence()
    }

    /// Surface a sustained run of exact-zero mic samples (#193) — a mic that is delivering but
    /// hardware-muted (canonical case: MacBook lid closed, built-in mic stays the default input).
    /// Fires live (via `onLiveAnomaly`), unlike most anomalies here, because this is exactly the
    /// class the issue exists to catch EARLY: "notify during the recording, while there is still
    /// time to fix it."
    private func noteExactZeroMic(_ verdict: ExactZeroRunMonitor.Verdict) {
        if verdict == .resumed { onMicAudioResumed?(); return }
        guard case .silentRun(let seconds) = verdict else { return }
        let message = "The microphone has delivered \(Int(seconds))s of pure digital silence — it may be hardware-muted (e.g. the lid is closed on the built-in mic)."
        Logger.audio.error("Mic exact-zero run: \(Int(seconds), privacy: .public)s of exact-zero samples — \(message, privacy: .public)")
        record(.exactZeroMic, .anomaly, ["seconds": "\(Int(seconds))"])
        onLiveAnomaly?(.exactZeroMic, message)
    }

    /// Report the first non-zero REAL batch on `track`, once per handler. Only ever fed captured
    /// samples, never timeline padding. The scan stops for good once the track has reported.
    private func noteRealAudio(_ samples: [Int16], track: CaptureTrack) {
        guard !realAudioReported.contains(track), samples.contains(where: { $0 != 0 }) else { return }
        realAudioReported.insert(track)
        onRealAudio?(track)
    }

    /// Insert leading/gap silence into `writer` so its next sample lands at this buffer's position on
    /// the shared mic/system timeline, and return the number of silence frames written (the caller
    /// adds it to that track's counter) with the gap it measured before the cap (`TimelinePad`, for
    /// `PadRatioMonitor`'s budget). Pins BOTH tracks to ONE anchor — the first buffer of either
    /// source — so whichever source starts later gets leading silence and any mid-stream gap
    /// (AVCaptureSession recovery, a dropped or #86-restarted system run) is filled. Never trims; only
    /// catches a track up when it is behind. Guards the Int64 conversion against a cross-source PTS
    /// clock mismatch, which could otherwise be non-finite/huge and TRAP on the audio thread.
    private func timelineSilencePad(
        into writer: WavFileWriter, framesWritten: Int64, rate: Double, pts: CMTime, label: StaticString
    ) -> (pad: Int64, gap: Int64) {
        if timelineAnchorPTS == nil, pts.isValid {
            timelineAnchorPTS = pts
            Logger.audio.info("Mic/system timeline anchored by \(label) at \(CMTimeGetSeconds(pts))s")
        }
        guard let anchor = timelineAnchorPTS, anchor.isValid, pts.isValid else { return (0, 0) }
        let deltaSeconds = CMTimeSubtract(pts, anchor).seconds
        // Reject only a genuinely impossible delta (non-finite, negative, or > 24h), which would TRAP
        // the Int64 conversion below on the audio thread on a cross-source PTS clock-epoch mismatch.
        // The ceiling must stay well above any real per-chunk delta: the anchor resets every chunk
        // rotation (swapWriters) so this delta is bounded by ONE chunk's length — and chunkDurationMinutes
        // has NO upper bound (min 10), so a 60-min+ chunk is legitimate and must still align. An earlier
        // 1h cap wrongly rejected it (council CONV-2). Actual silence is separately clamped to 60s below.
        let maxPlausibleDelta = 86_400.0  // 24h — clearly garbage for any single meeting chunk
        guard deltaSeconds.isFinite, deltaSeconds >= 0, deltaSeconds < maxPlausibleDelta else {
            if !deltaSeconds.isFinite || deltaSeconds >= maxPlausibleDelta {
                Logger.audio.error("Timeline \(label) delta \(deltaSeconds)s implausible (PTS clock mismatch?) — skipping alignment")
                // Previously logged only (#196) — a skipped alignment leaves neither real frames nor
                // compensating padding for this gap, which `PadRatioMonitor` cannot see (it only ever
                // judges what actually got appended). One-shot per chunk so a persistently implausible
                // clock doesn't flood the ring.
                let trackKey = "\(label)"
                if timelineDeltaImplausibleReported[trackKey] != true {
                    timelineDeltaImplausibleReported[trackKey] = true
                    record(.timelineDeltaImplausible, .anomaly, [
                        "track": trackKey, "delta_seconds": "\(deltaSeconds)",
                    ])
                }
            }
            return (0, 0)
        }
        let target = Int64((deltaSeconds * rate).rounded())
        let (pad, gap) = TimelinePad.plan(targetFrames: target, framesWritten: framesWritten, rate: rate)
        guard pad > 0 else { return (0, 0) }
        if gap > pad {  // a pathological gap, clamped at `TimelinePad.capSeconds` of silence
            Logger.audio.error("Timeline \(label) gap \(Int(Double(gap) / rate))s exceeds 60s cap — clamping")
            // Previously logged only (#196) — the untruncated remainder of the gap leaves mic/system
            // desynced for the rest of this chunk.
            record(.padCapExceeded, .anomaly, [
                "track": "\(label)", "gap_seconds": "\(Int(Double(gap) / rate))",
            ])
        }
        Logger.audio.info("Timeline: padding \(Int(Double(pad) / rate * 1000))ms silence into \(label)")
        let silence = [Int16](repeating: 0, count: Int(pad))
        silence.withUnsafeBufferPointer { writer.appendInt16($0) }
        return (pad, gap)
    }

    /// Consecutive buffers rejected by the sticky format gate. Reset by the first accepted buffer.
    private var stickyDropCount = 0
    private var stickyDropReported = false

    /// A sustained run of dropped buffers means the system track has stopped growing while the stream
    /// still appears to run. The gate itself is correct — appending mismatched samples under a stale
    /// WAV header would be worse — but dropping silently is how a recording ends up half-empty with
    /// nothing to show for it. One drop is a transient; hundreds is a broken recording.
    private func noteStickyDrop(configured: AudioStreamFormat, incoming: AudioStreamFormat) {
        stickyDropCount += 1
        // ~100 buffers is a couple of seconds of audio — long past "transient", short of alarmist.
        guard stickyDropCount >= 100, !stickyDropReported else { return }
        stickyDropReported = true
        Logger.audio.error(
            """
            System audio: \(self.stickyDropCount, privacy: .public) consecutive buffers dropped — stream \
            delivers \(Int(incoming.sampleRate), privacy: .public)Hz/\(incoming.channelCount, privacy: .public)ch \
            but the writer is configured for \(Int(configured.sampleRate), privacy: .public)Hz/\(configured.channelCount, privacy: .public)ch. \
            The system track is no longer being written.
            """
        )
        record(.sustainedFormatDrop, .anomaly, [
            "reason": "sustained sticky format drop — system track not being written",
            "configured": "\(Int(configured.sampleRate))Hz/\(configured.channelCount)ch",
            "incoming": "\(Int(incoming.sampleRate))Hz/\(incoming.channelCount)ch",
            "dropped_buffers": "\(stickyDropCount)",
        ])
    }

    /// Surface a track that is mostly fabricated silence. Fires at most once per track per CHUNK —
    /// the original failure's per-buffer pad log fired ~57,000 times and told nobody anything.
    private func notePadding(_ verdict: PadRatioMonitor.Verdict, track: String) {
        guard case .excessive(let ratio, let paddedSeconds, let totalSeconds) = verdict else { return }
        Logger.audio.error(
            """
            \(track, privacy: .public) track is \(Int(ratio * 100), privacy: .public)% fabricated silence \
            (\(Int(paddedSeconds), privacy: .public)s padded of \(Int(totalSeconds), privacy: .public)s). \
            The device is delivering fewer frames than its declared rate implies — the recording holds \
            the right duration but its content is compromised.
            """
        )
        record(.excessivePadding, .anomaly, [
            "track": track,
            "ratio": String(format: "%.3f", ratio),
            "padded_seconds": "\(Int(paddedSeconds))",
            "total_seconds": "\(Int(totalSeconds))",
        ])
    }

    /// Record the mic input format, but only when it CHANGES — so a mid-stream mic switch (and an
    /// unsupported format) lands in diagnostics/provenance, not just the first format seen (#95).
    private func recordMicFormatIfChanged(rate: Double, channels: Int, supported: Bool) {
        let key = "\(Int(rate))Hz/\(channels)ch\(supported ? "" : "/unsupported")"
        guard key != lastMicFormatKey else { return }
        lastMicFormatKey = key
        let severity: CaptureEvent.Severity = supported ? (channels > 2 ? .warning : .info) : .anomaly
        record(.micFormatDetected, severity, [
            "rate": "\(Int(rate))", "channels": "\(channels)", "supported": "\(supported)",
        ])
    }

    /// Capture a multichannel (3+) mic by averaging its interleaved channels into a single mono buffer
    /// the AudioConverter can normalize. The channels are undifferentiated (positionless "Discrete"
    /// layout), so an equal-weight average is the correct mixdown and beats picking one channel on SNR.
    /// Handles both float and packed 16-bit-int interleaved input (pro USB interfaces are int); any
    /// other layout is recorded as an anomaly and dropped (council CONC-2).
    private func handleMultichannelMic(
        _ sampleBuffer: CMSampleBuffer, channels: Int, rate: Double,
        asbd: UnsafePointer<AudioStreamBasicDescription>
    ) {
        let isFloat = asbd.pointee.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let bits = Int(asbd.pointee.mBitsPerChannel)
        // Average float or packed 16-bit integer interleaved channels. Anything else (e.g. 24/32-bit
        // int) is genuinely unhandled — record it as an anomaly (not a silent loss) and drop.
        guard isFloat || bits == 16 else {
            recordMicFormatIfChanged(rate: rate, channels: channels, supported: false)
            Logger.audio.error("Mic audio: unhandled \(bits)-bit non-float \(channels)ch format — dropping")
            return
        }
        recordMicFormatIfChanged(rate: rate, channels: channels, supported: true)
        let frameCount = Int(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frameCount > 0,
              let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let monoBuffer = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(frameCount)),
              let dst = monoBuffer.floatChannelData?[0],
              let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer)
        else { return }
        monoBuffer.frameLength = AVAudioFrameCount(frameCount)

        var lengthAtOffset = 0, totalLength = 0
        var rawPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
            blockBuffer, atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset, totalLengthOut: &totalLength, dataPointerOut: &rawPtr
        ) == kCMBlockBufferNoErr, let ptr = rawPtr else { return }

        let written: Int
        if isFloat {
            let srcCount = totalLength / MemoryLayout<Float32>.size
            written = ptr.withMemoryRebound(to: Float32.self, capacity: srcCount) { src in
                MultichannelDownmix.averageInterleavedToMono(
                    src, srcCount: srcCount, channels: channels, into: dst, frameCount: frameCount
                )
            }
        } else {
            let srcCount = totalLength / MemoryLayout<Int16>.size
            written = ptr.withMemoryRebound(to: Int16.self, capacity: srcCount) { src in
                MultichannelDownmix.averageInterleavedInt16ToMono(
                    src, srcCount: srcCount, channels: channels, into: dst, frameCount: frameCount
                )
            }
        }
        guard written > 0 else { return }
        monoBuffer.frameLength = AVAudioFrameCount(written)

        do {
            let result = try micConverter.convert(monoBuffer)
            appendAlignedMic(result.samples, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        } catch {
            Logger.audio.error("Mic audio conversion failed (multichannel): \(error, privacy: .public)")
            noteMicConverterFailure(error)
        }
    }

    // MARK: - Format helpers (system audio only)

    private struct FormatInfo {
        let rate: Double
        let channels: UInt32
        let isFloat: Bool
        let bitsPerChannel: UInt32
    }

    private func formatInfo(from buf: CMSampleBuffer) -> FormatInfo? {
        guard let fmt = CMSampleBufferGetFormatDescription(buf),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt) else { return nil }
        let p = asbd.pointee
        return FormatInfo(
            rate: p.mSampleRate,
            channels: p.mChannelsPerFrame,
            isFloat: p.mFormatFlags & kAudioFormatFlagIsFloat != 0,
            bitsPerChannel: p.mBitsPerChannel
        )
    }

    private func isFloatFormat(from buf: CMSampleBuffer) -> Bool {
        return formatInfo(from: buf)?.isFloat ?? true
    }
}

/// A tap cycle whose samples are written but which is not over (#247): what `appendSystemSamples`
/// measured, kept until the tap's sample closure has finished its guard pass. Seven integers, by value.
struct OpenTapCycle {
    let lead: TapCycleLead
    let stages: (pad: UInt64, write: UInt64, sync: UInt64)
    /// Host-clock ticks at the end of the samples' write: where the "check" stage starts.
    let writeEndTicks: UInt64
}
