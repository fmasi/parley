import SwiftUI
import TranscriberCore

/// Settings → Transcription → Voices (#68, spec §2.4): the opt-in toggle (applied by the tab's Save), the people saved,
/// Rename… (a merge after a confirm), Forget and Forget Everyone… (at once, without the Save), the status lines, and the
/// back-fill. Thin: the list, its lines and every decision are `VoicesSettingsModel`'s and `SpeakerMemoryNotice`'s.
/// Rule C (AGENTS.md): Settings → Voices and the launch sweep are the store's only openers while speaker memory is off.
struct VoicesSettingsSection: View {
    /// The tab's unsaved config: the toggle edits it, the tab's Save writes it.
    @Binding var mode: SpeakerMemoryMode
    let configManager: ConfigManager
    let appState: AppState

    @State private var model = VoicesSettingsModel(store: VoiceprintStore.atDefaultLocation(for: ConfigManager.shared.config))
    @State private var renaming: VoicesRow?
    @State private var renameText = ""
    @State private var merge: (row: VoicesRow, name: String, copy: SpeakerMemoryNotice.Confirmation)?
    @State private var confirmingForgetEveryone = false
    @State private var renameProblem: String?

    var body: some View {
        Section(SpeakerMemoryNotice.sectionTitle) {
            Toggle(SpeakerMemoryNotice.toggle, isOn: Binding(
                // A switch, not `== .on`: a third mode added later must fail to compile here.
                get: {
                    switch mode {
                    case .on: return true
                    case .off: return false
                    }
                },
                set: { mode = $0 ? .on : .off }))
            Text(SpeakerMemoryNotice.toggleHelp)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            // Honest while nothing can be recognised: only suggestions, for now.
            if SpeakerMemoryPolicy.calibration == nil {
                Text(SpeakerMemoryNotice.dormantSentence)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if mode != configManager.config.speakerMemory {
                Text(SpeakerMemoryNotice.savePrompt)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            ForEach(model.statusLines, id: \.self) { line in
                // Recoverable, so orange — see the reserved-red policy.
                Label(line, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            switch model.state {
            case .loading:
                Text(SpeakerMemoryNotice.loading)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .ready where model.rows.isEmpty:
                Text(SpeakerMemoryNotice.noVoices)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .ready:
                ForEach(model.rows) { row in personRow(row) }
            case .unreadable, .notAnswering:
                EmptyView()
            }
            if let error = model.changeError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            // Forget everyone also works on a store that cannot be read: it is the way back (spec §4.2).
            if model.state == .unreadable || !model.rows.isEmpty {
                Button(SpeakerMemoryNotice.forgetEveryone) { confirmingForgetEveryone = true }
                    .controlSize(.small)
            }
        }
        .task { await model.load(currentModel: await Self.currentModel()) }
        // Turned on from the rename dialog's opt-in while Settings was open: the toggle follows, so a later Save keeps it.
        .onChange(of: configManager.config.speakerMemory) { _, saved in mode = saved }
        .alert(SpeakerMemoryNotice.forgetEveryoneConfirmation.title, isPresented: $confirmingForgetEveryone) {
            Button(SpeakerMemoryNotice.forgetEveryoneConfirmation.action, role: .destructive) {
                Task { await model.forgetEveryone() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(SpeakerMemoryNotice.forgetEveryoneConfirmation.message)
        }
        .alert(SpeakerMemoryNotice.renameTitle, isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button(SpeakerMemoryNotice.renameAction) { if let row = renaming { rename(row, to: renameText) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let renameProblem { Text(renameProblem) }
        }
        .alert(merge?.copy.title ?? "", isPresented: Binding(get: { merge != nil }, set: { if !$0 { merge = nil } })) {
            Button(merge?.copy.action ?? "") {
                guard let merge else { return }
                Task { _ = await model.rename(merge.row.id, to: merge.name, confirmed: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(merge?.copy.message ?? "")
        }

        Section(SpeakerMemoryNotice.backfillTitle) {
            Text(SpeakerMemoryNotice.backfillCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if model.isBackfilling {
                    ProgressView().controlSize(.small)
                    Button(SpeakerMemoryNotice.backfillStop) { model.cancelBackfill() }
                        .controlSize(.small)
                } else {
                    Button(SpeakerMemoryNotice.backfillTitle) { startBackfill() }
                        .controlSize(.small)
                        // The saved setting, not the toggle: the back-fill runs only with speaker memory on.
                        .disabled(configManager.config.speakerMemory != .on || !appState.isIdle)
                }
                Spacer()
            }
            if configManager.config.speakerMemory != .on {
                Text(SpeakerMemoryNotice.backfillNeedsOn)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let refusal = model.backfillRefusal {
                Text(refusal)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let line = model.backfillLine {
                Text(line)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func personRow(_ row: VoicesRow) -> some View {
        LabeledContent {
            HStack(spacing: 6) {
                Button(SpeakerMemoryNotice.rename) {
                    renameText = row.name
                    renameProblem = nil
                    renaming = row
                }
                .controlSize(.small)
                Button(SpeakerMemoryNotice.forget) { Task { await model.forget(row.id) } }
                    .controlSize(.small)
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(row.name)
                    if row.isMe {
                        Text(SpeakerMemoryNotice.youBadge)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(.quinary))
                    }
                }
                Text(SpeakerMemoryNotice.rowDetail(recordings: row.recordings, lastHeard: row.lastHeard))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func rename(_ row: VoicesRow, to name: String) {
        Task {
            switch await model.rename(row.id, to: name) {
            case .confirmMerge(let copy): merge = (row, name, copy)
            case .invalidName:
                renameProblem = SpeakerMemoryNotice.invalidName
                renaming = row
            case .done, .failed: break
            }
        }
    }

    /// The back-fill on a diarizer of its own (no dialog is open to lend one), behind the library index's gate: it runs
    /// only while Parley neither records nor transcribes, and stops when a recording starts.
    private func startBackfill() {
        let config = configManager.config
        let root = URL(fileURLWithPath: config.recordingDirectory, isDirectory: true)
        // Idle, and no rename dialog's voice model loaded beside this one's (one model stack at a time).
        let gate = SpeakerBackfillGate(idle: LibraryIndexService.built?.gate ?? LibraryIndexGate(idle: false))
        let store = VoiceprintStore.atDefaultLocation(for: config)
        let embedder = FluidAudioDiarizer(computeUnits: config.diarizationComputeUnits)
        model.startBackfill { report in
            let outcome = await SpeakerMemoryBackfill.run(root: root, mode: config.speakerMemory, store: store, embedder: embedder,
                                                          gate: gate, onProgress: report)
            await embedder.releaseModels(.voicesLearned)
            return outcome
        }
    }

    /// The voice model this Mac has now, for "needs naming once more": nil when it is not downloaded or did not answer.
    private static func currentModel() async -> VoiceprintModelIdentity? {
        let units = ConfigManager.shared.config.diarizationComputeUnits
        return try? await withDeadline(seconds: VoicesSettingsModel.readSeconds, label: "voices: model identity") {
            try await FluidAudioDiarizer(computeUnits: units).embeddingIdentity()
        }
    }
}
