import AVFoundation
import Foundation
import TranscriberCore
import os

/// Plays a meeting's archives for the Meetings window (#152): the plan `LibraryPlayback.plan` made, in order — the chunk
/// the line falls in from its offset, then the next ones from their start — both sides as the archive holds them. What
/// may play and when is decided in Core (`LibraryModel.play`, `LibraryPlayback.decision`); this only plays. The model
/// stops it the moment a recording starts.
@MainActor
final class LibraryPlayer: LibraryAudioPlaying {
    /// Called when the last item has played to its end.
    var onEnded: (() -> Void)?
    private var player: AVQueuePlayer?
    private var endObserver: NSObjectProtocol?
    private static let log = Logger(subsystem: "eu.fmasi.parley", category: "library")

    func play(_ items: [LibraryPlayback.Item]) {
        stop()
        guard let first = items.first else { return }
        let playerItems = items.map { AVPlayerItem(url: $0.url) }
        let queue = AVQueuePlayer(items: playerItems)
        player = queue
        if let last = playerItems.last {
            endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: last,
                                                                 queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.stop()
                    self?.onEnded?()
                }
            }
        }
        // Seek the first item before playing: never a moment of the chunk's start before the line.
        queue.seek(to: CMTime(seconds: first.from, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak queue] finished in
            guard finished else { return }
            // Only the playback still current: a stop (a recording started) during the seek is never undone.
            Task { @MainActor in
                guard let self, let queue, self.player === queue else { return }
                queue.play()
            }
        }
        Self.log.info("Library playback: \(items.count, privacy: .public) file(s)")
    }

    func stop() {
        player?.pause()
        player?.removeAllItems()
        player = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
    }
}
