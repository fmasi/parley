import Foundation

/// Hint for engines about the audio source, enabling source-specific preprocessing.
public enum AudioSourceType: Sendable {
    /// System/app audio (e.g. Zoom, Teams output)
    case system
    /// Microphone input
    case microphone
}

/// Protocol for swappable transcription engines.
/// Implementations: FluidAudioEngine, SpeechAnalyzerEngine
public protocol TranscriptionEngine: Sendable {
    /// Human-readable engine name for logging and UI.
    var name: String { get }

    /// Transcribe an audio file, returning segments with timestamps and text.
    /// - Parameters:
    ///   - audioPath: URL to WAV/FLAC/MP3 audio file
    ///   - language: ISO language code (e.g. "en", "pt"). nil = auto-detect.
    ///   - audioSource: Hint about the audio source for engine-specific preprocessing.
    /// - Returns: Array of transcript segments, chronologically ordered.
    func transcribe(audioPath: URL, language: String?, audioSource: AudioSourceType) async throws -> [TranscriptSegment]

    /// Whether this engine is ready to transcribe — its model downloaded, installed — as a LOOK, never a download (L review
    /// 229): a salvage asks it before it transcribes, and one that is not ready keeps its session pending.
    func isReady() async -> Bool

    /// Why `isReady()` is false, in words for a row: "its speech model is not downloaded" unless the engine knows better.
    func notReadyReason() async -> String

    /// Prepare the engine (download models, compile CoreML, etc.)
    /// Call during setup, not during transcription timing — and only on an explicit user action: it may download.
    func prepare() async throws

    /// Let the loaded model go until the next `transcribe` reloads it from the local cache (FluidAudio offline, never a
    /// download). A release asked for during a `transcribe` waits for it (`ModelResidency`). An engine that holds no
    /// model of its own does nothing.
    func releaseModels(_ reason: ModelReleaseReason) async
}

extension TranscriptionEngine {
    public func notReadyReason() async -> String { "its speech model is not downloaded" }
    public func releaseModels(_ reason: ModelReleaseReason) async {}
}
