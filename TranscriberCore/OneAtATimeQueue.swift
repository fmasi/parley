import Foundation

/// Runs items one at a time, in order: the next starts when the previous says it is `done` (L review 90 — one
/// rename panel at a time when a recovery pass salvages several recordings). A second `done` for the same item
/// is ignored.
@MainActor
public final class OneAtATimeQueue<Item> {
    private var waiting: [Item] = []
    private var running = false
    /// The item running now, until it says it is `done`.
    private var current: Item?
    private let run: @MainActor (Item, _ done: @escaping @MainActor () -> Void) -> Void

    public init(run: @escaping @MainActor (Item, _ done: @escaping @MainActor () -> Void) -> Void) {
        self.run = run
    }

    /// Whether an item is running or waiting: a new one would not run at once.
    public var isBusy: Bool { running || !waiting.isEmpty }

    /// Whether the item running now, or one waiting, matches: the Meetings window's Summarize is refused for a transcript
    /// a rename panel shows, prepares or will show (its auto-summary runs when that panel closes).
    public func contains(where matches: (Item) -> Bool) -> Bool {
        current.map(matches) == true || waiting.contains(where: matches)
    }

    public func enqueue(_ item: Item) {
        waiting.append(item)
        runNext()
    }

    private func runNext() {
        guard !running, !waiting.isEmpty else { return }
        running = true
        var finished = false
        let item = waiting.removeFirst()
        current = item
        run(item) { [weak self] in
            guard !finished else { return }
            finished = true
            self?.current = nil
            self?.running = false
            self?.runNext()
        }
    }
}
