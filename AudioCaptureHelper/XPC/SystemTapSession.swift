import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import os
import TranscriberCore

/// Captures **system output audio** via a Core Audio *global output* process tap
/// (`AudioHardwareCreateProcessTap` + a private aggregate device + an `AudioDeviceIOProc`), as the
/// selectable alternative to the ScreenCaptureKit system stream (#103, phase 2).
///
/// Why this exists: SCK captures only *shareable content* audio, so it returns silence for
/// Continuity / iPhone-relay telephony and some VoIP — validated on-device (the phase-1 spike measured
/// the tap 15–45 dB above SCK's noise floor for a real relayed call). A global output tap captures a
/// **strict superset** of SCK: all system output regardless of which process or output device produced
/// it. The phase-1 spike also confirmed the tap is **route-independent for content** — the aggregate's
/// main sub-device only supplies a clock; the captured audio is the whole system mix.
///
/// Pipeline fit: this is a drop-in for the SCK system source. Each tap buffer (float32 @ the output
/// device's rate, usually stereo) is normalized to Parley's canonical **48 kHz mono Int16** via the
/// same `AudioConverter` the mic path uses, then handed to `AudioOutputHandler.appendSystemSamples`
/// exactly as SCK buffers feed `handleSystemAudio`. Everything downstream (timeline anchor, chunk
/// rotation, stereo-AAC archive, VAD, diarization, echo-dedup) is unchanged. The mic path (#96,
/// `MicCaptureSession`) is untouched.
///
/// Concurrency: the IOProc block is dispatched on the capture service's single persistent `audioQueue`
/// (the `deliveryQueue`), so tap appends serialize with mic appends, chunk-rotation writer swaps, and
/// finalization on ONE serial queue — preserving the single-writer-queue invariant. Running file I/O on
/// this queue cannot glitch playback: the tap only receives *copies* of the output mix; it does not
/// drive the real output device.
final class SystemTapSession {
    private let deliveryQueue: DispatchQueue
    /// Delivers normalized 48 kHz mono Int16 system samples + a host-clock PTS (aligned with the mic's
    /// AVCapture PTS — both are mach host time) on the `deliveryQueue`, with what this callback measured
    /// of its own cycle so far (#247).
    private let onSamples: ([Int16], CMTime, TapCycleLead) -> Void
    /// Records a diagnostic event (build, rebuild, error) into the helper's anomaly ring.
    var onEvent: ((CaptureEventKind, CaptureEvent.Severity, [String: String]) -> Void)?
    /// The result of every mid-session rebuild, on `configQueue`: (rung, token, succeeded, reason).
    /// Token 0 = a rebuild the healing ladder did not order (output change, rate drift, permission).
    var onRebuildResult: ((TapRecoveryLadder.Rung, Int, Bool, String) -> Void)?
    /// An aggregate listener fired (fourcc: "goin" (value 0 only), "stpd", "diff", "agrp"), on
    /// `monitorQueue`. Accelerators only (§5): the liveness driver checks the heartbeat, never a blind rebuild.
    var onAggregateEvent: ((String) -> Void)?
    /// coreaudiod restarted (`srst`), on `monitorQueue`: every Core Audio object id this session holds
    /// is dead. The caller jumps to the top rung (new tap + aggregate + listeners, §5).
    var onServiceRestarted: (() -> Void)?
    /// Invoked on the config queue after every successful build or rebuild, so the caller can check the
    /// System Audio Recording permission the new aggregate started with (#220).
    var onBuilt: (() -> Void)?
    /// Invoked on the config queue after every successful build or rebuild, once the new aggregate
    /// generation is committed: the liveness watchdog re-arms the system track from here (§4.2).
    var onGenerationChanged: (() -> Void)?

    /// Stamped as the FIRST statement of every IOProc callback, whatever the guards below decide: a
    /// heartbeat means "the OS called us" (§4.2). Lock-only, read from the watchdog's queue.
    private let heartbeat = OSAllocatedUnfairLock<(nanos: UInt64, count: Int)>(initialState: (0, 0))
    /// Aggregate generation, bumped on every successful build/rebuild. Guarded by `stateLock`.
    private var generation = 0

    /// Converts each tap buffer (float32 @ output rate, stereo) → 48 kHz mono Int16. Reused across
    /// IOProc invocations; only ever touched on `deliveryQueue` (serial), so no lock needed.
    private let converter = AudioConverter()
    /// One-shot latch for the converter-failure anomaly (#196); only ever touched on
    /// `deliveryQueue`, same as `converter`.
    private var converterFailureReported = false

    /// Serializes every build / output-switch rebuild / stop so a HAL output-change rebuild can't race
    /// a user stop into two aggregate devices. `AudioDeviceStart`/destroy happen here, never under
    /// `stateLock`.
    private let configQueue = DispatchQueue(label: "system-tap.config")
    /// Mark `configQueue` / `monitorQueue`, so `stop()` never `sync`s onto the queue it is already on:
    /// `deinit` calls `stop()`, and the last reference can drop inside a block on either queue (B-M4).
    private let configQueueKey = DispatchSpecificKey<Bool>()
    private let monitorQueueKey = DispatchSpecificKey<Bool>()
    /// Guards the CoreAudio object ids + the listener block + stopping flag. A leaf lock — its critical
    /// sections never call CoreAudio — so it can't deadlock with `configQueue`.
    private let stateLock = DispatchQueue(label: "system-tap.state")

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var tapUUID: String?
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var tapFormat: AVAudioFormat?
    private var bytesPerFrame: UInt32 = 0
    /// Buffers the tap's one stream fills per IO cycle (`TapInputLayout.buffersPerStream`), published with
    /// `tapFormat`: the IOProc never reads a cycle that brings more (`TapInputLayout`).
    private var tapBuffers = 1
    private var isStopping = false
    /// Whether this build's input layout was found changed under the capture and reported (reset when a build
    /// publishes its format: a cycle that read the format belongs to that build, `AudioDeviceStop` waits for it),
    /// and the rebuilds that ordered this session (`TapInputLayout.maxLayoutRebuilds`). Under `stateLock`.
    private var layoutFaultReported = false
    private var layoutRebuilds = 0

    /// Serial queue the HAL property-listener block runs on (never the audio/main queue).
    private let monitorQueue = DispatchQueue(label: "system-tap.device-monitor")
    /// Retained so the SAME reference can be passed to remove it (Swift boxes a fresh block per call).
    private var outputListenerBlock: AudioObjectPropertyListenerBlock?
    /// The current aggregate's `goin`/`stpd`/`diff`/`agrp` listeners (§5), retained for removal in
    /// `teardownIO`. Guarded by `stateLock`.
    private var aggregateListenerBlocks: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    /// Second HAL listener, on the device LIST. The default-output listener cannot cover us any more:
    /// re-anchoring means our clock is routinely some device the user never selected, and when that
    /// one is unplugged no default-output notification fires. The IOProc then stalls forever — and a
    /// stall is invisible to the rate-drift watchdog, which only runs when buffers arrive. Mirrors
    /// what `MicCaptureSession` has always done (gotcha #55).
    private var deviceListListenerBlock: AudioObjectPropertyListenerBlock?
    /// Third HAL listener, on the system object's `srst` (coreaudiod restarted). Guarded by `stateLock`.
    private var serviceRestartListenerBlock: AudioObjectPropertyListenerBlock?
    /// UID of the device currently clocking the aggregate, so a device-list change can tell whether
    /// the one that matters is the one that disappeared. Guarded by `stateLock`.
    private var anchorDeviceUID: String?

    /// Private aggregate UID prefix — also used to sweep orphans from a prior crash on startup.
    private static let aggregateUIDPrefix = "eu.fmasi.parley.system-tap."

    /// Latched once the watchdog measures a real frame shortfall: from then on every rebuild clocks
    /// off a full-rate device, whatever the output device claims about itself. Mutated under `stateLock`.
    private var forceFullRateAnchor = false
    /// Bounded (`ClockAnchorPolicy.maxDriftRemediations`) so a permanently-drifting device cannot
    /// rebuild in a loop, tearing a dead window in the recording each time. Under `stateLock`.
    private var driftRemediations = 0

    /// Rate-drift watchdog. If the device silently changes rate underneath us (Bluetooth A2DP -> HFP
    /// is NOT a device change, so no output-switch listener fires), the IOProc keeps delivering
    /// against a stale format: fewer frames arrive than the declared rate implies, the writer pads
    /// silence to hold the wall clock, and the result is 2x-fast speech interleaved with gaps —
    /// correct duration, corrupt content. Nothing in the pipeline noticed. Compare delivered frames
    /// against elapsed host time and surface it.
    ///
    /// Rate-drift state machine (extracted + unit-tested in `RateDriftMonitor`). Scoped to an
    /// aggregate GENERATION, not the session: a rebuild has a dead window with no frames while the
    /// host clock runs, which reads as a frame deficit — so it must be `reset()` on every teardown,
    /// or it false-fires on the rebuild and then latches itself off for the rest of the meeting.
    /// Mutated only under `stateLock`.
    private var driftMonitor = RateDriftMonitor()

    /// `kAudioAggregateDeviceTapAutoStartKey` for every aggregate this session builds (§5, gotcha #78).
    private let tapAutoStart: Bool
    /// DIAGNOSTIC ONLY (device item D-04): drop every IOProc callback before the heartbeat stamp.
    private let dropFramesForDiagnostics: Bool

    init(
        deliveryQueue: DispatchQueue, tapAutoStart: Bool = true, dropFramesForDiagnostics: Bool = false,
        onSamples: @escaping ([Int16], CMTime, TapCycleLead) -> Void
    ) {
        self.deliveryQueue = deliveryQueue
        self.tapAutoStart = tapAutoStart
        self.dropFramesForDiagnostics = dropFramesForDiagnostics
        self.onSamples = onSamples
        configQueue.setSpecific(key: configQueueKey, value: true)
        monitorQueue.setSpecific(key: monitorQueueKey, value: true)
    }

    private func onConfigQueue(_ work: () -> Void) {
        if DispatchQueue.getSpecific(key: configQueueKey) == true { work() } else { configQueue.sync(execute: work) }
    }

    private func onMonitorQueue(_ work: () -> Void) {
        if DispatchQueue.getSpecific(key: monitorQueueKey) == true { work() } else { monitorQueue.sync(execute: work) }
    }

    /// Once `stop()` has begun, the session is dead to its owner (B-I1): a build or rung still finishing
    /// on `configQueue` — one a bounded Stop abandoned — reports nothing, so it can't land in the next session.
    private var isLive: Bool { !stateLock.sync { isStopping } }

    // stop() (not just stopDeviceMonitoring) so a partial start() failure — createTap() succeeds but
    // buildAggregateAndStart() throws — doesn't leak the HAL-level process tap. The caller (startSystemTap)
    // never retains the session on a throw, so this is the only place that cleanup runs. Idempotent.
    deinit { stop() }

    /// The last IOProc callback, in `DispatchTime` uptime nanoseconds (0 = never). Lock-only.
    func lastHeartbeatNanos() -> UInt64 { heartbeat.withLock { $0.nanos } }
    /// Heartbeats since this session began, for coverage accounting (§7.1). Lock-only.
    func heartbeatCount() -> Int { heartbeat.withLock { $0.count } }
    /// The current aggregate generation (0 = never built).
    func generationValue() -> Int { stateLock.sync { generation } }

    // MARK: - Lifecycle

    /// Create the tap + aggregate + IOProc and start capture. Throws (failing the whole start) if the
    /// tap or aggregate can't be created — most likely a missing System Audio Recording TCC grant.
    func start() throws {
        stateLock.sync { isStopping = false }
        Self.sweepOrphanedAggregates()
        try configQueue.sync {
            try createTap()
            try buildAggregateAndStart()
        }
        startDeviceMonitoring()
    }

    /// Stop capture and destroy all CoreAudio objects. Idempotent. Can block behind a rung stuck on
    /// `configQueue` (M-C): the service bounds it and abandons the session (B-I1), which is dead from the
    /// first line here — nothing it finishes afterwards reports back.
    func stop() {
        stateLock.sync { isStopping = true }
        stopDeviceMonitoring()
        onConfigQueue { teardownIO(); destroyTap() }
    }

    // MARK: - Tap + aggregate construction (on configQueue)

    private func createTap() throws {
        // Global tap, exclude nothing — this helper renders no audio of its own.
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.name = "Parley System Tap"
        desc.isPrivate = true
        desc.muteBehavior = .unmuted   // keep the call/meeting audible while we capture it

        var id = AudioObjectID(kAudioObjectUnknown)
        let st = AudioHardwareCreateProcessTap(desc, &id)
        guard st == noErr, id != kAudioObjectUnknown else {
            throw SystemTapError.tapCreateFailed(st)
        }
        stateLock.sync {
            tapID = id
            tapUUID = desc.uuid.uuidString
        }
        Logger.audio.info("System tap created — id \(id), uuid \(desc.uuid.uuidString, privacy: .public)")
    }

    /// Build a private aggregate device around the CURRENT default output + the tap, read the tap
    /// format, install the IOProc on `deliveryQueue`, and start. Called on initial start and on each
    /// output-switch rebuild. Must run on `configQueue`.
    private func buildAggregateAndStart() throws {
        let (tap, uuid) = stateLock.sync { (tapID, tapUUID) }
        guard tap != kAudioObjectUnknown, let uuid else { throw SystemTapError.noTap }

        let output = Self.defaultOutputDevice()
        guard output != kAudioObjectUnknown, Self.deviceUID(output) != nil else {
            throw SystemTapError.noDefaultOutput
        }

        // Choose the device that CLOCKS the capture aggregate.
        //
        // The tap is a global PROCESS tap: it carries the source audio at full rate (its own
        // kAudioTapPropertyFormat reports 48 kHz) no matter what the user is listening on. But the
        // aggregate is clocked by its main sub-device, and if that is a Bluetooth headset in HFP
        // call mode the IOProc fires at the headset's 24 kHz cadence — so only half the frames ever
        // arrive and the writer pads silence to hold the wall clock. Pinning the aggregate's nominal
        // rate does NOT fix this (measured: it reports 48 kHz and still delivers 24 kHz).
        //
        // So when the default output is degraded, clock the aggregate off a full-rate device
        // instead. The tap still captures everything (it is not bound to a device), it just gets
        // carried on an undegraded clock. The user keeps listening on their headset; we simply stop
        // letting their headset's limitations dictate what we record.
        //
        // And never clock it off a device with a microphone (a USB headset, a speakerphone, a dock): a sub-device
        // brings its input streams into the aggregate beside the tap's, and nothing tells them apart
        // (`TapInputLayout`). An unreadable input count counts as inputs: it cannot be ruled out.
        var anchor = output
        let outputRate = Int(Self.deviceNominalRate(output).rounded())
        let outputInputs = Self.inputStreamCount(output)
        let decision = ClockAnchorPolicy.decide(
            outputRate: outputRate,
            isBluetooth: Self.isBluetooth(output),
            isVirtual: Self.isVirtual(output),
            hasInputStreams: outputInputs != 0,
            forcedByDrift: stateLock.sync { forceFullRateAnchor })
        if case .reanchor(let reason) = decision {
            if let fullRate = Self.fullRateOutputDevice(minimum: 44100), fullRate != output {
                Logger.audio.info(
                    "System tap: clocking capture off \(Self.deviceName(fullRate), privacy: .private) at \(Self.deviceNominalRate(fullRate), privacy: .public)Hz instead of output device \(Self.deviceName(output), privacy: .private) at \(outputRate, privacy: .public)Hz — reason: \(reason.rawValue, privacy: .public)"
                )
                anchor = fullRate
            } else {
                // Nothing full-rate to clock off (a Mac with no built-in output, headset as the only
                // device). Whether that is already costing us audio depends on WHY we wanted to move.
                switch reason {
                case .degradedRate, .driftRemediation:
                    // Actively degraded right now. Say so at setup rather than leaving it to the
                    // watchdog, which only fires 5+ seconds in. Distinguish "there is nothing better"
                    // from "the best full-rate device IS the one we are already on" — the second is
                    // what happens when a wired built-in output under-delivers, and calling that
                    // "no full-rate device available" sends the next debugger down the wrong path.
                    let alreadyBest = Self.fullRateOutputDevice(minimum: 44100) == output
                    Logger.audio.error(
                        "System tap: \(alreadyBest ? "the clock anchor is already the best full-rate device" : "no full-rate device is available to clock the capture", privacy: .public) and the output is at \(outputRate, privacy: .public)Hz (\(reason.rawValue, privacy: .public)) — remote audio will be captured at reduced quality"
                    )
                    onEvent?(.rateDrift, .anomaly, [
                        "source": "system-tap",
                        "reason": "no full-rate anchor available",
                        "trigger": reason.rawValue,
                        "outputRate": "\(outputRate)",
                    ])
                case .bluetoothVolatileRate, .virtualVolatileClock:
                    // Delivering fine at this instant; it just has no safety net if its rate changes
                    // later (a Bluetooth profile flip, or a virtual device's hidden clock member
                    // doing the same). Not an anomaly yet — the watchdog catches it if it happens.
                    Logger.audio.warning(
                        "System tap: clocking off \(reason.rawValue, privacy: .public) output \(Self.deviceName(output), privacy: .private) at \(outputRate, privacy: .public)Hz — no full-rate device available to re-anchor to if its rate changes"
                    )
                case .outputHasInputs:
                    // Nothing to move to: the layout check below refuses this anchor, loudly.
                    break
                }
            }
        }
        guard let outUID = Self.deviceUID(anchor) else {
            throw SystemTapError.noDefaultOutput
        }
        // The tap's input must be the aggregate's only input (`TapInputLayout`). Checked before anything is built:
        // an anchor with a microphone is refused here, whatever the policy above could do about it.
        let anchorInputs = anchor == output ? outputInputs : Self.inputStreamCount(anchor)
        if let refusal = TapInputLayout.refusal(anchorInputStreams: anchorInputs, aggregateInputStreams: nil) {
            throw refuseLayout(refusal, anchorInputs: anchorInputs, aggregateInputs: nil)
        }
        // Remember what is clocking us. When the anchor is NOT the default output — which is now the
        // common case, since any Bluetooth or virtual default sends us elsewhere — the default-output
        // listener will never tell us it vanished, and a vanished anchor stalls the IOProc silently.
        stateLock.sync { anchorDeviceUID = outUID }

        let aggUID = Self.aggregateUIDPrefix + uuid
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: "Parley System Tap Aggregate",
            kAudioAggregateDeviceUIDKey as String: aggUID,
            kAudioAggregateDeviceMainSubDeviceKey as String: outUID,
            kAudioAggregateDeviceIsPrivateKey as String: true,
            kAudioAggregateDeviceIsStackedKey as String: false,
            kAudioAggregateDeviceTapAutoStartKey as String: tapAutoStart,
            kAudioAggregateDeviceSubDeviceListKey as String: [[kAudioSubDeviceUIDKey as String: outUID]],
            kAudioAggregateDeviceTapListKey as String: [[
                kAudioSubTapDriftCompensationKey as String: true,
                kAudioSubTapUIDKey as String: uuid,
            ]],
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        let aggSt = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &agg)
        guard aggSt == noErr, agg != kAudioObjectUnknown else {
            throw SystemTapError.aggregateCreateFailed(aggSt)
        }

        // The format the IOProc actually delivers is the AGGREGATE's input-stream format, which follows
        // the output device's rate — e.g. it drops to 24 kHz when AirPods switch to call/hands-free mode.
        // The tap's own `kAudioTapPropertyFormat` can report a DIFFERENT (higher) rate; trusting it made
        // the AudioConverter think the input was already 48 kHz, skip resampling, and write low-rate
        // samples under a 48 kHz header → chipmunk playback of the remote. So read the aggregate input
        // stream's virtual format as the source of truth, and fall back to the tap format only if that
        // read fails.
        var asbd = AudioStreamBasicDescription()
        var tapFmt = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var fmtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let tapFmtOK = AudioObjectGetPropertyData(tap, &fmtAddr, 0, nil, &size, &tapFmt) == noErr
        // On a rebuild the just-created aggregate's input stream can be briefly unreadable, so poll it
        // for a short bounded window before falling back to the tap-reported rate (which may be the
        // wrong rate → chipmunk). Runs on configQueue (the build path), never the audio path, so a
        // short sleep is acceptable; ≤~105ms worst case and only when the stream is slow to appear (#111).
        var aggFmt: AudioStreamBasicDescription?
        var aggregateInputs: Int?
        for attempt in 0..<8 {
            if let f = Self.aggregateInputFormat(agg), f.format.mSampleRate > 0 {
                aggFmt = f.format
                aggregateInputs = f.streams
                break
            }
            if attempt < 7 { Thread.sleep(forTimeInterval: 0.015) }
        }
        // With an anchor that has no inputs, every input stream is the tap's, and the tap is ONE stream
        // ("a stereo stream", `CATapDescription`). Any other count is a layout this code does not know: refused,
        // never read by position. Unreadable here (a slow rebuild, #111): the IOProc's buffer check holds it.
        if let refusal = TapInputLayout.refusal(anchorInputStreams: anchorInputs, aggregateInputStreams: aggregateInputs) {
            AudioHardwareDestroyAggregateDevice(agg)
            throw refuseLayout(refusal, anchorInputs: anchorInputs, aggregateInputs: aggregateInputs)
        }
        if let aggFmt {
            asbd = aggFmt
            // Diagnostic: the rate story in one line. `tap` is the source's own rate; `aggregate`
            // is what we will actually receive. They diverge exactly when the output device is
            // degraded (AirPods HFP), which is the quality loss we are trying to eliminate.
            Logger.audio.info(
                "System tap rates — tap: \(tapFmtOK ? tapFmt.mSampleRate : 0, privacy: .public)Hz, aggregate(delivered): \(aggFmt.mSampleRate, privacy: .public)Hz, output device: \(Self.deviceNominalRate(output), privacy: .public)Hz"
            )
            if tapFmtOK, tapFmt.mSampleRate != aggFmt.mSampleRate {
                Logger.audio.warning("System tap: aggregate delivers \(aggFmt.mSampleRate)Hz but tap reports \(tapFmt.mSampleRate)Hz — using aggregate rate (avoids chipmunk)")
            }
        } else if tapFmtOK {
            Logger.audio.warning("System tap: aggregate input stream not readable after retries — falling back to tap-reported format (\(tapFmt.mSampleRate)Hz), which can be the wrong rate (chipmunk risk)")
            // Record it, don't just log it. This is the exact read that produced the original
            // chipmunk, and a `.warning` in the unified log reaches nobody: without an event the
            // session isn't marked anomalous and `.diag.jsonl` may never be flushed, so the one
            // branch the code itself calls chipmunk-risky was invisible to the forensic trail.
            onEvent?(.rateDrift, .anomaly, [
                "source": "system-tap",
                "reason": "aggregate input stream unreadable — using tap-reported format",
                "declared": "\(Int(tapFmt.mSampleRate))",
            ])
            asbd = tapFmt
        } else {
            AudioHardwareDestroyAggregateDevice(agg)
            throw SystemTapError.formatReadFailed
        }
        guard let avFormat = AVAudioFormat(streamDescription: &asbd) else {
            AudioHardwareDestroyAggregateDevice(agg)
            throw SystemTapError.formatReadFailed
        }

        // Install the IOProc on the SHARED audio queue so its appends serialize with the mic + writer
        // swaps + finalize. The block is `@Sendable`-safe: it only reads immutable captured state
        // (format, converter on this serial queue) and calls onSamples on the same queue.
        var proc: AudioDeviceIOProcID?
        let ioSt = AudioDeviceCreateIOProcIDWithBlock(&proc, agg, deliveryQueue) {
            [weak self] inNow, inInputData, inInputTime, _, _ in
            self?.handleTapBuffers(inNow, inInputData, inInputTime)
        }
        guard ioSt == noErr, let proc else {
            AudioHardwareDestroyAggregateDevice(agg)
            throw SystemTapError.ioProcCreateFailed(ioSt)
        }

        // Publish the delivery format BEFORE starting the device (#111). AudioDeviceStart delivers on
        // deliveryQueue — a different queue from this configQueue build — so a callback can fire the
        // instant Start returns. Committing tapFormat/bytesPerFrame first means those first frames pass
        // the handleTapBuffers guard with the correct format, instead of reading a nil format and being
        // dropped (then silence-padded). Previously the commit happened after Start, so the leading
        // frames after every start AND every output-switch rebuild were lost to silence.
        // aggregateID/procID stay unset until Start succeeds so teardown never targets a dead aggregate;
        // handleTapBuffers doesn't read those, only tapFormat/bytesPerFrame/isStopping.
        let buffersPerCycle = TapInputLayout.buffersPerStream(
            channels: Int(asbd.mChannelsPerFrame),
            nonInterleaved: asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0)
        stateLock.sync {
            tapFormat = avFormat
            bytesPerFrame = asbd.mBytesPerFrame
            tapBuffers = buffersPerCycle
            layoutFaultReported = false
        }

        let startSt = AudioDeviceStart(agg, proc)
        guard startSt == noErr else {
            // Roll back the just-published format so a failed start leaves no stale state behind.
            stateLock.sync { tapFormat = nil; bytesPerFrame = 0 }
            AudioDeviceDestroyIOProcID(agg, proc)
            AudioHardwareDestroyAggregateDevice(agg)
            throw SystemTapError.deviceStartFailed(startSt)
        }

        stateLock.sync {
            aggregateID = agg
            procID = proc
        }
        stateLock.sync { generation += 1 }
        registerAggregateListeners(on: agg)
        Logger.audio.info("System tap aggregate started — output \(Self.deviceName(output), privacy: .private), delivery format \(asbd.mSampleRate)Hz \(asbd.mChannelsPerFrame)ch (converter → 48000Hz 1ch)")
        // A build a stop overtook (the stop's own teardown is queued behind it): report nothing.
        guard isLive else { return }
        // Surface the REAL tap delivery format for provenance/diagnostics — the WAV is always the
        // normalized 48 kHz mono, but the source rate is what reveals a chipmunk-class mismatch.
        // Use the standard "rate"/"channels" keys the app's provenance formatter reads, so
        // system_format shows the REAL device delivery rate (e.g. "24000Hz/2ch") — the value that
        // reveals a chipmunk-class mismatch. The WAV itself is still normalized 48 kHz mono.
        onEvent?(.systemFormatDetected, .info, [
            "source": "tap",
            "rate": "\(Int(asbd.mSampleRate))",
            "channels": "\(asbd.mChannelsPerFrame)",
            "normalized": "48000Hz/1ch",
        ])
        onBuilt?()
        onGenerationChanged?()
    }

    private static let aggregateSelectors: [(AudioObjectPropertySelector, String)] = [
        (kAudioDevicePropertyDeviceIsRunning, "goin"),
        (kAudioDevicePropertyIOStoppedAbnormally, "stpd"),
        (kAudioDevicePropertyDeviceHasChanged, "diff"),
        (kAudioAggregateDevicePropertyActiveSubDeviceList, "agrp"),
    ]

    /// Accelerators only (§5): they force an immediate heartbeat check in the driver; the
    /// heartbeat decides. Registered per aggregate generation, removed in `teardownIO`.
    private func registerAggregateListeners(on agg: AudioObjectID) {
        var registered: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
        for (selector, name) in Self.aggregateSelectors {
            let address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self, self.isLive else { return }
                if name == "goin" {
                    var running: UInt32 = 1; var size = UInt32(4)
                    var a = address
                    if AudioObjectGetPropertyData(agg, &a, 0, nil, &size, &running) == noErr, running != 0 { return }
                }
                Logger.audio.warning("System tap aggregate event '\(name, privacy: .public)'")
                self.onEvent?(.aggregateIOStopped, .warning, ["source": "system-tap", "selector": name])
                self.onAggregateEvent?(name)
            }
            var addr = address
            let st = AudioObjectAddPropertyListenerBlock(agg, &addr, monitorQueue, block)
            if st == noErr {
                registered.append((address, block))
            } else {
                // An accelerator only: the 1 Hz heartbeat still catches the stall, just later.
                Logger.audio.error("System tap: aggregate '\(name, privacy: .public)' listener registration failed (\(st))")
            }
        }
        stateLock.sync { aggregateListenerBlocks = registered }
    }

    /// The `AudioStreamBasicDescription` the aggregate device's input stream will actually deliver to
    /// the IOProc. This is the authoritative delivery format (it tracks the output device's current
    /// rate); the tap's own `kAudioTapPropertyFormat` can disagree. Returns nil if the aggregate has no
    /// readable input stream yet, in which case the caller falls back to the tap format. `streams` is the
    /// aggregate's input stream count: reading `streams.first` is right only when it is 1 (`TapInputLayout`).
    private static func aggregateInputFormat(_ agg: AudioObjectID) -> (format: AudioStreamBasicDescription, streams: Int)? {
        var streamsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(agg, &streamsAddr, 0, nil, &size) == noErr, size > 0 else { return nil }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var streams = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(agg, &streamsAddr, 0, nil, &size, &streams) == noErr,
              let stream = streams.first else { return nil }
        var fmt = AudioStreamBasicDescription()
        var fsize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var fmtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyVirtualFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(stream, &fmtAddr, 0, nil, &fsize, &fmt) == noErr else { return nil }
        return (fmt, streams.count)
    }

    /// How many input streams a device has; nil when it cannot be read. An output-only device answers 0.
    private static func inputStreamCount(_ device: AudioObjectID) -> Int? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr else { return nil }
        return Int(size) / MemoryLayout<AudioObjectID>.size
    }

    /// Record a refused layout and give the error to throw (on `configQueue`, the build path). A refused START
    /// fails the capture with the refusal's message; a refused rebuild is a `restartFailed` the healer climbs.
    private func refuseLayout(_ refusal: TapInputLayout.Refusal, anchorInputs: Int?, aggregateInputs: Int?) -> SystemTapError {
        Logger.audio.error(
            "System tap: refusing the aggregate — \(refusal.rawValue, privacy: .public) (anchor inputs \(anchorInputs.map(String.init) ?? "unreadable", privacy: .public), aggregate inputs \(aggregateInputs.map(String.init) ?? "unread", privacy: .public)); the other side is not recorded"
        )
        if isLive {
            onEvent?(.tapStreamLayout, .anomaly, [
                "source": "system-tap",
                "reason": refusal.rawValue,
                "anchor_inputs": anchorInputs.map(String.init) ?? "unreadable",
                "aggregate_inputs": aggregateInputs.map(String.init) ?? "unread",
            ])
        }
        return .tapStreamUnidentified(refusal)
    }

    /// Stop + destroy the IOProc and aggregate (NOT the tap). Used by stop() and by an output-switch
    /// rebuild. Must run on `configQueue`. Idempotent.
    private func teardownIO() {
        let (agg, proc) = stateLock.sync { () -> (AudioObjectID, AudioDeviceIOProcID?) in
            let a = aggregateID, p = procID
            aggregateID = AudioObjectID(kAudioObjectUnknown)
            procID = nil
            // Clear so mid-rebuild IOProc callbacks hit the same nil-format guard as initial start,
            // instead of converting against the stale pre-rebuild format (wrong rate/channel count
            // if the new output device differs, e.g. speakers -> AirPods).
            tapFormat = nil
            bytesPerFrame = 0
            tapBuffers = 1
            // Reset the monitor under the same lock: the next generation must not be judged against
            // frames delivered by the previous one, across a dead rebuild window.
            driftMonitor.reset()
            return (a, p)
        }
        // Listeners go first, so our own stop can't fire `goin`→0 into the liveness driver.
        let listeners = stateLock.sync { () -> [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] in
            let l = aggregateListenerBlocks
            aggregateListenerBlocks = []
            return l
        }
        if agg != kAudioObjectUnknown {
            for (address, block) in listeners {
                var addr = address
                _ = AudioObjectRemovePropertyListenerBlock(agg, &addr, monitorQueue, block)
            }
        }
        // Concurrency note (#112): the IOProc block runs on `deliveryQueue`, a different queue from
        // this `configQueue` teardown, so a callback can be in flight here. We rely on CoreAudio's
        // documented contract that `AudioDeviceStop` blocks until any executing IOProc has returned
        // before it completes — so once Stop returns, no callback is running and the subsequent
        // DestroyIOProcID/DestroyAggregateDevice cannot race a live `srcABL` read in handleTapBuffers.
        // (The nil-format guard set above is a second layer: a callback that already passed the guard
        // finishes under Stop's barrier; one that hasn't yet reads the nil format and bails.)
        if agg != kAudioObjectUnknown, let proc {
            AudioDeviceStop(agg, proc)
            AudioDeviceDestroyIOProcID(agg, proc)
        }
        if agg != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(agg)
        }
    }

    private func destroyTap() {
        let tap = stateLock.sync { () -> AudioObjectID in
            let t = tapID
            tapID = AudioObjectID(kAudioObjectUnknown)
            tapUUID = nil
            return t
        }
        if tap != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tap)
        }
    }

    // MARK: - IOProc (runs on deliveryQueue)

    /// Wrap the tap's pulled buffers into an AVAudioPCMBuffer matching the tap format, normalize to
    /// 48 kHz mono Int16 via the shared converter, and deliver with a host-clock PTS. Runs on the
    /// capture service's audio queue.
    ///
    /// Timing (#247): the HAL dispatches this block synchronously on `deliveryQueue` and waits for it,
    /// so the time the block waits for that queue is part of the IO cycle. `inNow` is when the HAL
    /// started the cycle (`AudioHardware.h`); the first line here minus `inNow` is that wait. NOT
    /// `inInputTime`: that is when the buffer's first frame was acquired, a whole buffer earlier. The
    /// clock reads below are `mach_absolute_time()` (a counter read: no lock, no allocation); the numbers go
    /// to `AudioOutputHandler`, which finishes the cycle and records it.
    private func handleTapBuffers(
        _ inNow: UnsafePointer<AudioTimeStamp>,
        _ inInputData: UnsafePointer<AudioBufferList>, _ inInputTime: UnsafePointer<AudioTimeStamp>
    ) {
        // D-04: reproduce Incident B (no callbacks at all) on demand — the heartbeat is never stamped,
        // so never-delivered fires and the ladder runs against a tap this code keeps silent.
        if dropFramesForDiagnostics { return }
        let entryTicks = mach_absolute_time()
        heartbeat.withLock { $0 = (DispatchTime.now().uptimeNanoseconds, $0.count + 1) }
        let (format, bpf, stopping, expectedBuffers, faultReported) = stateLock.sync {
            (tapFormat, bytesPerFrame, isStopping, tapBuffers, layoutFaultReported)
        }
        guard !stopping, let format, bpf > 0 else { return }

        let srcABL = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
        guard srcABL.count > 0 else { return }
        // More buffers than the tap's stream fills: the aggregate's inputs changed under the capture, and the first
        // buffer may be a microphone. Nothing is read (the heartbeat is stamped, so the write-progress alarm says the
        // other side arrives but is not recorded); the first such cycle of a build reports it and asks for a
        // rebuild, whose build checks the layout again. Integer compares only, until that one-off report.
        guard TapInputLayout.holdsOnlyTheTap(bufferCount: srcABL.count, tapBuffers: expectedBuffers) else {
            if !faultReported { reportLayoutFault(buffers: srcABL.count, expected: expectedBuffers) }
            return
        }
        let frames = Int(srcABL[0].mDataByteSize) / Int(bpf)
        guard frames > 0 else { return }

        let convertStartTicks = mach_absolute_time()
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return }
        pcm.frameLength = AVAudioFrameCount(frames)
        // The PCM buffer was created with the SAME format as the tap, so its AudioBufferList layout
        // matches `srcABL` buffer-for-buffer (interleaved or not) — copy each buffer's bytes directly.
        let dstABL = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
        for i in 0..<min(dstABL.count, srcABL.count) {
            guard let dst = dstABL[i].mData, let src = srcABL[i].mData else { continue }
            memcpy(dst, src, min(Int(dstABL[i].mDataByteSize), Int(srcABL[i].mDataByteSize)))
        }

        let samples: [Int16]
        do {
            samples = try converter.convert(pcm).samples
        } catch {
            Logger.audio.error("System tap conversion failed: \(error, privacy: .public)")
            // Previously logged only (#196) — a format the converter can't handle fails on EVERY
            // buffer. One-shot per session so a persistent failure doesn't flood the ring.
            if !converterFailureReported {
                converterFailureReported = true
                onEvent?(.converterFailure, .anomaly, ["source": "system-tap", "error": "\(error)"])
            }
            return
        }
        guard !samples.isEmpty else { return }
        let convertEndTicks = mach_absolute_time()

        // Watchdog: delivered frames vs wall clock. A sustained shortfall means the declared format
        // no longer matches what the device is really producing.
        let pausedSeconds = checkRateDrift(frames: frames, declaredRate: format.sampleRate, hostNanos: {
            let h = inInputTime.pointee.mHostTime
            return h != 0 ? AudioConvertHostTimeToNanos(h) : AudioConvertHostTimeToNanos(mach_absolute_time())
        }())

        // PTS on the mach host clock — same epoch as the mic's AVCapture sample PTS, so the shared
        // timeline anchor in AudioOutputHandler aligns the two sources. Fall back to "now" if the IO
        // timestamp lacks a valid host time.
        let host = inInputTime.pointee.mHostTime
        let nanos = host != 0 ? AudioConvertHostTimeToNanos(host)
                              : AudioConvertHostTimeToNanos(mach_absolute_time())
        let pts = CMTime(value: CMTimeValue(nanos), timescale: 1_000_000_000)
        // No host time in `inNow` (or one after the entry): the queue wait is unmeasured for this
        // cycle (0 = not counted) and the total starts at the entry instead.
        let cycleStartTicks = inNow.pointee.mHostTime
        let anchored = cycleStartTicks != 0 && cycleStartTicks <= entryTicks
        onSamples(samples, pts, TapCycleLead(
            startTicks: anchored ? cycleStartTicks : entryTicks,
            queueWaitTicks: anchored ? entryTicks &- cycleStartTicks : 0,
            convertTicks: IOCycleStats.elapsed(from: convertStartTicks, to: convertEndTicks),
            pausedSeconds: pausedSeconds))
    }

    /// The IOProc saw more buffers than the tap's stream fills (once per build; on the audio queue, off the
    /// per-cycle path). Records it and, within `TapInputLayout.maxLayoutRebuilds` a session, rebuilds the
    /// aggregate: the build re-reads the anchor's inputs and refuses what it cannot vouch for.
    private func reportLayoutFault(buffers: Int, expected: Int) {
        let rebuild: Bool? = stateLock.sync {
            guard !layoutFaultReported, !isStopping else { return nil }
            layoutFaultReported = true
            guard TapInputLayout.shouldRebuild(attemptsSoFar: layoutRebuilds) else { return false }
            layoutRebuilds += 1
            return true
        }
        guard let rebuild else { return }
        Logger.audio.error(
            "System tap: the aggregate delivers \(buffers, privacy: .public) input buffers, the tap fills \(expected, privacy: .public) — not recording them\(rebuild ? "; rebuilding" : "", privacy: .public)"
        )
        onEvent?(.tapStreamLayout, .anomaly, [
            "source": "system-tap",
            "reason": TapInputLayout.bufferCountReason,
            "buffers": "\(buffers)",
            "expected": "\(expected)",
        ])
        if rebuild {
            // Hops to configQueue internally — never blocks the audio queue we are on.
            self.rebuild(rung: .rebuildAggregate, token: 0, reason: "tap input layout changed")
        }
    }

    // MARK: - Default-output monitoring (HAL) — clock continuity across output switches

    private static let defaultOutputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    /// Watch the default OUTPUT device. The global tap captures system-wide content regardless of route
    /// (validated in the phase-1 spike), so this is NOT about content — it keeps the aggregate's CLOCK
    /// alive: the aggregate's main sub-device is the default output at build time, and if that device
    /// goes away (speakers → AirPods, or unplug) the IOProc stalls until we rebuild the aggregate around
    /// the new default. Mirrors MicCaptureSession's HAL input listener (gotcha #55).
    private func startDeviceMonitoring() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scheduleOutputReevaluation()
        }
        // Second listener: the device LIST. Re-anchoring means our clock is often a device that is
        // not the default output, and unplugging THAT fires no default-output notification — the
        // IOProc simply stops being called. Nothing else would notice: the rate-drift watchdog is
        // driven from inside the IOProc, so zero callbacks means zero detection, and the track just
        // stops growing while the mic keeps recording and finalize reports success.
        let listBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleDeviceListChange()
        }
        // Third listener: coreaudiod restarted. Nothing we hold survives it — the tap, the aggregate
        // and every listener registration are gone — so the healer rebuilds from the top rung.
        let srstBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.isLive else { return }
            Logger.audio.error("System tap: coreaudiod restarted — rebuilding the tap from scratch")
            self.onEvent?(.serviceRestarted, .warning, ["source": "system-tap"])
            self.onServiceRestarted?()
        }
        // Claim all three in ONE critical section, and never once a stop has begun (B-M3): a tap rung
        // re-registering on `configQueue` can race `stop()`.
        let shouldRegister: Bool = stateLock.sync {
            guard outputListenerBlock == nil, !isStopping else { return false }
            outputListenerBlock = block
            deviceListListenerBlock = listBlock
            serviceRestartListenerBlock = srstBlock
            return true
        }
        guard shouldRegister else { return }
        let system = AudioObjectID(kAudioObjectSystemObject)
        var addr = Self.defaultOutputAddress
        let st = AudioObjectAddPropertyListenerBlock(system, &addr, monitorQueue, block)
        if st != noErr {
            Logger.audio.error("System tap: default-output HAL listener registration failed (\(st))")
            onEvent?(.streamStopError, .anomaly, ["source": "system-tap", "reason": "output monitor unavailable", "status": "\(st)"])
        }
        var listAddr = Self.deviceListAddress
        let listSt = AudioObjectAddPropertyListenerBlock(system, &listAddr, monitorQueue, listBlock)
        if listSt != noErr {
            Logger.audio.error("System tap: device-list HAL listener registration failed (\(listSt))")
            onEvent?(.streamStopError, .anomaly, [
                "source": "system-tap", "reason": "device list monitor unavailable", "status": "\(listSt)",
            ])
        }
        var srstAddr = Self.serviceRestartedAddress
        let srstSt = AudioObjectAddPropertyListenerBlock(system, &srstAddr, monitorQueue, srstBlock)
        if srstSt != noErr {
            Logger.audio.error("System tap: service-restart HAL listener registration failed (\(srstSt))")
            onEvent?(.streamStopError, .anomaly, [
                "source": "system-tap", "reason": "service restart monitor unavailable", "status": "\(srstSt)",
            ])
        }
        // A stop that began between the claim and the adds removed nothing (the adds hadn't happened):
        // undo them here with our own references, or HAL keeps three dead listeners for the helper's life.
        if stateLock.sync(execute: { isStopping }) {
            _ = AudioObjectRemovePropertyListenerBlock(system, &addr, monitorQueue, block)
            _ = AudioObjectRemovePropertyListenerBlock(system, &listAddr, monitorQueue, listBlock)
            _ = AudioObjectRemovePropertyListenerBlock(system, &srstAddr, monitorQueue, srstBlock)
        }
    }

    private static let serviceRestartedAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyServiceRestarted,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    /// Client state must be re-established after `srst` (the HAL header says so): drop and re-add the
    /// system-object listeners. Runs on `configQueue`, inside a `.rebuildTap` rung. Skipped once a stop
    /// has begun, so a rung racing `stop()` can't re-add listeners the stop just removed.
    private func reregisterSystemListeners() {
        if stateLock.sync(execute: { isStopping }) { return }
        stopDeviceMonitoring()
        startDeviceMonitoring()
    }

    private static let deviceListAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    /// A device appeared or disappeared. Only act if the one that vanished is the one clocking us —
    /// otherwise every AirPods connect/disconnect in the building would tear a hole in the recording.
    /// Runs on `monitorQueue`.
    private func handleDeviceListChange() {
        if stateLock.sync(execute: { isStopping }) { return }
        guard let anchorUID = stateLock.sync(execute: { anchorDeviceUID }) else { return }
        guard !Self.deviceExists(uid: anchorUID) else { return }
        Logger.audio.error(
            "System tap: the device clocking capture disappeared — rebuilding before the IOProc stalls silently"
        )
        onEvent?(.restartInPlace, .warning, [
            "source": "system-tap", "reason": "clock anchor device removed",
        ])
        // Reuse the debounce so an unplug that also changes the default output collapses into one
        // rebuild rather than two racing ones.
        scheduleOutputReevaluation()
    }

    /// Whether a device with this UID is still present in the HAL's device list.
    private static func deviceExists(uid: String) -> Bool {
        var size = UInt32(0)
        var addr = deviceListAddress
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr, size > 0
        else {
            // Fail OPEN: a spurious rebuild costs a real dead window in the recording, while a missed
            // unplug is caught by the next device-list event (or, failing that, by the pad-ratio
            // backstop). Log it so the two cases are distinguishable after the fact rather than
            // silently identical.
            Logger.audio.error("System tap: device list unreadable while checking the clock anchor — assuming it is still present")
            return true
        }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var devices = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devices) == noErr
        else {
            Logger.audio.error("System tap: device list read failed while checking the clock anchor — assuming it is still present")
            return true
        }
        return devices.contains { deviceUID($0) == uid }
    }

    private func stopDeviceMonitoring() {
        let block: AudioObjectPropertyListenerBlock? = stateLock.sync {
            let b = outputListenerBlock
            outputListenerBlock = nil
            return b
        }
        if let block {
            let system = AudioObjectID(kAudioObjectSystemObject)
            var addr = Self.defaultOutputAddress
            _ = AudioObjectRemovePropertyListenerBlock(system, &addr, monitorQueue, block)
        }
        let listBlock: AudioObjectPropertyListenerBlock? = stateLock.sync {
            let b = deviceListListenerBlock
            deviceListListenerBlock = nil
            anchorDeviceUID = nil
            return b
        }
        if let listBlock {
            let system = AudioObjectID(kAudioObjectSystemObject)
            var listAddr = Self.deviceListAddress
            _ = AudioObjectRemovePropertyListenerBlock(system, &listAddr, monitorQueue, listBlock)
        }
        let srstBlock: AudioObjectPropertyListenerBlock? = stateLock.sync {
            let b = serviceRestartListenerBlock
            serviceRestartListenerBlock = nil
            return b
        }
        if let srstBlock {
            let system = AudioObjectID(kAudioObjectSystemObject)
            var srstAddr = Self.serviceRestartedAddress
            _ = AudioObjectRemovePropertyListenerBlock(system, &srstAddr, monitorQueue, srstBlock)
        }
        // Listener removed first (so no new rebuild can be scheduled), then cancel any already-pending
        // debounced rebuild so it doesn't fire after stop() or keep a [weak self] closure alive (#112).
        // reevaluationItem is monitorQueue-confined; the sync also serializes AFTER any in-flight
        // listener block, so an item that block just scheduled is cancelled too.
        onMonitorQueue {
            reevaluationItem?.cancel()
            reevaluationItem = nil
        }
    }

    /// Cancellable pending rebuild, so a burst of HAL notifications from one output switch collapses
    /// into a single rebuild instead of one per notification. Only touched on `monitorQueue`.
    private var reevaluationItem: DispatchWorkItem?

    /// Debounce a burst of HAL notifications (a single output switch fires several) and let the new
    /// route settle before rebuilding. Runs on `monitorQueue`.
    private func scheduleOutputReevaluation() {
        reevaluationItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.rebuildForOutputChange() }
        reevaluationItem = item
        monitorQueue.asyncAfter(deadline: .now() + 0.2, execute: item)
    }

    /// Run one healing rung on `configQueue`. The result goes to `onRebuildResult` with the caller's
    /// token (0 = not ordered by the ladder); the healer decides what happens next. A stop that raced
    /// in makes this a no-op.
    func rebuild(rung: TapRecoveryLadder.Rung, token: Int, reason: String) {
        if stateLock.sync(execute: { isStopping }) { return }
        configQueue.async { [weak self] in
            guard let self else { return }
            if self.stateLock.sync(execute: { self.isStopping }) { return }
            self.teardownIO()
            do {
                if rung == .rebuildTap {
                    self.destroyTap()
                    try self.createTap()
                    self.reregisterSystemListeners()
                }
                try self.buildAggregateAndStart()
                Logger.audio.info("System tap \(rung.rawValue, privacy: .public) done (\(reason, privacy: .public))")
                guard self.isLive else { return }   // a stop overtook it: its result belongs to no session
                self.onEvent?(.restartInPlace, .warning, ["source": "system-tap", "reason": reason, "rung": rung.rawValue])
                self.onRebuildResult?(rung, token, true, reason)
            } catch {
                Logger.audio.error("System tap \(rung.rawValue, privacy: .public) failed (\(reason, privacy: .public)): \(error, privacy: .public)")
                guard self.isLive else { return }
                self.onEvent?(.restartFailed, .anomaly, ["source": "system-tap", "reason": "\(rung.rawValue) failed: \(reason)", "error": "\(error)"])
                self.onRebuildResult?(rung, token, false, reason)
            }
        }
    }

    /// Output-device change (HAL listener): the same aggregate rebuild, reported into the ladder as external.
    private func rebuildForOutputChange() { rebuild(rung: .rebuildAggregate, token: 0, reason: "output device changed") }

    // MARK: - CoreAudio helpers

    private static func defaultOutputDevice() -> AudioObjectID {
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = defaultOutputAddress
        let st = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return st == noErr ? id : AudioObjectID(kAudioObjectUnknown)
    }

    /// Compare frames actually delivered against elapsed wall time. Runs on the audio queue, so it
    /// does only integer arithmetic. Reports once per session — this is a persistent condition, not
    /// a transient glitch, and the recording is already compromised by the time we can tell.
    /// Returns the seconds of a pause this callback ends (`RateDriftMonitor.Verdict.paused`), 0 for none: the
    /// append records it (`TapIOPauses`), with the watchdog's idle readings that say whether anything played.
    private func checkRateDrift(frames: Int, declaredRate: Double, hostNanos: UInt64) -> Double {
        guard declaredRate > 0 else { return 0 }

        // ONE lock acquisition for the WHOLE decision — the monitor's accumulate/judge/latch must
        // advance atomically, or a teardown landing mid-decision reopens the exact race this closes.
        let (verdict, onsetWithin) = stateLock.sync {
            (driftMonitor.record(frames: frames, declaredRate: declaredRate, hostNanos: hostNanos), driftMonitor.onsetWithinSeconds)
        }

        if case .paused(let seconds) = verdict { return seconds }
        guard case .drift(let effectiveRate, let ratio) = verdict else { return 0 }

        Logger.audio.error(
            """
            System tap RATE DRIFT: declared \(declaredRate, privacy: .public)Hz but the device is delivering \
            ~\(Int(effectiveRate), privacy: .public)Hz (\(Int(ratio * 100), privacy: .public)%). The output \
            device changed rate underneath the tap — remote audio is being captured at the wrong rate and \
            padded to fit. Output device now reports \
            \(Self.deviceNominalRate(Self.defaultOutputDevice()), privacy: .public)Hz.
            """
        )
        onEvent?(.rateDrift, .anomaly, [
            "source": "system-tap",
            "reason": "rate drift — output device changed rate under the tap",
            "declared": "\(Int(declaredRate))",
            "actual": "\(Int(effectiveRate))",
            // How long before this event the drift can have begun, at the earliest (#308): the record's
            // wrong-rate window starts there and ends at the rebuild's first frames.
            "onset_within_seconds": onsetWithin.map { String(format: "%.1f", $0) } ?? "unknown",
        ])

        // Remediate, don't just narrate. Detection alone cost a real 24-minute meeting: the watchdog
        // fired 5s in and the remaining 22 minutes were still written at half rate. Latch the forced
        // anchor and rebuild — the next generation is clocked off a full-rate device, so the rest of
        // the meeting records correctly. Bounded, because each rebuild resets the monitor and costs a
        // short dead window; a device that drifts no matter what we clock off must not loop forever.
        // Note the asymmetry: `driftMonitor` is reset per aggregate generation (in `teardownIO`), but
        // `driftRemediations` deliberately is NOT — the budget is per SESSION, so unrelated rebuilds
        // (an output switch) neither consume it nor refund it.
        let attempt: Int? = stateLock.sync {
            guard ClockAnchorPolicy.shouldRemediate(attemptsSoFar: driftRemediations) else { return nil }
            forceFullRateAnchor = true
            driftRemediations += 1
            return driftRemediations
        }
        guard let attempt else {
            Logger.audio.error(
                "System tap: rate drift persists after \(ClockAnchorPolicy.maxDriftRemediations, privacy: .public) re-anchor attempts — not rebuilding again"
            )
            return 0
        }
        Logger.audio.error(
            "System tap: re-anchoring the capture clock to a full-rate device and rebuilding (attempt \(attempt, privacy: .public))"
        )
        onEvent?(.restartInPlace, .warning, [
            "source": "system-tap",
            // The record pairs this rebuild with its drift by this reason (#308).
            "reason": CaptureDiagnostics.driftRemediationReason,
            "attempt": "\(attempt)",
        ])
        // Hops to configQueue internally — never blocks the audio queue we are on.
        rebuild(rung: .rebuildAggregate, token: 0, reason: "rate drift remediation")
        return 0
    }

    /// An output device running at or above `minimum` Hz with no input streams, preferring the built-in one.
    /// Used to clock the capture aggregate when the user's actual output device is degraded
    /// (Bluetooth HFP), so a headset's bandwidth limit cannot dictate our recording quality.
    static func fullRateOutputDevice(minimum: Double) -> AudioObjectID? {
        var size = UInt32(0)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr, size > 0
        else { return nil }

        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var devices = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devices) == noErr
        else { return nil }

        // Built-in first, unconditionally: it cannot be unplugged, so it can't strand the aggregate.
        // We only listen for changes to the DEFAULT output device — if our anchor is something else
        // and it disappears, the IOProc stalls with no notification and nothing notices.
        // Fallback: a physical, non-virtual, non-Bluetooth device. Virtual/aggregate devices
        // (ZoomAudioDevice, BlackHole, Krisp) are exactly the ones that appear and vanish under us —
        // and Bluetooth must be excluded here too, or a Mac with no usable built-in output would
        // refuse the Bluetooth DEFAULT and then anchor to a different Bluetooth device: precisely the
        // volatile clock this whole policy exists to forbid. Never a device with input streams, built in
        // or not (`TapInputLayout`). If that empties the candidate list, the caller's no-anchor branch
        // handles it honestly. The rule is `ClockAnchorPolicy.fullRateAnchor`'s.
        let candidates = devices.map { device in
            ClockAnchorPolicy.AnchorCandidate(
                isBuiltIn: isBuiltIn(device), hasOutputStreams: hasOutputStreams(device),
                inputStreams: inputStreamCount(device), nominalRate: deviceNominalRate(device),
                isVirtual: isVirtual(device), isBluetooth: isBluetooth(device))
        }
        return ClockAnchorPolicy.fullRateAnchor(among: candidates, minimum: minimum).map { devices[$0] }
    }

    /// Bluetooth links switch profile (A2DP -> HFP) whenever something opens their microphone — which
    /// is precisely what recording a call does. The rate halves, and because a profile switch is not a
    /// device change, no HAL listener fires and nothing rebuilds. So a Bluetooth device's rate right
    /// now predicts nothing about its rate a second from now: never trust one as a clock.
    private static func isBluetooth(_ device: AudioObjectID) -> Bool {
        var transport = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &transport) == noErr
        else { return false }   // unknown transport: leave it to the rate check, don't force a move
        return transport == kAudioDeviceTransportTypeBluetooth
            || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    /// Virtual and aggregate devices come and go with the apps that install them — never a safe clock.
    private static func isVirtual(_ device: AudioObjectID) -> Bool {
        var transport = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &transport) == noErr
        else { return true }   // unknown transport: treat as unsafe
        return transport == kAudioDeviceTransportTypeVirtual
            || transport == kAudioDeviceTransportTypeAggregate
    }

    private static func hasOutputStreams(_ device: AudioObjectID) -> Bool {
        var size = UInt32(0)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr else { return false }
        return size > 0
    }

    private static func isBuiltIn(_ device: AudioObjectID) -> Bool {
        var transport = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &transport) == noErr
        else { return false }
        return transport == kAudioDeviceTransportTypeBuiltIn
    }

    /// Current nominal sample rate of a device — diagnostic only. Reveals when the output device
    /// has dropped to a hands-free rate underneath us.
    static func deviceNominalRate(_ device: AudioObjectID) -> Double {
        guard device != kAudioObjectUnknown else { return 0 }
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let st = AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &rate)
        return st == noErr ? Double(rate) : 0
    }

    private static func deviceUID(_ device: AudioObjectID) -> String? {
        var uid: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let st = withUnsafeMutablePointer(to: &uid) {
            AudioObjectGetPropertyData(device, &addr, 0, nil, &size, $0)
        }
        return st == noErr ? (uid as String) : nil
    }

    private static func deviceName(_ device: AudioObjectID) -> String {
        var name: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let st = withUnsafeMutablePointer(to: &name) {
            AudioObjectGetPropertyData(device, &addr, 0, nil, &size, $0)
        }
        return st == noErr ? (name as String) : "?"
    }

    /// Destroy any private aggregate devices left over from a prior helper crash (their tap is already
    /// gone). Mirrors the spike's startup sweep; safe because the UID prefix is Parley-specific.
    private static func sweepOrphanedAggregates() {
        var size: UInt32 = 0
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr else { return }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        guard count > 0 else { return }
        var devices = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &devices) == noErr else { return }
        for dev in devices {
            guard let uid = deviceUID(dev), uid.hasPrefix(aggregateUIDPrefix) else { continue }
            let st = AudioHardwareDestroyAggregateDevice(dev)
            Logger.audio.info("System tap swept orphaned aggregate \(uid, privacy: .public): \(st == noErr ? "ok" : "\(st)", privacy: .public)")
        }
    }
}

/// What one tap callback measured before it handed its samples over (#247), in host-clock ticks
/// (`mach_absolute_time`), and the pause it ends. Passed by value.
struct TapCycleLead {
    /// Where the cycle's total is counted from: the HAL's cycle start (`inNow`), or the callback's
    /// first line when `inNow` carried no host time.
    let startTicks: UInt64
    /// From the HAL's cycle start to the callback's first line. 0 = not measured.
    let queueWaitTicks: UInt64
    /// Buffer allocation, copy and conversion to 48 kHz mono Int16.
    let convertTicks: UInt64
    /// The pause in the tap's IO this callback ends (`RateDriftMonitor.Verdict.paused`), in seconds; 0 for none.
    let pausedSeconds: Double
}

enum SystemTapError: LocalizedError {
    case tapCreateFailed(OSStatus)
    case noTap
    case noDefaultOutput
    case aggregateCreateFailed(OSStatus)
    case formatReadFailed
    case ioProcCreateFailed(OSStatus)
    case deviceStartFailed(OSStatus)
    /// The aggregate's input could not be shown to be the tap's alone (`TapInputLayout`): nothing is recorded.
    case tapStreamUnidentified(TapInputLayout.Refusal)

    var errorDescription: String? {
        switch self {
        case .tapCreateFailed(let st):
            return "Could not create the system-audio tap (\(st)) — grant System Audio Recording in System Settings › Privacy & Security"
        case .noTap:
            return "System-audio tap missing"
        case .noDefaultOutput:
            return "No default output device to tap"
        case .aggregateCreateFailed(let st):
            return "Could not create the tap aggregate device (\(st))"
        case .formatReadFailed:
            return "Could not read the system-audio tap format"
        case .ioProcCreateFailed(let st):
            return "Could not install the system-audio IO callback (\(st))"
        case .deviceStartFailed(let st):
            return "Could not start the system-audio tap device (\(st))"
        case .tapStreamUnidentified(let refusal):
            return refusal.message
        }
    }
}
