import Foundation

/// Where a transcript's audio is on its timeline (#152): the files it lists (`audio_paths`), each chunk's length as stamped
/// at archive time (`chunk_durations`, #204) and where each chunk starts on the meeting's clock (`chunk_offsets`).
public struct LibraryPlaybackTimeline: Equatable, Sendable {
    public let audioPaths: [String]
    public let cachedDurations: [Double]?
    public let chunkOffsets: [Double]?

    public init(metadata: [String: Any]?) {
        audioPaths = metadata?["audio_paths"] as? [String] ?? []
        cachedDurations = metadata?["chunk_durations"] as? [Double]
        chunkOffsets = metadata?["chunk_offsets"] as? [Double]
    }

    public var layout: AudioLayout {
        SpeakerSampleLocator.classify(audioPaths: audioPaths.map { URL(fileURLWithPath: $0, isDirectory: false) })
    }
}

/// What a click on a line's time can play.
public enum LibraryPlaybackPlan: Equatable, Sendable {
    case items([LibraryPlayback.Item])
    /// No audio on disk at that moment (a gap, a removed chunk, past the end). An old two-file recording is refused before
    /// a plan is made (`LibraryPlayback.decision(isIdle:audio:timeline:)`).
    case nothingHere
    /// The audio's folder did not answer in time.
    case notAnswering
}

/// Playing a meeting from one of its lines (#152, spec §4.5), decided here, played by the app's `LibraryPlayer`.
///
/// - Never while Parley records or transcribes: the system-audio tap excludes no process, so what Parley plays would land
///   in the recording. A recording that starts stops playback (`LibraryModel.setActivity`).
/// - Only audio on disk: the archive the line falls in (`ChunkLocator`, with the transcript's own chunk lengths and
///   offsets), from that moment, then on into the next chunks — both sides, as the archive holds them (L = mic,
///   R = system) — up to the first chunk that is not there or whose length is unknown.
public enum LibraryPlayback {

    public enum Decision: Equatable, Sendable {
        case allowed
        /// Why not: the Play button's hover.
        case disabled(String)
    }

    /// One file of a playback, from `from` seconds into it.
    public struct Item: Equatable, Sendable {
        public let url: URL
        public let from: TimeInterval

        public init(url: URL, from: TimeInterval) {
            self.url = url
            self.from = from
        }
    }

    public static func decision(isIdle: Bool, audio: RecordingAudioAvailability) -> Decision {
        decision(isIdle: isIdle, audio: audio, timeline: nil)
    }

    /// With the transcript's timeline: an old two-file recording (`legacyDualStream`) is said to be a format playback does
    /// not support — never that its audio is gone, when it is on disk.
    public static func decision(isIdle: Bool, audio: RecordingAudioAvailability, timeline: LibraryPlaybackTimeline?) -> Decision {
        guard isIdle else { return .disabled(LibraryWindowText.playOffWhileRecording) }
        if let timeline, case .legacyDualStream = timeline.layout {
            return .disabled(LibraryWindowText.playUnsupportedFormat)
        }
        switch audio.status {
        case .available, .removedByStorageLimit(all: false), .missing(all: false):
            return .allowed
        case .removedByStorageLimit(all: true), .missing(all: true), .notListed:
            return .disabled(LibraryWindowText.noAudio)
        }
    }

    /// The files to play from `start` (seconds into the meeting); nil when there is no audio on disk there. `durations`
    /// are the chunks' lengths (`durations(of:)`), `fileExists` the only other look at the disk.
    public static func plan(from start: TimeInterval, timeline: LibraryPlaybackTimeline, durations: [TimeInterval?],
                            fileExists: (String) -> Bool) -> [Item]? {
        guard case .chunkedArchives(let chunks) = timeline.layout, durations.count == chunks.count else { return nil }
        let start = start.isFinite ? max(0, start) : 0
        guard let hit = ChunkLocator.locate(start: start, end: start + 0.001, chunkDurations: durations,
                                            chunkOffsets: timeline.chunkOffsets),
              chunks.indices.contains(hit.index), fileExists(chunks[hit.index].path)
        else { return nil }
        var items = [Item(url: chunks[hit.index], from: hit.start)]
        // On into the next chunks, in timeline order: by offset when the transcript placed them, else as listed.
        let offsets = timeline.chunkOffsets.flatMap { $0.count == chunks.count && $0.allSatisfy(\.isFinite) ? $0 : nil }
        let order = offsets.map { offsets in chunks.indices.sorted { offsets[$0] < offsets[$1] } } ?? Array(chunks.indices)
        guard let position = order.firstIndex(of: hit.index) else { return items }
        for index in order.dropFirst(position + 1) {
            guard let duration = durations[index], duration > 0, fileExists(chunks[index].path) else { break }
            items.append(Item(url: chunks[index], from: 0))
        }
        return items
    }

    /// The chunks' lengths: the transcript's own when it has them for every chunk, else read from each file. Blocks on
    /// the files (`AVAudioFile`): off the main thread, through a bounded folder read.
    public static func durations(of timeline: LibraryPlaybackTimeline) -> [TimeInterval?] {
        SpeakerSampleLocator.durations(for: timeline.layout, cached: timeline.cachedDurations)
    }
}
