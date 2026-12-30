import Foundation
import Testing
@testable import TranscriberCore

/// The thermal and Low Power policy inside the real `ChunkProcessor`: on a hot Mac or in Low Power Mode a recording's
/// chunks are transcribed one at a time, never skipped, never blocking the rotation that hands them over, and a chunk
/// that waits still counts in what a Stop's bounded wait is scaled by.
@MainActor
struct ThermalChunkProcessingTests {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ThermalChunkProcessingTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func processor(dir: URL, engine: any TranscriptionEngine, throttle: ProcessingThrottle) -> ChunkProcessor {
        ChunkProcessor(config: .default, outputDirectory: dir,
                       sessionState: SessionState(sessionId: "meeting", meetingStart: Date(timeIntervalSince1970: 0), engine: "fluidAudio",
                                                  chunkDurationMinutes: 10),
                       transcriber: engine, diarizer: FakeDiarizer(), throttle: throttle)
    }

    private func chunk(_ index: Int, in dir: URL) -> ChunkRotator.FinalizedChunk {
        ChunkRotator.FinalizedChunk(index: index, systemPath: dir.appendingPathComponent("meeting-\(index).wav").path,
                                    micPath: dir.appendingPathComponent("meeting-\(index)_mic.wav").path,
                                    startTime: Date(timeIntervalSince1970: Double(index) * 600))
    }

    /// Bounded `gates.arrival`: a chunk the throttle never admits fails the test instead of hanging the suite.
    private func arrived(_ name: String, at gates: Gates) async throws {
        let reached = ThermalArrivalFlag()
        Task { await gates.arrival(name); reached.set() }
        try await waitUntil { reached.value }
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<5_000 where !condition() { try await Task.sleep(for: .milliseconds(2)) }
        try #require(condition(), "the condition never held")
    }

    /// The one-at-a-time limit is per recording: a chunk an earlier recording still holds (its Stop timed out while
    /// it ran) never makes the next recording's chunks wait, in permanent Low Power Mode too.
    @Test func aChunkOfOneRecordingNeverWaitsForAnothersChunk() async throws {
        let first = try makeTempDir(), second = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }
        try RecoveryFixtures.writeFakeWav(at: first.appendingPathComponent("meeting-0.wav"), seconds: 1)
        try RecoveryFixtures.writeFakeWav(at: second.appendingPathComponent("call-0.wav"), seconds: 1)
        let gates = Gates()
        let throttle = ProcessingThrottle(conditions: DeviceConditions(lowPowerMode: true))
        let earlier = processor(dir: first, engine: GatedEngine(gates: gates), throttle: throttle)
        let later = processor(dir: second, engine: GatedEngine(gates: gates), throttle: throttle)

        earlier.processChunk(chunk(0, in: first))
        try await arrived("meeting-0", at: gates)   // held: its Stop has long given up on it
        later.processChunk(ChunkRotator.FinalizedChunk(index: 0, systemPath: second.appendingPathComponent("call-0.wav").path,
                                                       micPath: second.appendingPathComponent("call-0_mic.wav").path,
                                                       startTime: Date(timeIntervalSince1970: 0)))
        try await arrived("call-0", at: gates)
        #expect(throttle.snapshot.waiting[.recordingChunk, default: 0] == 0)
        await gates.open("call-0")
        await gates.open("meeting-0")
        await later.awaitAllProcessed()
        await earlier.awaitAllProcessed()
        #expect(await later.getSessionState().chunks.map(\.index) == [0])
    }

    /// Hot: the second chunk waits for the first, is announced as waiting, counts in the Stop's bound while it waits, and
    /// is transcribed once the first is done. The hand-over never blocks.
    @Test(arguments: [DeviceConditions(thermal: .serious), DeviceConditions(thermal: .critical), DeviceConditions(lowPowerMode: true)])
    func constrainedChunksRunOneAtATimeAndNoneIsSkipped(_ conditions: DeviceConditions) async throws {
        let dir = try makeTempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        try RecoveryFixtures.writeFakeWav(at: dir.appendingPathComponent("meeting-0.wav"), seconds: 1)
        try RecoveryFixtures.writeFakeWav(at: dir.appendingPathComponent("meeting-1.wav"), seconds: 1)
        let gates = Gates()
        let throttle = ProcessingThrottle(conditions: conditions)
        let processor = processor(dir: dir, engine: GatedEngine(gates: gates), throttle: throttle)

        processor.processChunk(chunk(0, in: dir))
        processor.processChunk(chunk(1, in: dir))
        // The rotation's hand-over returned at once: both are in the processor's books already.
        #expect(processor.unfinishedCount == 2)
        #expect(processor.oldestUnfinishedStart == Date(timeIntervalSince1970: 0))

        try await arrived("meeting-0", at: gates)
        try await waitUntil { throttle.snapshot.waiting[.recordingChunk] == 1 }
        #expect(throttle.snapshot.running[.recordingChunk] == 1, "one chunk at a time")
        #expect(ProcessingNotice.menuLine(throttle.snapshot) != nil, "a waiting chunk is said in the menu")
        // The waiting chunk still counts in what a Stop's bounded wait is scaled by.
        #expect(processor.unfinishedCount == 2)

        await gates.open("meeting-0")
        try await arrived("meeting-1", at: gates)
        await gates.open("meeting-1")
        await processor.awaitAllProcessed()
        let chunks = await processor.getSessionState().chunks
        #expect(chunks.map(\.index).sorted() == [0, 1], "no chunk is skipped")
        #expect(chunks.allSatisfy { !$0.segments.isEmpty }, "every chunk is transcribed")
        #expect(processor.unfinishedCount == 0)
        #expect(throttle.snapshot.running[.recordingChunk, default: 0] == 0)
        #expect(ProcessingNotice.menuLine(throttle.snapshot) == nil)
    }

    /// A cool Mac on mains power: both chunks are in recognition at once, as before.
    @Test func aCoolMacProcessesChunksSideBySide() async throws {
        let dir = try makeTempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        try RecoveryFixtures.writeFakeWav(at: dir.appendingPathComponent("meeting-0.wav"), seconds: 1)
        try RecoveryFixtures.writeFakeWav(at: dir.appendingPathComponent("meeting-1.wav"), seconds: 1)
        let gates = Gates()
        let throttle = ProcessingThrottle(conditions: DeviceConditions(thermal: .fair))
        let processor = processor(dir: dir, engine: GatedEngine(gates: gates), throttle: throttle)
        processor.processChunk(chunk(0, in: dir))
        processor.processChunk(chunk(1, in: dir))
        try await arrived("meeting-0", at: gates)
        try await arrived("meeting-1", at: gates)   // would never arrive if chunk 1 waited for chunk 0
        #expect(throttle.snapshot.running[.recordingChunk] == 2)
        await gates.open("meeting-0")
        await gates.open("meeting-1")
        await processor.awaitAllProcessed()
        #expect(await processor.getSessionState().chunks.count == 2)
    }

    /// The Mac cools while a chunk waits: it starts at once.
    @Test func coolingStartsTheWaitingChunk() async throws {
        let dir = try makeTempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        try RecoveryFixtures.writeFakeWav(at: dir.appendingPathComponent("meeting-0.wav"), seconds: 1)
        try RecoveryFixtures.writeFakeWav(at: dir.appendingPathComponent("meeting-1.wav"), seconds: 1)
        let gates = Gates()
        let throttle = ProcessingThrottle(conditions: DeviceConditions(thermal: .critical))
        let processor = processor(dir: dir, engine: GatedEngine(gates: gates), throttle: throttle)
        processor.processChunk(chunk(0, in: dir))
        processor.processChunk(chunk(1, in: dir))
        try await arrived("meeting-0", at: gates)
        try await waitUntil { throttle.snapshot.waiting[.recordingChunk] == 1 }
        throttle.update(.normal)
        try await arrived("meeting-1", at: gates)   // chunk 0 still in recognition
        await gates.open("meeting-0")
        await gates.open("meeting-1")
        await processor.awaitAllProcessed()
        #expect(await processor.getSessionState().chunks.count == 2)
    }

    /// The Stop's last chunk, hot: it waits its turn behind the one still running and is processed; `processLastChunk`
    /// returns only once it is.
    @Test func theLastChunkOfAStopIsProcessedWhenHot() async throws {
        let dir = try makeTempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        try RecoveryFixtures.writeFakeWav(at: dir.appendingPathComponent("meeting-0.wav"), seconds: 1)
        try RecoveryFixtures.writeFakeWav(at: dir.appendingPathComponent("meeting-1.wav"), seconds: 1)
        let gates = Gates()
        let throttle = ProcessingThrottle(conditions: DeviceConditions(thermal: .serious))
        let processor = processor(dir: dir, engine: GatedEngine(gates: gates), throttle: throttle)
        processor.processChunk(chunk(0, in: dir))
        try await arrived("meeting-0", at: gates)
        let last = Task { @MainActor in await processor.processLastChunk(chunk(1, in: dir)) }
        try await waitUntil { throttle.snapshot.waiting[.recordingChunk] == 1 }
        await gates.open("meeting-0")
        await gates.open("meeting-1")
        try await waitUntil { throttle.snapshot.waiting[.recordingChunk, default: 0] == 0 }
        await last.value
        #expect(await processor.getSessionState().chunks.map(\.index).contains(1))
    }
}

private final class ThermalArrivalFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    var value: Bool { lock.withLock { raised } }
    func set() { lock.withLock { raised = true } }
}
