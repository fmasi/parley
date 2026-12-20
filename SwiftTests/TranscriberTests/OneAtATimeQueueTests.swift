import Foundation
import Testing
@testable import TranscriberCore

/// L review 90: a recovery pass that salvages several recordings opens their rename panels one at a time.
@MainActor
@Suite struct OneAtATimeQueueTests {
    @Test func itemsRunOneAtATimeInOrder() {
        var shown: [Int] = []
        var finish: [() -> Void] = []
        let queue = OneAtATimeQueue<Int> { item, done in shown.append(item); finish.append(done) }
        queue.enqueue(1); queue.enqueue(2); queue.enqueue(3)
        #expect(shown == [1], "one at a time")
        finish[0]()
        #expect(shown == [1, 2])
        finish[0]()   // a second `done` for the same item changes nothing
        #expect(shown == [1, 2])
        finish[1]()
        #expect(shown == [1, 2, 3])
        finish[2]()
        queue.enqueue(4)
        #expect(shown == [1, 2, 3, 4], "idle again: the next one runs at once")
    }

    /// Whether an item is running or waiting (#29 review): a pick made then is told it opens next.
    @Test func itSaysWhetherItIsBusy() {
        var finish: [() -> Void] = []
        let queue = OneAtATimeQueue<Int> { _, done in finish.append(done) }
        #expect(!queue.isBusy)
        queue.enqueue(1); queue.enqueue(2)
        #expect(queue.isBusy)
        finish[0]()
        #expect(queue.isBusy, "the second item is running")
        finish[1]()
        #expect(!queue.isBusy)
    }

    /// The Meetings window's Summarize is refused for a transcript a rename panel shows, prepares or will show (its
    /// auto-summary runs when that panel closes): the running item and the waiting ones are asked, a finished one not.
    @Test func itSaysWhetherAnItemIsRunningOrWaiting() {
        var finish: [() -> Void] = []
        let queue = OneAtATimeQueue<Int> { _, done in finish.append(done) }
        #expect(!queue.contains { $0 == 1 })
        queue.enqueue(1); queue.enqueue(2)
        #expect(queue.contains { $0 == 1 }, "running")
        #expect(queue.contains { $0 == 2 }, "waiting")
        finish[0]()
        #expect(!queue.contains { $0 == 1 }, "done")
        #expect(queue.contains { $0 == 2 })
        finish[1]()
        #expect(!queue.contains { $0 == 2 })
    }

    @Test func anItemThatEndsAtOnceIsNotHeld() {
        let queue = OneAtATimeQueue<Int> { _, done in done() }
        queue.enqueue(1)
        #expect(!queue.contains { $0 == 1 })
    }
}
