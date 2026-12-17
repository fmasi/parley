import SwiftUI
import TranscriberCore

/// The Meetings window's right pane (#152, spec §3): the selected meeting as it is on disk — header, Summary first when
/// there is one, the transcript as speaker turns with times you can play from. Draws `LibraryModel.detail`.
struct MeetingDetailView: View {
    let model: LibraryModel
    let onRename: (URL) -> Void
    let onReveal: (URL) -> Void

    var body: some View {
        switch model.detail {
        case .none:
            centered(LibraryWindowText.selectPrompt)
        case .loading:
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        case .message(_, let message):
            centered(message)
        case .loaded(let shown, let content):
            LoadedMeeting(model: model, shown: shown, content: content, onRename: onRename, onReveal: onReveal)
                // A search hit on the meeting already shown opens it again, on that line.
                .id("\(shown.key.rawValue)#\(model.selection?.line ?? -1)")
        }
    }

    private func centered(_ message: String) -> some View {
        Text(message)
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(28)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct LoadedMeeting: View {
    let model: LibraryModel
    let shown: MeetingDetailPresentation
    let content: MeetingDetailContent
    let onRename: (URL) -> Void
    let onReveal: (URL) -> Void

    @State private var tab: MeetingDetailTab

    init(model: LibraryModel, shown: MeetingDetailPresentation, content: MeetingDetailContent,
         onRename: @escaping (URL) -> Void, onReveal: @escaping (URL) -> Void) {
        self.model = model
        self.shown = shown
        self.content = content
        self.onRename = onRename
        self.onReveal = onReveal
        // A search hit opens on the line it found.
        _tab = State(initialValue: model.selection?.line != nil ? .transcript : shown.initialTab)
    }

    /// The transcript in the recordings folder the model reads now (`LibraryModel.root`; another folder clears the selection).
    private var transcript: URL? { model.root.map { shown.key.transcript(in: $0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(20)
            Divider()
            Picker("", selection: $tab) {
                Text(LibraryWindowText.summaryTab).tag(MeetingDetailTab.summary)
                Text(LibraryWindowText.transcriptTab).tag(MeetingDetailTab.transcript)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            switch tab {
            case .summary: summary
            case .transcript: transcriptView
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(shown.title)
                .font(.title2.weight(.semibold))
                .textSelection(.enabled)
            Text("\(shown.date) · \(shown.duration)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if !shown.people.isEmpty {
                Text(shown.people).font(.subheadline).foregroundStyle(.secondary)
            }
            if let quality = shown.quality { warning(quality) }
            if let notice = shown.audioNotice { warning(notice) }
            // From the transcript's own disclosure: an agent read it over MCP, so it counts as transmitted (#152).
            if let agentRead = shown.agentRead { warning(agentRead, symbol: "sparkles", tint: .secondary) }
            if shown.changedSinceRead { warning(LibraryWindowText.changedSinceRead, symbol: "arrow.triangle.2.circlepath", tint: .secondary) }
            HStack(spacing: 8) {
                playButton
                Button(LibraryWindowText.rename) { if let transcript { onRename(transcript) } }
                    .disabled(transcript == nil)
                Button(LibraryWindowText.revealInFinder) { if let transcript { onReveal(transcript) } }
                    .disabled(transcript == nil)
            }
            .padding(.top, 4)
            if let message = model.playbackMessage {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var playButton: some View {
        if model.isPlaying {
            Button(LibraryWindowText.stop) { model.stopPlayback() }
        } else {
            let decision = model.playDecision(audio: content.record.audio, timeline: content.timeline)
            Button(LibraryWindowText.play) { play(from: 0) }
                .disabled(decision != .allowed)
                .help(disabledReason(decision) ?? "")
        }
    }

    private func disabledReason(_ decision: LibraryPlayback.Decision) -> String? {
        if case .disabled(let why) = decision { return why }
        return nil
    }

    private func play(from start: Double) {
        Task { await model.play(from: start, timeline: content.timeline, audio: content.record.audio) }
    }

    private func warning(_ text: String, symbol: String = "exclamationmark.triangle.fill", tint: Color = .orange) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol).foregroundStyle(tint).font(.footnote).accessibilityHidden(true)
            Text(text).font(.footnote).fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Summary

    @ViewBuilder private var summary: some View {
        if let summary = shown.summary {
            ScrollView {
                Text(markdown(summary))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
            }
        } else {
            Text(shown.summaryPlaceholder)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }

    // MARK: - Transcript

    private var transcriptView: some View {
        let focus = model.selection?.key == shown.key ? model.selection : nil
        let playable = model.playDecision(audio: content.record.audio, timeline: content.timeline) == .allowed
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if let hidden = shown.hiddenLines {
                        Text(hidden).font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(shown.turns) { turn in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(turn.speaker).font(.subheadline.weight(.semibold))
                            ForEach(turn.lines, id: \.ordinal) { line in
                                lineRow(line, focus: focus, playable: playable)
                            }
                        }
                        // The turn, not the line, is the scroll target: a LazyVStack can only scroll to its own
                        // children, which it can place before they are built; a line inside a turn it has not built
                        // yet has no position to scroll to.
                        .id(turn.id)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onAppear {
                if let line = focus?.line, let turn = shown.turns.first(where: { $0.lines.contains { $0.ordinal == line } }) {
                    proxy.scrollTo(turn.id, anchor: .top)
                }
            }
        }
    }

    private func lineRow(_ line: MeetingRecord.Line, focus: LibrarySelection?, playable: Bool) -> some View {
        let isFocus = focus?.line == line.ordinal
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Button(LibraryWindowText.lineTime(line.start)) { play(from: line.start) }
                .buttonStyle(.plain)
                .font(.footnote.monospacedDigit())
                .foregroundStyle(playable ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .disabled(!playable)
                .help(playable ? LibraryWindowText.play : disabledReason(model.playDecision(audio: content.record.audio, timeline: content.timeline)) ?? "")
            Text(isFocus ? highlighted(line.text, focus?.highlights ?? []) : AttributedString(line.text))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, isFocus ? 4 : 0)
        .padding(.horizontal, isFocus ? 6 : 0)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(isFocus ? Color.accentColor.opacity(0.12) : .clear))
    }
}
