import Foundation

// Speaker memory (#68, docs/specs/speaker-memory.md): the value types shared by the store, the
// matcher and, later, the extractor and the recogniser.
//
// Privacy (spec §4.7): a voice print is biometric data. It exists only in the encrypted store
// (`VoiceprintStore`) and in process memory: never in a transcript, `session.json`, a `.diag` file,
// a log line, a notification, a fixture or a test snapshot. No type here is ever logged.

/// One speaker row of a transcript: the channel and the label the pipeline (or a re-detect) gave it.
/// The new speaker-memory code names rows with this, never by parsing a label's prefix (#161).
public struct SpeakerRow: Hashable, Sendable, Codable {
    /// The segment `source` of the row's lines: `localTrack` (the mic) or `remoteTrack` (system audio).
    public let track: String
    public let label: String

    public init(track: String, label: String) {
        self.track = track
        self.label = label
    }

    public static let localTrack = "local"
    public static let remoteTrack = "remote"

    public var isLocal: Bool { track == Self.localTrack }
    public var isRemote: Bool { track == Self.remoteTrack }
}

/// Which model made a print, and how. Prints are compared only with prints of the same identity: a
/// changed diarizer revision, embedding files or extraction recipe makes old prints inert (spec §4.2).
/// Compute units (GPU / Neural Engine) are deliberately not part of it (spec §4.1).
public struct VoiceprintModelIdentity: Codable, Hashable, Sendable {
    /// e.g. `"fluidaudio-offline-diarizer"`.
    public let provider: String
    /// The pinned diarizer revision.
    public let revision: String
    /// SHA-256 over the embedding model's files.
    public let digest: String
    /// Length of every vector this model makes (256 for WeSpeaker).
    public let dimension: Int
    /// The extractor's recipe version: bumped when span choice or pooling changes.
    public let recipe: Int

    public init(provider: String, revision: String, digest: String, dimension: Int, recipe: Int) {
        self.provider = provider
        self.revision = revision
        self.digest = digest
        self.dimension = dimension
        self.recipe = recipe
    }
}

/// One stored print: the pooled, L2-normalised vector of one person's speech in one recording.
public struct Voiceprint: Codable, Equatable, Sendable {
    /// The recording's reference (`speaker_recognition.ref`): a random UUID, so it survives a rename.
    public let source: UUID
    public let track: String
    /// Seconds of clean speech the print was pooled from.
    public let seconds: Double
    /// Mean cosine of the print's span vectors to the print (spec §4.3).
    public let consistency: Double
    public let added: Date
    public let model: VoiceprintModelIdentity
    public let vector: [Float]
    /// The speaker row the print was made from, as the transcript called it then (a pipeline label):
    /// with `track`, what lets an unnamed print be found again, and a named one be given back when a
    /// later Save takes the name away. nil on a print stored before rows were kept.
    public let label: String?

    public init(
        source: UUID, track: String, seconds: Double, consistency: Double, added: Date,
        model: VoiceprintModelIdentity, vector: [Float], label: String? = nil
    ) {
        self.label = label
        self.source = source
        self.track = track
        self.seconds = seconds
        self.consistency = consistency
        self.added = added
        self.model = model
        self.vector = vector
    }

    enum CodingKeys: String, CodingKey {
        case source, track, seconds, consistency, added, model, vector, label
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        source = try c.decode(UUID.self, forKey: .source)
        track = try c.decode(String.self, forKey: .track)
        seconds = try c.decode(Double.self, forKey: .seconds)
        consistency = try c.decode(Double.self, forKey: .consistency)
        added = try c.decode(Date.self, forKey: .added)
        model = try c.decode(VoiceprintModelIdentity.self, forKey: .model)
        let encoded = try c.decode(String.self, forKey: .vector)
        guard let vector = Self.decodeVector(encoded) else {
            throw DecodingError.dataCorruptedError(
                forKey: .vector, in: c, debugDescription: "not base64 Float32 little-endian"
            )
        }
        self.vector = vector
        label = try c.decodeIfPresent(String.self, forKey: .label)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(source, forKey: .source)
        try c.encode(track, forKey: .track)
        try c.encode(seconds, forKey: .seconds)
        try c.encode(consistency, forKey: .consistency)
        try c.encode(added, forKey: .added)
        try c.encode(model, forKey: .model)
        try c.encode(Self.encodeVector(vector), forKey: .vector)
        try c.encodeIfPresent(label, forKey: .label)
    }

    /// A print as the store keeps it, with the row it was made from.
    init(_ print: CandidatePrint, of source: UUID, added: Date) {
        self.init(source: source, track: print.row.track, seconds: print.seconds, consistency: print.consistency,
                  added: added, model: print.model, vector: print.vector, label: print.row.label)
    }

    /// The print as it left the pipeline; nil for one stored without its row.
    var candidate: CandidatePrint? {
        label.map {
            CandidatePrint(row: SpeakerRow(track: track, label: $0), vector: vector, seconds: seconds, consistency: consistency, model: model)
        }
    }

    /// The same print, kept from `date`: an unnamed print's days start again when a Save gives it back.
    func readded(_ date: Date) -> Voiceprint {
        Voiceprint(source: source, track: track, seconds: seconds, consistency: consistency, added: date,
                   model: model, vector: vector, label: label)
    }

    /// Base64 of the vector as Float32 little-endian: compact, and exact (no decimal round trip).
    static func encodeVector(_ vector: [Float]) -> String {
        var bytes = Data(capacity: vector.count * 4)
        for value in vector {
            withUnsafeBytes(of: value.bitPattern.littleEndian) { bytes.append(contentsOf: $0) }
        }
        return bytes.base64EncodedString()
    }

    static func decodeVector(_ encoded: String) -> [Float]? {
        guard let bytes = Data(base64Encoded: encoded), bytes.count % 4 == 0 else { return nil }
        var vector: [Float] = []
        vector.reserveCapacity(bytes.count / 4)
        var index = bytes.startIndex
        while index < bytes.endIndex {
            var bits: UInt32 = 0
            for shift in 0..<4 {
                bits |= UInt32(bytes[index + shift]) << (8 * UInt32(shift))
            }
            vector.append(Float(bitPattern: bits))
            index += 4
        }
        return vector
    }
}

/// One user decision about a person in one recording, kept so a re-Save of that recording replaces
/// it instead of counting twice (spec §2.3: "each Save replaces R's contribution").
public struct VoiceprintEvent: Codable, Equatable, Sendable {
    /// The recording's reference.
    public let source: UUID
    /// When the recording was made: what "last heard" shows.
    public let recorded: Date
    /// When the user saved the decision: what orders a confirmation against a rejection.
    public let saved: Date

    public init(source: UUID, recorded: Date, saved: Date) {
        self.source = source
        self.recorded = recorded
        self.saved = saved
    }
}

/// A person the user named. Counters are derived from the events, so replacing one recording's
/// contribution can never leave a count that a Save no longer supports.
public struct Person: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public var name: String
    /// The user ("This is me"): matched only on the mic channel. At most one person is me.
    public var isMe: Bool
    public let created: Date
    /// The recordings in which the user saved this name for a row (one per recording).
    public var confirmations: [VoiceprintEvent]
    /// The recordings in which the user changed a proposed row away from this person.
    public var rejections: [VoiceprintEvent]
    public var prints: [Voiceprint]

    public init(
        id: UUID, name: String, isMe: Bool, created: Date,
        confirmations: [VoiceprintEvent] = [], rejections: [VoiceprintEvent] = [], prints: [Voiceprint] = []
    ) {
        self.id = id
        self.name = name
        self.isMe = isMe
        self.created = created
        self.confirmations = confirmations
        self.rejections = rejections
        self.prints = prints
    }

    enum CodingKeys: String, CodingKey {
        case id, name, created, confirmations, rejections, prints
        case isMe = "is_me"
    }

    /// Recordings learned from (Settings' count).
    public var recordings: Int { confirmations.count }

    /// The date of the latest recording that confirmed this person (Settings' "last heard").
    public var lastHeard: Date? { confirmations.map(\.recorded).max() }

    /// Suggest-only: the latest rejection was saved no earlier than the latest confirmation
    /// (spec §2.3, "suggest-only until the next confirmation"). A tie holds: the safe side.
    public var isOnHold: Bool {
        guard let rejected = rejections.map(\.saved).max() else { return false }
        guard let confirmed = confirmations.map(\.saved).max() else { return true }
        return rejected >= confirmed
    }
}

/// A print computed from one row of the transcript being checked. Never stored unless the user
/// saves a name for the row; otherwise compared and dropped (spec §3, "Storage").
public struct CandidatePrint: Equatable, Sendable {
    public let row: SpeakerRow
    public let vector: [Float]
    public let seconds: Double
    public let consistency: Double
    public let model: VoiceprintModelIdentity

    public init(row: SpeakerRow, vector: [Float], seconds: Double, consistency: Double, model: VoiceprintModelIdentity) {
        self.row = row
        self.vector = vector
        self.seconds = seconds
        self.consistency = consistency
        self.model = model
    }
}

/// What makes speaker vectors (FluidAudio's diarizer conforms in a later PR, spec §4.1).
public protocol SpeakerEmbedding: Sendable {
    func embeddingIdentity() async throws -> VoiceprintModelIdentity
    /// One vector per span of `audio` (16 kHz mono). Load-only: FluidAudio stays offline (#351).
    func embed(audio: [Float], spans: [Range<TimeInterval>]) async throws -> [[Float]]
}

/// Vector arithmetic for prints. Every function refuses (nil) an empty, non-finite or zero vector:
/// a print that is not a direction says nothing about a voice.
public enum VoiceprintMath {

    /// `vector` scaled to unit length, or nil when it has no direction.
    public static func normalised(_ vector: [Float]) -> [Float]? {
        // An empty vector has norm 0; a NaN or infinite element makes the norm non-finite.
        let norm = vector.reduce(Float(0)) { $0 + $1 * $1 }.squareRoot()
        guard norm > 0, norm.isFinite else { return nil }
        return vector.map { $0 / norm }
    }

    /// The direction of the mean of the unit vectors: the "mean of the person's L2-normalised
    /// prints" the matcher scores against (spec §3). nil when nothing usable is left.
    public static func centroid(_ vectors: [[Float]]) -> [Float]? {
        let units = vectors.compactMap(normalised)
        guard let dimension = units.first?.count, units.allSatisfy({ $0.count == dimension }) else { return nil }
        var sum = [Float](repeating: 0, count: dimension)
        for unit in units {
            for i in 0..<dimension { sum[i] += unit[i] }
        }
        return normalised(sum)
    }

    /// Cosine of two vectors of equal length, or nil when either has no direction.
    public static func cosine(_ a: [Float], _ b: [Float]) -> Double? {
        guard a.count == b.count, let ua = normalised(a), let ub = normalised(b) else { return nil }
        var dot: Float = 0
        for i in 0..<ua.count { dot += ua[i] * ub[i] }
        return Double(dot)
    }
}
