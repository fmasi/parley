import Foundation
import os

public enum SummaryProviderType: String, Codable, Equatable, Sendable {
    case openai
    case lmstudio
}

/// Which mechanism captures system (remote) audio. `coreAudioTap` — the Core Audio output process tap
/// (#103) — is the default for new installs (`Config.default`): a strict superset that also captures
/// Continuity/telephony + VoIP that SCK misses. `screenCaptureKit` is the retiring legacy path (#221):
/// still selectable, and what a pre-existing config without the key decodes to, but not a fallback —
/// nothing switches to it on its own.
public enum SystemAudioSource: String, Codable, Equatable, Sendable {
    case screenCaptureKit = "sck"
    case coreAudioTap = "core_audio_tap"
}

/// Whether AI agents on this Mac may read the meetings through Parley's MCP server (#152): `read` lets them search and
/// read every transcript and summary, never change one; `off` (the default) answers every call with how to turn it on.
/// Decode-tolerant: anything but exactly `"read"` — an unknown word, another type, `null` — is `off`, and never stops
/// the rest of config.json from loading. Fail closed: access is granted only by the one value that says so.
public enum AgentAccessMode: String, Codable, Equatable, Sendable {
    case off
    case read

    public init(from decoder: Decoder) throws {
        self = AgentAccessMode(configValue: try? decoder.singleValueContainer().decode(String.self))
    }

    /// The one rule: exactly the string `"read"` is `.read`; anything else, of any type, or nothing, is `.off`.
    public init(configValue: Any?) {
        self = (configValue as? String).flatMap(AgentAccessMode.init(rawValue:)) ?? .off
    }

    /// `agent_access` read straight from config.json's bytes, by the same rule as the decode: what the MCP process uses,
    /// which must not go through `ConfigManager` (it migrates the Keychain on every load). Not JSON, not an object, or
    /// no such top-level key: `.off`.
    public init(configJSON data: Data) {
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        self.init(configValue: root?[Config.CodingKeys.agentAccess.rawValue])
    }
}

/// Meeting screenshots (#209): `on` (the default, Decided) registers the screenshot shortcut and shows the menu row
/// during every recording; `off` does neither. Decode-tolerant the other way round from `agent_access`: anything but
/// exactly `"off"` is `on`, and never stops config.json from loading.
public enum ScreenshotsMode: String, Codable, Equatable, Sendable {
    case on
    case off

    public init(from decoder: Decoder) throws {
        self = (try? decoder.singleValueContainer().decode(String.self)) == "off" ? .off : .on
    }
}

public struct SummaryConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var provider: SummaryProviderType
    public var endpoint: String
    public var model: String
    public var contextLength: Int?
    /// Safety margin on estimated input tokens (default 10 = 10%).
    /// Applied before adding maxOutputTokens to get the final context_length.
    public var contextOverheadPercent: Int?
    /// Tokens reserved for the summary response (default 2048).
    public var maxOutputTokens: Int?
    /// Seconds to wait for the model to produce a summary (default 600).
    ///
    /// URLSession's stock 60s is the wrong order of magnitude for a LOCAL model summarising a long
    /// meeting: it accepts the request immediately, then generates for minutes. Two real recordings
    /// failed at exactly 60s (#173) — the transcript was fine both times, only the summary was lost.
    public var requestTimeoutSeconds: Int?

    public init(
        enabled: Bool,
        provider: SummaryProviderType = .openai,
        endpoint: String,
        model: String,
        contextLength: Int? = nil,
        contextOverheadPercent: Int? = nil,
        maxOutputTokens: Int? = nil,
        requestTimeoutSeconds: Int? = nil
    ) {
        self.enabled = enabled
        self.provider = provider
        self.endpoint = endpoint
        self.model = model
        self.contextLength = contextLength
        self.contextOverheadPercent = contextOverheadPercent
        self.maxOutputTokens = maxOutputTokens
        self.requestTimeoutSeconds = requestTimeoutSeconds
    }

    enum CodingKeys: String, CodingKey {
        case enabled
        case provider
        case endpoint
        // No `apiKey` key (#48): the field was removed from `SummaryConfig` entirely and lives in
        // the Keychain (`SummaryAPIKeyStore`) instead, so it is structurally impossible to
        // round-trip a plaintext key through config.json again. `ConfigManager` migrates any
        // `api_key` still present in an old config.json on load, then strips it.
        case model
        case contextLength = "context_length"
        case contextOverheadPercent = "context_overhead_percent"
        case maxOutputTokens = "max_output_tokens"
        case requestTimeoutSeconds = "request_timeout_seconds"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decode(Bool.self, forKey: .enabled)
        provider = try c.decodeIfPresent(SummaryProviderType.self, forKey: .provider) ?? .openai
        endpoint = try c.decode(String.self, forKey: .endpoint)
        // `api_key`, if present in the JSON, is intentionally not decoded here — see the
        // CodingKeys comment above. It is unknown-key noise to this decoder; `ConfigManager`
        // migrates it out of the file separately, on a raw JSON pass, before this ever runs.
        model = try c.decode(String.self, forKey: .model)
        contextLength = try c.decodeIfPresent(Int.self, forKey: .contextLength)
        contextOverheadPercent = try c.decodeIfPresent(Int.self, forKey: .contextOverheadPercent)
        maxOutputTokens = try c.decodeIfPresent(Int.self, forKey: .maxOutputTokens)
        // Hand-written decoder: adding a property to CodingKeys is NOT enough, it must be decoded
        // here too. Omitting this line meant `request_timeout_seconds` was accepted in config.json
        // and silently ignored — the knob added to fix #173 did nothing.
        requestTimeoutSeconds = try c.decodeIfPresent(Int.self, forKey: .requestTimeoutSeconds)
    }
}

public struct Config: Codable, Equatable, Sendable {
    public var recordingDirectory: String
    public var silenceTimeoutMinutes: Int
    public var silenceDetectionEnabled: Bool
    public var outputFormat: String
    public var launchOnStartup: Bool
    public var suppressCaptureWarning: Bool
    public var lastMicrophoneDeviceId: String?
    /// The inputs the user chose by hand (a start or a switch on a specific mic), newest first, at most
    /// `MicTargeting.userChoiceLimit`. Passed to the helper so a follow away from a removed mic while the
    /// lid is closed lands on one of them, not on the silent built-in mic (#315). `nil` = none yet.
    public var recentMicrophoneDeviceIds: [String]?
    public var engine: EngineID
    public var systemAudioSource: SystemAudioSource
    public var vadSpeechThreshold: Double?
    /// Diarization clustering distance threshold (Euclidean, unit-normalized embeddings).
    /// LOWER = stricter = keeps speakers apart; HIGHER = merges them. nil = FluidAudio default (0.6).
    public var diarizationClusteringThreshold: Double?
    /// Upper bound on diarized speakers per stream. nil = unbounded.
    public var diarizationMaxSpeakers: Int?
    /// Share of a stream's speech below which a diarization cluster is absorbed into the dominant
    /// speaker (#65). nil = `DiarizationCleanup.defaultMinShare`; `0` disables absorption.
    public var diarizationMinSpeakerShare: Double?

    /// The value handed to `DiarizationCleanup`. `0` in config means "off", which must become `nil`
    /// here rather than a literal 0 — a 0 threshold would absorb nothing while still claiming to be
    /// enabled, and the difference matters when reading a log.
    public var resolvedDiarizationMinSpeakerShare: Double? {
        guard let share = diarizationMinSpeakerShare else { return DiarizationCleanup.defaultMinShare }
        guard share > 0 else { return nil }
        // Past `maxSensibleShare` the knob stops describing fragments and starts deleting people:
        // absorption only runs when some cluster holds >= 50%, so a share of 0.45 would swallow a
        // speaker holding 40% of the conversation. Clamp rather than obey.
        //
        // Deliberately SILENT here: this is read once per stream per chunk, so warning from a
        // computed property would print the same line eight times on a two-hour meeting.
        // `ConfigManager.load` warns once, when the file is read.
        guard share <= DiarizationCleanup.maxSensibleShare else {
            return DiarizationCleanup.defaultMinShare
        }
        return share
    }
    /// Exclude overlapped speech when computing speaker embeddings. **Defaults to TRUE** (nil resolves
    /// to true at every consumer). Do not set this to false.
    ///
    /// Including overlap makes every embedding a blend of whoever was talking, so they all converge
    /// and the clusterer sees ONE speaker. Measured on AMI ES2004a, a 4-speaker reference meeting:
    ///     false -> 1 speaker  (639 of 642 embeddings in a single cluster)
    ///     true  -> 4 speakers (correct)
    /// The old code forced false on the theory that a mixed mono stream is "all overlap"; that is
    /// wrong (the mask marks frames where two SPEAKERS overlap) and it silently destroyed speaker
    /// identity on every multi-party recording for months.
    public var diarizationExcludeOverlap: Bool?
    /// Where the diarizer's models run (`DiarizationComputeUnits`): `.all` (the default, the GPU),
    /// `.neuralEngine` (about half the memory, a little slower), `.cpuOnly`.
    public var diarizationComputeUnits: DiarizationComputeUnits
    /// The value actually handed to the diarizer. Lives here, not as a `??` at the call site, so a
    /// regression to `false` FAILS A TEST instead of shipping green: the call site is in the app
    /// target, which the unit suite cannot reach, and the ground-truth AMI guard runs in a separate
    /// CI job. `false` collapses every speaker into one cluster (AMI ES2004a: 1 speaker, not 4).
    public var resolvedDiarizationExcludeOverlap: Bool { diarizationExcludeOverlap ?? true }

    /// Keep the uncompressed source WAVs after AAC archiving. Diagnostic: archives are lossy and
    /// speaker embeddings are far more sensitive to that than speech intelligibility is.
    public var preserveSourceWAV: Bool?
    /// Capture knobs handed to the helper as `CaptureOptions` before each start (§5, §10). `nil` =
    /// the shipped behaviour: tap auto-start on, the exact-zero remote soft alarm off, no frame drop.
    public var tapAutoStart: Bool?
    public var remoteExactZeroSoftAlarmSeconds: Int?
    /// DIAGNOSTIC ONLY (device item D-04): the helper drops every tap buffer before the heartbeat.
    public var debugDropTapFrames: Bool?
    /// DIAGNOSTIC ONLY (#247): the WAV writers skip their periodic `fsync`.
    public var debugSkipWavSync: Bool?
    public var echoTemporalThreshold: Double?
    public var echoTextThreshold: Double?
    /// DEPRECATED (#242): read and written back so existing config files keep working, and ignored.
    /// The echo decision no longer uses the voice similarity; it is recorded as evidence only.
    public var echoEmbeddingThreshold: Double?
    /// Who is late (#252): a local cluster whose matched lines lead the remote by more than this (median,
    /// seconds) is the original, not the echo. nil = `EchoDeduplicator.defaultLocalLeadMarginSeconds`.
    public var echoLocalLeadMarginSeconds: Double?

    /// The margin echo dedup is handed: the configured one within `EchoDeduplicator.localLeadMarginRange`,
    /// else the default. Silent here (read per chunk); `ConfigManager.load` warns once.
    public var resolvedEchoLocalLeadMarginSeconds: Double {
        guard let margin = echoLocalLeadMarginSeconds, EchoDeduplicator.localLeadMarginRange.contains(margin) else {
            return EchoDeduplicator.defaultLocalLeadMarginSeconds
        }
        return margin
    }
    public var archiveBitrateKbps: Int
    public var audioArchiveLimitHours: Int
    public var chunkDurationMinutes: Int
    public var chunkProcessingQos: String
    public var mergeChunkedAudio: Bool
    public var modelUpdateCheckEnabled: Bool
    /// Minutes ahead of `now` to consider scheduled meetings as "imminent" for calendar
    /// auto-naming. 10 minutes covers the common "I clicked record before the meeting
    /// actually started" case without dragging unrelated future meetings into the name.
    /// Set to 0 to disable lookahead entirely (current-meeting-only behavior).
    public var calendarLookaheadMinutes: Int
    /// Meeting sensing (#118): `.prompt` offers to record when a meeting app starts using the mic;
    /// `.off` disables sensing entirely. Default ON with disclosure (D6). Never auto-records.
    public var meetingSensing: MeetingSenseMode
    /// Apps meeting sensing never offers to record for ("Never ask for <App>"): `MeetingApp.id` family identifiers,
    /// e.g. `us.zoom.xos`. Default empty. An id no family has is kept and ignored; decoded tolerantly (`LossyStrings`).
    public var meetingSensingIgnoredApps: [String]
    /// Mic echo cancellation (#342): `.on` cancels the far end coming back through the speakers in a
    /// copy of each chunk's mic that ASR and diarization read; the raw mic stays the recording.
    /// Default `.off` until the device test.
    public var micEchoCancel: MicEchoCancelMode
    /// Live transcript (#406): `.on` shows a draft of the call while it records; the profile picks its tier. Default
    /// `.off` on every Mac. The draft is never the record (docs/specs/live-transcript.md). Nothing reads it yet (M1).
    public var liveTranscript: LiveTranscriptMode
    /// Agent access (#152): whether the MCP server may answer AI agents' reads. Default `.off`; no Settings UI yet.
    public var agentAccess: AgentAccessMode
    /// Meeting screenshots (#209): on by default. The shortcut (`screenshot_shortcut`, `ctrl+opt+cmd+s`), the stored
    /// image's long edge and HEIC quality (clamped by `ScreenshotEncoder`), the per-recording cap, and whether the one
    /// after-call Screen Recording offer was shown (`ScreenshotPermissionFallback`). No Settings control for the sizes.
    public var screenshots: ScreenshotsMode
    public var screenshotShortcut: String
    public var screenshotMaxLongEdge: Int?
    public var screenshotQuality: Double?
    public var screenshotMaxPerRecording: Int?
    public var screenshotPermissionOffered: Bool
    /// Speaker memory (#68): `.on` keeps an encrypted voice print of each person the user names and
    /// recognises them later. Default `.off`: opt-in, asked once in the rename dialog.
    public var speakerMemory: SpeakerMemoryMode
    /// When recognised names are applied. Only `.onSave` exists before PR E; `.atFinish` is read and
    /// written back but not acted on (`resolvedSpeakerMemoryApply`).
    public var speakerMemoryApply: SpeakerMemoryApply
    /// Overrides of the matcher's thresholds, clamped by `SpeakerMemoryPolicy.resolve`. nil = calibrated.
    public var speakerMemoryAutoThreshold: Double?
    public var speakerMemorySuggestThreshold: Double?
    public var speakerMemoryMargin: Double?
    public var speakerMemoryAutoMinRecordings: Int?
    /// Days an unnamed speaker's voice print is kept before it is dropped (`SpeakerMemoryPolicy.pendingDays`:
    /// nil = 30, clamped to 1…365). No Settings control: config.json only.
    public var speakerMemoryPendingDays: Int?
    public var summary: SummaryConfig?
    /// The summary model in use (zero-setup summaries §3). `nil` = an install from before the key: the
    /// `summary` block alone decides, as it always did. Read only through `SummaryRoute.resolve`.
    public var summaryModel: SummaryModelChoice?
    /// Name an unnamed recording ("" or "<App> call") from its summary's suggested title. Default `.on`.
    public var summaryNamesRecordings: SummaryNamingMode
    /// The model-catalog revision whose "New models available" prompt was answered. Default 0.
    public var modelsPromptSeen: Int
    /// The recordings folder the owner chose to keep although a cloud service syncs it (`RecordingsFolderSync`): the very
    /// path. Empty (default) = none kept; the warning in Setup, Settings and the menu then shows for a synced folder. A
    /// different folder is asked about again.
    public var acceptedSyncedRecordingsFolder: String

    /// The screenshot shortcut config.json names, or ⌃⌥⌘S when it cannot be read or is not allowed.
    public var resolvedScreenshotShortcut: ScreenshotShortcut { ScreenshotShortcut.resolved(configString: screenshotShortcut) }
    /// `screenshot_max_long_edge`, clamped to 1280…5120; 2560 when absent.
    public var resolvedScreenshotMaxLongEdge: Int {
        min(max(screenshotMaxLongEdge ?? ScreenshotEncoder.defaultMaxLongEdge, ScreenshotEncoder.longEdgeRange.lowerBound),
            ScreenshotEncoder.longEdgeRange.upperBound)
    }
    /// `screenshot_quality`, clamped to 0.3…0.9; 0.55 when absent or not finite.
    public var resolvedScreenshotQuality: Double {
        guard let q = screenshotQuality, q.isFinite else { return ScreenshotEncoder.defaultQuality }
        return min(max(q, ScreenshotEncoder.qualityRange.lowerBound), ScreenshotEncoder.qualityRange.upperBound)
    }
    /// `screenshot_max_per_recording`: 500 when absent; at least 1.
    public var resolvedScreenshotMaxPerRecording: Int {
        max(1, screenshotMaxPerRecording ?? ScreenshotPolicy.defaultMaxPerRecording)
    }

    /// Returns `chunkDurationMinutes` clamped to a minimum of 10.
    public var validatedChunkDuration: Int {
        max(chunkDurationMinutes, 10)
    }

    /// Maps `chunkProcessingQos` string to a `DispatchQoS.QoSClass`.
    /// Falls back to `.utility` for unrecognised values.
    public var resolvedQos: DispatchQoS.QoSClass {
        switch chunkProcessingQos {
        case "userInteractive": return .userInteractive
        case "userInitiated":   return .userInitiated
        case "utility":         return .utility
        case "background":      return .background
        default:                return .utility
        }
    }

    public static let `default` = Config(
        recordingDirectory: NSHomeDirectory() + "/Documents/Recordings",
        silenceTimeoutMinutes: 5,
        silenceDetectionEnabled: true,
        outputFormat: "txt",
        launchOnStartup: true,
        suppressCaptureWarning: false,
        lastMicrophoneDeviceId: nil,
        engine: .resolvedDefault,
        // §11.1: new installs record with the tap; the decode fallback below stays SCK for pre-existing configs.
        systemAudioSource: .coreAudioTap,
        vadSpeechThreshold: nil,
        diarizationClusteringThreshold: nil,
        diarizationMaxSpeakers: nil,
        diarizationMinSpeakerShare: nil,
        diarizationExcludeOverlap: nil,
        diarizationComputeUnits: .all,
        preserveSourceWAV: nil,
        tapAutoStart: nil,
        remoteExactZeroSoftAlarmSeconds: nil,
        debugDropTapFrames: nil,
        debugSkipWavSync: nil,
        echoTemporalThreshold: nil,
        echoTextThreshold: nil,
        echoEmbeddingThreshold: nil,
        echoLocalLeadMarginSeconds: nil,
        archiveBitrateKbps: 64,
        audioArchiveLimitHours: 15,
        chunkDurationMinutes: 30,
        chunkProcessingQos: "utility",
        mergeChunkedAudio: true,
        modelUpdateCheckEnabled: false,
        calendarLookaheadMinutes: 10,
        meetingSensing: .prompt,
        meetingSensingIgnoredApps: [],
        micEchoCancel: .off,
        liveTranscript: .off,
        agentAccess: .off,
        screenshots: .on,
        speakerMemory: .off,
        speakerMemoryApply: .onSave,
        summary: nil,
        summaryModel: nil,
        summaryNamesRecordings: .on,
        modelsPromptSeen: 0,
        acceptedSyncedRecordingsFolder: ""
    )

    public init(
        recordingDirectory: String = NSHomeDirectory() + "/Documents/Recordings",
        silenceTimeoutMinutes: Int = 5,
        silenceDetectionEnabled: Bool = true,
        outputFormat: String = "txt",
        launchOnStartup: Bool = true,
        suppressCaptureWarning: Bool = false,
        lastMicrophoneDeviceId: String? = nil,
        recentMicrophoneDeviceIds: [String]? = nil,
        engine: EngineID = .resolvedDefault,
        systemAudioSource: SystemAudioSource = .screenCaptureKit,
        vadSpeechThreshold: Double? = nil,
        diarizationClusteringThreshold: Double? = nil,
        diarizationMaxSpeakers: Int? = nil,
        diarizationMinSpeakerShare: Double? = nil,
        diarizationExcludeOverlap: Bool? = nil,
        diarizationComputeUnits: DiarizationComputeUnits = .all,
        preserveSourceWAV: Bool? = nil,
        tapAutoStart: Bool? = nil,
        remoteExactZeroSoftAlarmSeconds: Int? = nil,
        debugDropTapFrames: Bool? = nil,
        debugSkipWavSync: Bool? = nil,
        echoTemporalThreshold: Double? = nil,
        echoTextThreshold: Double? = nil,
        echoEmbeddingThreshold: Double? = nil,
        echoLocalLeadMarginSeconds: Double? = nil,
        archiveBitrateKbps: Int = 64,
        audioArchiveLimitHours: Int = 15,
        chunkDurationMinutes: Int = 30,
        chunkProcessingQos: String = "utility",
        mergeChunkedAudio: Bool = true,
        modelUpdateCheckEnabled: Bool = false,
        calendarLookaheadMinutes: Int = 10,
        meetingSensing: MeetingSenseMode = .prompt,
        meetingSensingIgnoredApps: [String] = [],
        micEchoCancel: MicEchoCancelMode = .off,
        liveTranscript: LiveTranscriptMode = .off,
        agentAccess: AgentAccessMode = .off,
        screenshots: ScreenshotsMode = .on,
        screenshotShortcut: String = ScreenshotShortcut.default.configString,
        screenshotMaxLongEdge: Int? = nil,
        screenshotQuality: Double? = nil,
        screenshotMaxPerRecording: Int? = nil,
        screenshotPermissionOffered: Bool = false,
        speakerMemory: SpeakerMemoryMode = .off,
        speakerMemoryApply: SpeakerMemoryApply = .onSave,
        speakerMemoryAutoThreshold: Double? = nil,
        speakerMemorySuggestThreshold: Double? = nil,
        speakerMemoryMargin: Double? = nil,
        speakerMemoryAutoMinRecordings: Int? = nil,
        speakerMemoryPendingDays: Int? = nil,
        summary: SummaryConfig? = nil,
        summaryModel: SummaryModelChoice? = nil,
        summaryNamesRecordings: SummaryNamingMode = .on,
        modelsPromptSeen: Int = 0,
        acceptedSyncedRecordingsFolder: String = ""
    ) {
        self.recordingDirectory = recordingDirectory
        self.silenceTimeoutMinutes = silenceTimeoutMinutes
        self.silenceDetectionEnabled = silenceDetectionEnabled
        self.outputFormat = outputFormat
        self.launchOnStartup = launchOnStartup
        self.suppressCaptureWarning = suppressCaptureWarning
        self.lastMicrophoneDeviceId = lastMicrophoneDeviceId
        self.recentMicrophoneDeviceIds = recentMicrophoneDeviceIds
        self.engine = engine
        self.systemAudioSource = systemAudioSource
        self.vadSpeechThreshold = vadSpeechThreshold
        self.diarizationClusteringThreshold = diarizationClusteringThreshold
        self.diarizationMaxSpeakers = diarizationMaxSpeakers
        self.diarizationMinSpeakerShare = diarizationMinSpeakerShare
        self.diarizationExcludeOverlap = diarizationExcludeOverlap
        self.diarizationComputeUnits = diarizationComputeUnits
        self.preserveSourceWAV = preserveSourceWAV
        self.tapAutoStart = tapAutoStart
        self.remoteExactZeroSoftAlarmSeconds = remoteExactZeroSoftAlarmSeconds
        self.debugDropTapFrames = debugDropTapFrames
        self.debugSkipWavSync = debugSkipWavSync
        self.echoTemporalThreshold = echoTemporalThreshold
        self.echoTextThreshold = echoTextThreshold
        self.echoEmbeddingThreshold = echoEmbeddingThreshold
        self.echoLocalLeadMarginSeconds = echoLocalLeadMarginSeconds
        self.archiveBitrateKbps = archiveBitrateKbps
        self.audioArchiveLimitHours = audioArchiveLimitHours
        self.chunkDurationMinutes = chunkDurationMinutes
        self.chunkProcessingQos = chunkProcessingQos
        self.mergeChunkedAudio = mergeChunkedAudio
        self.modelUpdateCheckEnabled = modelUpdateCheckEnabled
        self.calendarLookaheadMinutes = calendarLookaheadMinutes
        self.meetingSensing = meetingSensing
        self.meetingSensingIgnoredApps = meetingSensingIgnoredApps
        self.micEchoCancel = micEchoCancel
        self.liveTranscript = liveTranscript
        self.agentAccess = agentAccess
        self.screenshots = screenshots
        self.screenshotShortcut = screenshotShortcut
        self.screenshotMaxLongEdge = screenshotMaxLongEdge
        self.screenshotQuality = screenshotQuality
        self.screenshotMaxPerRecording = screenshotMaxPerRecording
        self.screenshotPermissionOffered = screenshotPermissionOffered
        self.speakerMemory = speakerMemory
        self.speakerMemoryApply = speakerMemoryApply
        self.speakerMemoryAutoThreshold = speakerMemoryAutoThreshold
        self.speakerMemorySuggestThreshold = speakerMemorySuggestThreshold
        self.speakerMemoryMargin = speakerMemoryMargin
        self.speakerMemoryAutoMinRecordings = speakerMemoryAutoMinRecordings
        self.speakerMemoryPendingDays = speakerMemoryPendingDays
        self.summary = summary
        self.summaryModel = summaryModel
        self.summaryNamesRecordings = summaryNamesRecordings
        self.modelsPromptSeen = modelsPromptSeen
        self.acceptedSyncedRecordingsFolder = acceptedSyncedRecordingsFolder
    }

    enum CodingKeys: String, CodingKey {
        case recordingDirectory = "recording_directory"
        case silenceTimeoutMinutes = "silence_timeout_minutes"
        case silenceDetectionEnabled = "silence_detection_enabled"
        case outputFormat = "output_format"
        case launchOnStartup = "launch_on_startup"
        case suppressCaptureWarning = "suppress_capture_warning"
        case lastMicrophoneDeviceId = "last_microphone_device_id"
        case recentMicrophoneDeviceIds = "recent_microphone_device_ids"
        case engine
        case systemAudioSource = "system_audio_source"
        case vadSpeechThreshold = "vad_speech_threshold"
        case diarizationClusteringThreshold = "diarization_clustering_threshold"
        case diarizationMaxSpeakers = "diarization_max_speakers"
        case diarizationMinSpeakerShare = "diarization_min_speaker_share"
        case diarizationExcludeOverlap = "diarization_exclude_overlap"
        case diarizationComputeUnits = "diarization_compute_units"
        case preserveSourceWAV = "preserve_source_wav"
        case tapAutoStart = "tap_auto_start"
        case remoteExactZeroSoftAlarmSeconds = "remote_exact_zero_soft_alarm_seconds"
        case debugDropTapFrames = "debug_drop_tap_frames"
        case debugSkipWavSync = "debug_skip_wav_sync"
        case echoTemporalThreshold = "echo_temporal_threshold"
        case echoTextThreshold = "echo_text_threshold"
        case echoEmbeddingThreshold = "echo_embedding_threshold"
        case echoLocalLeadMarginSeconds = "echo_local_lead_margin_seconds"
        case archiveBitrateKbps = "archive_bitrate_kbps"
        case audioArchiveLimitHours = "audio_archive_limit_hours"
        case chunkDurationMinutes = "chunk_duration_minutes"
        case chunkProcessingQos = "chunk_processing_qos"
        case mergeChunkedAudio = "merge_chunked_audio"
        case modelUpdateCheckEnabled = "model_update_check_enabled"
        case calendarLookaheadMinutes = "calendar_lookahead_minutes"
        case meetingSensing = "meeting_sensing"
        case meetingSensingIgnoredApps = "meeting_sensing_ignored_apps"
        case micEchoCancel = "mic_echo_cancel"
        case liveTranscript = "live_transcript"
        case agentAccess = "agent_access"
        case screenshots
        case screenshotShortcut = "screenshot_shortcut"
        case screenshotMaxLongEdge = "screenshot_max_long_edge"
        case screenshotQuality = "screenshot_quality"
        case screenshotMaxPerRecording = "screenshot_max_per_recording"
        case screenshotPermissionOffered = "screenshot_permission_offered"
        case speakerMemory = "speaker_memory"
        case speakerMemoryApply = "speaker_memory_apply"
        case speakerMemoryAutoThreshold = "speaker_memory_auto_threshold"
        case speakerMemorySuggestThreshold = "speaker_memory_suggest_threshold"
        case speakerMemoryMargin = "speaker_memory_margin"
        case speakerMemoryAutoMinRecordings = "speaker_memory_auto_min_recordings"
        case speakerMemoryPendingDays = "speaker_memory_pending_days"
        case summary
        case summaryModel = "summary_model"
        case summaryNamesRecordings = "summary_names_recordings"
        case modelsPromptSeen = "models_prompt_seen"
        case acceptedSyncedRecordingsFolder = "accepted_synced_recordings_folder"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        recordingDirectory = try c.decode(String.self, forKey: .recordingDirectory)
        silenceTimeoutMinutes = try c.decode(Int.self, forKey: .silenceTimeoutMinutes)
        silenceDetectionEnabled = try c.decode(Bool.self, forKey: .silenceDetectionEnabled)
        outputFormat = try c.decode(String.self, forKey: .outputFormat)
        launchOnStartup = try c.decode(Bool.self, forKey: .launchOnStartup)
        suppressCaptureWarning = try c.decode(Bool.self, forKey: .suppressCaptureWarning)
        lastMicrophoneDeviceId = try c.decodeIfPresent(String.self, forKey: .lastMicrophoneDeviceId)
        recentMicrophoneDeviceIds = try c.decodeIfPresent([String].self, forKey: .recentMicrophoneDeviceIds)
        // Unlike system_audio_source below, a missing key here follows the CURRENT default: on
        // macOS 26+ the old default (SpeechAnalyzer) produces blank transcripts (#223), so pinning
        // a legacy config to it would pin a total-loss bug rather than a live setup.
        engine = try c.decodeIfPresent(EngineID.self, forKey: .engine) ?? .resolvedDefault
        systemAudioSource = try c.decodeIfPresent(SystemAudioSource.self, forKey: .systemAudioSource) ?? .screenCaptureKit
        vadSpeechThreshold = try c.decodeIfPresent(Double.self, forKey: .vadSpeechThreshold)
        diarizationClusteringThreshold = try c.decodeIfPresent(Double.self, forKey: .diarizationClusteringThreshold)
        diarizationMaxSpeakers = try c.decodeIfPresent(Int.self, forKey: .diarizationMaxSpeakers)
        diarizationMinSpeakerShare = try c.decodeIfPresent(Double.self, forKey: .diarizationMinSpeakerShare)
        diarizationExcludeOverlap = try c.decodeIfPresent(Bool.self, forKey: .diarizationExcludeOverlap)
        diarizationComputeUnits = try c.decodeIfPresent(DiarizationComputeUnits.self, forKey: .diarizationComputeUnits) ?? .all
        preserveSourceWAV = try c.decodeIfPresent(Bool.self, forKey: .preserveSourceWAV)
        tapAutoStart = try c.decodeIfPresent(Bool.self, forKey: .tapAutoStart)
        remoteExactZeroSoftAlarmSeconds = try c.decodeIfPresent(Int.self, forKey: .remoteExactZeroSoftAlarmSeconds)
        debugDropTapFrames = try c.decodeIfPresent(Bool.self, forKey: .debugDropTapFrames)
        debugSkipWavSync = try c.decodeIfPresent(Bool.self, forKey: .debugSkipWavSync)
        echoTemporalThreshold = try c.decodeIfPresent(Double.self, forKey: .echoTemporalThreshold)
        echoTextThreshold = try c.decodeIfPresent(Double.self, forKey: .echoTextThreshold)
        echoEmbeddingThreshold = try c.decodeIfPresent(Double.self, forKey: .echoEmbeddingThreshold)
        echoLocalLeadMarginSeconds = try c.decodeIfPresent(Double.self, forKey: .echoLocalLeadMarginSeconds)
        archiveBitrateKbps = try c.decodeIfPresent(Int.self, forKey: .archiveBitrateKbps) ?? 64
        audioArchiveLimitHours = try c.decodeIfPresent(Int.self, forKey: .audioArchiveLimitHours) ?? 15
        chunkDurationMinutes = try c.decodeIfPresent(Int.self, forKey: .chunkDurationMinutes) ?? 30
        chunkProcessingQos = try c.decodeIfPresent(String.self, forKey: .chunkProcessingQos) ?? "utility"
        mergeChunkedAudio = try c.decodeIfPresent(Bool.self, forKey: .mergeChunkedAudio) ?? true
        modelUpdateCheckEnabled = try c.decodeIfPresent(Bool.self, forKey: .modelUpdateCheckEnabled) ?? false
        calendarLookaheadMinutes = try c.decodeIfPresent(Int.self, forKey: .calendarLookaheadMinutes) ?? 10
        meetingSensing = try c.decodeIfPresent(MeetingSenseMode.self, forKey: .meetingSensing) ?? .prompt
        meetingSensingIgnoredApps = (try? c.decodeIfPresent(LossyStrings.self, forKey: .meetingSensingIgnoredApps))?.values ?? []
        micEchoCancel = try c.decodeIfPresent(MicEchoCancelMode.self, forKey: .micEchoCancel) ?? .off
        // A value of the wrong type is off, never a config that fails to load (`LiveTranscriptMode.init(from:)`).
        liveTranscript = try c.decodeIfPresent(LiveTranscriptMode.self, forKey: .liveTranscript) ?? .off
        // A value of the wrong type is off, never a config that fails to load (`AgentAccessMode.init(from:)`).
        agentAccess = try c.decodeIfPresent(AgentAccessMode.self, forKey: .agentAccess) ?? .off
        // Screenshots (#209): every key read tolerantly — a wrong type is the default, never a config that fails to load.
        screenshots = (try? c.decodeIfPresent(ScreenshotsMode.self, forKey: .screenshots)) ?? .on
        screenshotShortcut = ((try? c.decodeIfPresent(String.self, forKey: .screenshotShortcut)) ?? nil)
            ?? ScreenshotShortcut.default.configString
        screenshotMaxLongEdge = (try? c.decodeIfPresent(Int.self, forKey: .screenshotMaxLongEdge)) ?? nil
        screenshotQuality = (try? c.decodeIfPresent(Double.self, forKey: .screenshotQuality)) ?? nil
        screenshotMaxPerRecording = (try? c.decodeIfPresent(Int.self, forKey: .screenshotMaxPerRecording)) ?? nil
        screenshotPermissionOffered = ((try? c.decodeIfPresent(Bool.self, forKey: .screenshotPermissionOffered)) ?? nil) ?? false
        speakerMemory = try c.decodeIfPresent(SpeakerMemoryMode.self, forKey: .speakerMemory) ?? .off
        speakerMemoryApply = try c.decodeIfPresent(SpeakerMemoryApply.self, forKey: .speakerMemoryApply) ?? .onSave
        speakerMemoryAutoThreshold = try c.decodeIfPresent(Double.self, forKey: .speakerMemoryAutoThreshold)
        speakerMemorySuggestThreshold = try c.decodeIfPresent(Double.self, forKey: .speakerMemorySuggestThreshold)
        speakerMemoryMargin = try c.decodeIfPresent(Double.self, forKey: .speakerMemoryMargin)
        speakerMemoryAutoMinRecordings = try c.decodeIfPresent(Int.self, forKey: .speakerMemoryAutoMinRecordings)
        speakerMemoryPendingDays = try c.decodeIfPresent(Int.self, forKey: .speakerMemoryPendingDays)
        summary = try c.decodeIfPresent(SummaryConfig.self, forKey: .summary)
        // Hand-written decoder: every new key is decoded here too (see `request_timeout_seconds`).
        summaryModel = try c.decodeIfPresent(SummaryModelChoice.self, forKey: .summaryModel)
        summaryNamesRecordings = try c.decodeIfPresent(SummaryNamingMode.self, forKey: .summaryNamesRecordings) ?? .on
        modelsPromptSeen = try c.decodeIfPresent(Int.self, forKey: .modelsPromptSeen) ?? 0
        acceptedSyncedRecordingsFolder = (try? c.decodeIfPresent(String.self, forKey: .acceptedSyncedRecordingsFolder)) ?? ""
    }
}

/// An array of strings read tolerantly: an element that is not a string is skipped, and a value that is not an array reads
/// as empty, so a hand-edited key can never make the whole config.json fail to decode (and fall back to defaults).
struct LossyStrings: Decodable {
    let values: [String]

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var out: [String] = []
        while !container.isAtEnd {
            if let value = try? container.decode(String.self) { out.append(value) } else { _ = try? container.decode(Discard.self) }
        }
        values = out
    }

    private struct Discard: Decodable {}
}
