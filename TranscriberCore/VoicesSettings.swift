import Foundation
import Observation
import os

/// What Settings → Voices asks of the voice-print store (#68, spec §2.4). `VoiceprintStore`
/// conforms; tests use a fake that can hang, so the bound is tested.
public protocol VoicesStoreAccess: Sendable {
    func status() async -> VoiceprintStoreStatus
    func people() async throws -> [Person]
    func rename(_ id: UUID, to newName: String) async throws
    func forget(_ id: UUID) async throws
    func forgetEveryone() async throws
}

extension VoiceprintStore: VoicesStoreAccess {}

/// One saved person as Settings lists them. No print, no vector: names and counts only.
public struct VoicesRow: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let isMe: Bool
    public let recordings: Int
    public let lastHeard: Date?
    /// Has a print of the current voice model (or the model is not known): false means "name once more".
    public let current: Bool

    public init(_ person: Person, currentModel: VoiceprintModelIdentity?) {
        id = person.id
        name = person.name
        isMe = person.isMe
        recordings = person.recordings
        lastHeard = person.lastHeard
        current = currentModel.map { model in person.prints.contains { $0.model == model } } ?? true
    }
}

/// Settings → Voices: the list, its status lines, Rename (a merge after a confirm), Forget, Forget
/// everyone, and the back-fill's start, stop and counts. Main actor, tested with fakes.
///
/// Every store call runs on the store's actor, never the main thread; every read is bounded
/// (`readSeconds`): a store that does not answer is said, never waited on. A change (rename, forget)
/// is the user's: it is never cancelled, and the list is read again once it is done. Forget acts at
/// once, without the tab's Save (spec §2.4). Rule C (AGENTS.md): this and the launch sweep are the
/// only openers of the store while `speaker_memory` is off.
@MainActor
@Observable
public final class VoicesSettingsModel {

    public nonisolated static let readSeconds: Double = 10

    public enum ListState: String, Equatable, Sendable {
        case loading
        case ready
        case unreadable
        case notAnswering = "not_answering"
    }

    public enum BackfillState: Equatable, Sendable {
        case idle
        case running(looked: Int, found: Int)
        case finished(SpeakerMemoryBackfill.Outcome)
    }

    /// What a rename asks of the user first.
    public enum RenameStep: Equatable, Sendable {
        case done
        case invalidName
        /// The name is another saved person's: confirm the merge, then `rename(_:to:confirmed:)`.
        case confirmMerge(SpeakerMemoryNotice.Confirmation)
        case failed
    }

    public private(set) var state: ListState = .loading
    public private(set) var rows: [VoicesRow] = []
    public private(set) var backfill: BackfillState = .idle
    /// A change that failed, said once under the list.
    public private(set) var changeError: String?

    private let store: any VoicesStoreAccess
    private let readSeconds: Double
    private var currentModel: VoiceprintModelIdentity?
    private var backfillTask: Task<Void, Never>?

    public init(store: any VoicesStoreAccess, readSeconds: Double = VoicesSettingsModel.readSeconds) {
        self.store = store
        self.readSeconds = readSeconds
    }

    /// The status lines that apply, in order (spec §2.4).
    public var statusLines: [String] {
        var lines: [String] = []
        if state == .unreadable { lines.append(SpeakerMemoryNotice.unreadable) }
        if state == .notAnswering { lines.append(SpeakerMemoryNotice.notAnswering) }
        if rows.contains(where: { !$0.current }) { lines.append(SpeakerMemoryNotice.modelChanged) }
        if rows.count >= SpeakerMemoryPolicy.maxPeople { lines.append(SpeakerMemoryNotice.full) }
        return lines
    }

    /// Read the list again. `currentModel`: the voice model now, when known (a person with no print of
    /// it needs naming once more); nil keeps the one given before.
    public func load(currentModel: VoiceprintModelIdentity? = nil) async {
        if let currentModel { self.currentModel = currentModel }
        let store = self.store
        do {
            let read = try await withDeadline(seconds: readSeconds, label: "voices: list") { () -> Result<[Person], VoiceprintStoreFault> in
                if case .unreadable(let fault) = await store.status() { return .failure(fault) }
                return .success(try await store.people())
            }
            switch read {
            case .success(let people):
                rows = people.map { VoicesRow($0, currentModel: self.currentModel) }
                    .sorted { ($0.isMe ? 0 : 1, $0.name.lowercased()) < ($1.isMe ? 0 : 1, $1.name.lowercased()) }
                state = .ready
            case .failure:
                rows = []
                state = .unreadable
            }
        } catch is DeadlineError {
            state = .notAnswering
        } catch {
            rows = []
            state = .unreadable
        }
        Logger.config.info("Voices: \(self.rows.count, privacy: .public) saved, \(self.state.rawValue, privacy: .public)")
    }

    /// Rename a person. Onto another saved person's name: asks for the merge first.
    public func rename(_ id: UUID, to newName: String, confirmed: Bool = false) async -> RenameStep {
        changeError = nil
        guard let name = VoiceprintStore.validName(newName) else { return .invalidName }
        // The merge is decided on the list as it is now, not as it was when the sheet opened.
        await load()
        guard let row = rows.first(where: { $0.id == id }) else { return .failed }
        if !confirmed, let target = rows.first(where: { $0.id != id && VoiceprintStore.nameKey($0.name) == VoiceprintStore.nameKey(name) }) {
            return .confirmMerge(SpeakerMemoryNotice.mergeConfirmation(from: row.name, into: target.name))
        }
        // The back-fill files people by name: a rename beside it would be undone by its next save. Stopped
        // only once the rename is going ahead (a merge question asked first leaves it running).
        await stopBackfill()
        let done = await change { try await $0.rename(id, to: name) }
        return done ? .done : .failed
    }

    /// Forget one person, at once.
    public func forget(_ id: UUID) async {
        changeError = nil
        // A back-fill still running would save the person again from the next recording that names them.
        await stopBackfill()
        _ = await change { try await $0.forget(id) }
    }

    /// Forget everyone (after the view's confirm): the file, then its key.
    public func forgetEveryone() async {
        changeError = nil
        await stopBackfill()
        _ = await change { try await $0.forgetEveryone() }
    }

    /// The user's change: awaited on the store's actor, never cancelled; then the list again.
    private func change(_ body: @escaping @Sendable (any VoicesStoreAccess) async throws -> Void) async -> Bool {
        let store = self.store
        let ok = await Task.detached { () -> Bool in
            do { try await body(store); return true } catch { return false }
        }.value
        if !ok { changeError = SpeakerMemoryNotice.changeFailed }
        await load()
        return ok
    }

    // MARK: - The back-fill

    public var backfillLine: String? {
        switch backfill {
        case .idle: return nil
        case .running(let looked, let found): return SpeakerMemoryNotice.backfillRunning(looked: looked, found: found)
        case .finished(let outcome): return SpeakerMemoryNotice.backfillOutcome(outcome)
        }
    }

    public var isBackfilling: Bool {
        if case .running = backfill { return true }
        return false
    }

    /// Start the back-fill (`run` is `SpeakerMemoryBackfill.run` with the app's store, embedder and
    /// idle gate). One at a time; the list is read again when it ends.
    public func startBackfill(
        models: SpeakerModelsInUse = .renameDialog,
        _ run: @escaping @Sendable (_ onProgress: @escaping @Sendable (SpeakerMemoryBackfill.Progress) -> Void) async -> SpeakerMemoryBackfill.Outcome
    ) {
        guard !isBackfilling else { return }
        backfillRefusal = nil
        guard !models.isInUse else {
            backfillRefusal = SpeakerMemoryNotice.backfillDialogOpen
            return
        }
        backfill = .running(looked: 0, found: 0)
        let sink = Self.progressSink(for: self)
        backfillTask = Task { [weak self] in
            // Awaited in this task, not a detached one: `cancelBackfill` reaches the run's checks. The run
            // is nonisolated, so it works off the main actor.
            let outcome = await run(sink)
            guard let self else { return }
            self.backfill = .finished(outcome)
            await self.load()
        }
    }

    private static func progressSink(for model: VoicesSettingsModel) -> @Sendable (SpeakerMemoryBackfill.Progress) -> Void {
        { [weak model] progress in
            Task { @MainActor in
                guard let model, model.isBackfilling else { return }
                model.backfill = .running(looked: progress.looked, found: progress.found)
            }
        }
    }

    /// Stop it: the run sees the cancel before the next recording or row.
    public func cancelBackfill() {
        backfillTask?.cancel()
    }

    /// Stop it and wait until it has ended (its last save written or abandoned), so a change made next
    /// is the last word.
    func stopBackfill() async {
        guard let task = backfillTask, isBackfilling else { return }
        task.cancel()
        await task.value
    }

    /// Why Learn from Earlier Recordings did not start; nil when it did or was not asked.
    public private(set) var backfillRefusal: String?
}
