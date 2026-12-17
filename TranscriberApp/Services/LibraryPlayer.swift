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
    /// Called when an item could not be played (damaged, or gone since the plan).
    var onFailed: (() -> Void)?
    private var player: AVQueuePlayer?
    private var endObserver: NSObjectProtocol?
    private var failureObservers: [NSObjectProtocol] = []
    private var statusObservations: [NSKeyValueObservation] = []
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
        for item in playerItems {
            failureObservers.append(NotificationCenter.default.addObserver(
                forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main) { [weak self, weak queue] _ in
                MainActor.assumeIsolated {
                    guard let queue else { return }
                    self?.failed(queue)
                }
            })
            statusObservations.append(item.observe(\.status) { [weak self, weak queue] item, _ in
                guard item.status == .failed else { return }
                Task { @MainActor in
                    guard let queue else { return }
                    self?.failed(queue)
                }
            })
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

    /// Stops at once — `pause()` only, synchronously: a recording's start calls this before the helper captures, and must
    /// not wait on AVFoundation. The queue's items are let go on a later main-actor turn.
    func stop() {
        if let queue = player {
            queue.pause()
            player = nil
            Task { @MainActor in queue.removeAllItems() }
        }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        failureObservers.forEach { NotificationCenter.default.removeObserver($0) }
        failureObservers = []
        statusObservations.forEach { $0.invalidate() }
        statusObservations = []
    }

    /// Only the playback still current fails: a stopped one says nothing.
    private func failed(_ queue: AVQueuePlayer) {
        guard player === queue else { return }
        Self.log.error("Library playback: an item failed")
        stop()
        onFailed?()
    }
}
