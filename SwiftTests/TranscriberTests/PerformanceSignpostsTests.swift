import Testing
@testable import TranscriberCore

/// The signpost intervals around the expensive stages (docs/profiling.md) are transparent: the body's value and its
/// error come through unchanged, traced or not.
@Suite struct PerformanceSignpostsTests {
    struct Boom: Error {}

    @Test func anIntervalReturnsItsBodysValue() async throws {
        let sync = PerformanceSignposts.interval(PerformanceSignposts.Stage.archive) { 42 }
        #expect(sync == 42)
        let counted = PerformanceSignposts.interval(PerformanceSignposts.Stage.chunk, count: 3) { "chunk" }
        #expect(counted == "chunk")
        let async = await PerformanceSignposts.interval(PerformanceSignposts.Stage.transcribe, count: 7) { () async -> Int in
            await Task.yield()
            return 7
        }
        #expect(async == 7)
    }

    @Test func anIntervalRethrowsItsBodysError() async {
        #expect(throws: Boom.self) { try PerformanceSignposts.interval(PerformanceSignposts.Stage.vad) { throw Boom() } }
        await #expect(throws: Boom.self) {
            try await PerformanceSignposts.interval(PerformanceSignposts.Stage.diarize) { () async throws -> Int in throw Boom() }
        }
    }

    @Test func theSignposterIsTheParleyPerformanceCategory() {
        // Instruments' os_signpost filter and docs/profiling.md name these.
        _ = PerformanceSignposts.signposter.makeSignpostID()
        #expect(String(describing: PerformanceSignposts.Stage.libraryPass) == "library-pass")
    }
}
