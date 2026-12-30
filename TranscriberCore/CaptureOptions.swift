import Foundation

/// What the app tells the helper before `startCapture` (§5, §10). JSON over `configureCapture`.
/// Every field has a default so an older helper (or a failed configure) records exactly as today.
public struct CaptureOptions: Codable, Equatable, Sendable {
    /// `kAudioAggregateDeviceTapAutoStartKey`. `true` = the shipped behaviour (gotcha #78); the
    /// default flips to `false` only if measurement M-B passes.
    public var tapAutoStart: Bool
    /// Seconds of exact-zero remote audio after which the helper says "can't confirm". `nil` = off,
    /// and it stays off unless the exact-zero census (M-A) shows no call app renders zeros when muted.
    public var remoteExactZeroSoftAlarmSeconds: Int?
    /// DIAGNOSTIC ONLY (device item D-04): the helper drops every tap buffer BEFORE stamping the
    /// heartbeat, reproducing Incident B's "expected but never delivered" deterministically.
    public var debugDropTapFrames: Bool
    /// DIAGNOSTIC ONLY (#247): the WAV writers skip their periodic `fsync` (the header is still
    /// rewritten), for the A/B that tells whether that `fsync` is what stalls the IO callback.
    public var debugSkipWavSync: Bool
    /// The inputs the user chose by hand, newest first (`Config.recentMicrophoneDeviceIds`). When the mic
    /// must follow away from a removed input while the lid is closed, the helper lands on one of these
    /// rather than on the built-in mic, which delivers silence then (#315). Optional on the wire: a payload
    /// without it is still understood, with no choices.
    public var userMicrophoneChoices: [String]
    /// Which streams this start opens (no surprise prompts): a stream whose permission is not granted is left out,
    /// so macOS cannot prompt, and raises its alarm (`CaptureStreamPlan`). Required on the wire: a payload without
    /// it is not understood (`decodeStrict`), never read as "open both".
    public var streams: CaptureStreamPlan

    public init(tapAutoStart: Bool = true, remoteExactZeroSoftAlarmSeconds: Int? = nil, debugDropTapFrames: Bool = false,
                debugSkipWavSync: Bool = false, userMicrophoneChoices: [String] = [], streams: CaptureStreamPlan = .openAll) {
        self.tapAutoStart = tapAutoStart
        self.remoteExactZeroSoftAlarmSeconds = remoteExactZeroSoftAlarmSeconds
        self.debugDropTapFrames = debugDropTapFrames
        self.debugSkipWavSync = debugSkipWavSync
        self.userMicrophoneChoices = userMicrophoneChoices
        self.streams = streams
    }

    public init(config: Config, streams: CaptureStreamPlan = .openAll) {
        self.init(tapAutoStart: config.tapAutoStart ?? true,
                  remoteExactZeroSoftAlarmSeconds: config.remoteExactZeroSoftAlarmSeconds,
                  debugDropTapFrames: config.debugDropTapFrames ?? false,
                  debugSkipWavSync: config.debugSkipWavSync ?? false,
                  userMicrophoneChoices: config.recentMicrophoneDeviceIds ?? [],
                  streams: streams)
    }

    private enum CodingKeys: String, CodingKey {
        case tapAutoStart, remoteExactZeroSoftAlarmSeconds, debugDropTapFrames, debugSkipWavSync, userMicrophoneChoices, streams
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tapAutoStart = try c.decode(Bool.self, forKey: .tapAutoStart)
        remoteExactZeroSoftAlarmSeconds = try c.decodeIfPresent(Int.self, forKey: .remoteExactZeroSoftAlarmSeconds)
        debugDropTapFrames = try c.decode(Bool.self, forKey: .debugDropTapFrames)
        debugSkipWavSync = try c.decode(Bool.self, forKey: .debugSkipWavSync)
        userMicrophoneChoices = try c.decodeIfPresent([String].self, forKey: .userMicrophoneChoices) ?? []
        streams = try c.decode(CaptureStreamPlan.self, forKey: .streams)
    }

    public func encoded() -> Data { (try? JSONEncoder().encode(self)) ?? Data() }

    /// `nil` unless `data` is a complete `CaptureOptions`. The helper's `configureCapture` uses this
    /// so it can reply "not understood" instead of silently recording with defaults.
    public static func decodeStrict(_ data: Data) -> CaptureOptions? {
        try? JSONDecoder().decode(CaptureOptions.self, from: data)
    }

    public static func decode(_ data: Data?) -> CaptureOptions {
        data.flatMap(decodeStrict) ?? CaptureOptions()
    }
}
