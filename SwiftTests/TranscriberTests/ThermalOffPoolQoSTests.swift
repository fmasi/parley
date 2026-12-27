import Foundation
import Testing
@testable import TranscriberCore

/// The QoS the thermal and Low Power policy sets on Parley's own off-pool work outside a recording's chunks: a file's
/// echo cancellation (`TranscriptionRunner.run`) and a re-detect's (`TranscriptRediarizer`). On a cool Mac they run where
/// they always did; hot or in Low Power Mode at utility at most. The throttle is handed in, never `.shared`, so the
/// constrained path is what is tested.
@MainActor @Suite(.serialized) struct ThermalOffPoolQoSTests {

    /// Copies the mic to the output and remembers the QoS of the thread it ran on.
    final class QoSRecordingCanceller: MicEchoCancelling, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [DispatchQoS.QoSClass] = []
        var qos: [DispatchQoS.QoSClass] { lock.withLock { seen } }

        func cancelEcho(micURL: URL, systemURL: URL, outputURL: URL) throws -> MicEchoCancelRecord {
            let here = DispatchQoS.QoSClass(rawValue: qos_class_self()) ?? .unspecified
            lock.withLock { seen.append(here) }
            let mic = try AudioDecode.mono16kHzFloat(contentsOf: micURL)
            try LocalVQEMicEchoCanceller.writeWAV(mic, to: outputURL, sampleRate: 16_000)
            return MicEchoCancelRecord(engine: "qos", modelSHA256: "", framesReverted: 0, seconds: Double(mic.count) / 16_000)
        }
    }

    private func fileRun(_ conditions: DeviceConditions, configured: String = "userInitiated") async throws -> [DispatchQoS.QoSClass] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ThermalOffPoolQoS-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let sys = dir.appendingPathComponent("m.wav"), mic = dir.appendingPathComponent("m_mic.wav")
        try RecoveryFixtures.writeFakeWav(at: sys, seconds: 1)
        try RecoveryFixtures.writeFakeWav(at: mic, seconds: 1)
        let canceller = QoSRecordingCanceller()
        let runner = TranscriptionRunner()
        runner.throttle = ProcessingThrottle(conditions: conditions)
        runner.engineFactoryForTesting = { _ in (FakeEngine(), FakeDiarizer()) }
        var config = Config.default
        config.chunkProcessingQos = configured
        _ = try await runner.run(systemAudio: sys, micAudio: mic, outputDirectory: dir, config: config, micEchoCancel: .on(canceller))
        return canceller.qos
    }

    @Test func aFilesEchoCancellationRunsAtTheConfiguredQoSOnACoolMac() async throws {
        #expect(try await fileRun(.normal) == [.userInitiated])
    }

    @Test(arguments: [DeviceConditions(thermal: .serious), DeviceConditions(lowPowerMode: true)])
    func aFilesEchoCancellationIsCappedAtUtilityWhenConstrained(_ conditions: DeviceConditions) async throws {
        #expect(try await fileRun(conditions) == [.utility])
        #expect(try await fileRun(conditions, configured: "background") == [.background], "a configured background QoS is kept")
    }

    private func redetect(_ conditions: DeviceConditions) async throws -> [DispatchQoS.QoSClass] {
        let dir = try RedetectStreamedDecodeTests.scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let (t, _) = try await RedetectStreamedDecodeTests.makeRecording(RedetectStreamedDecodeTests.twoChunks(), cancelled: true, in: dir)
        let canceller = QoSRecordingCanceller()
        _ = try await TranscriptRediarizer.rediarize(transcript: t, source: "local", speakerCount: 1,
                                                     diarizer: RedetectStreamedDecodeTests.RecordingDiarizer(),
                                                     scratchDirectory: dir, echoCanceller: canceller,
                                                     throttle: ProcessingThrottle(conditions: conditions))
        return canceller.qos
    }

    @Test func aReDetectsEchoCancellationRunsUserInitiatedOnACoolMac() async throws {
        #expect(try await redetect(.normal) == [.userInitiated, .userInitiated])
    }

    @Test(arguments: [DeviceConditions(thermal: .critical), DeviceConditions(lowPowerMode: true)])
    func aReDetectsEchoCancellationIsCappedAtUtilityWhenConstrained(_ conditions: DeviceConditions) async throws {
        #expect(try await redetect(conditions) == [.utility, .utility])
    }
}
