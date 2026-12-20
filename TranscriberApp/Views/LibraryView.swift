import SwiftUI
import TranscriberCore

/// The Meetings window's content (#152, spec §3): the list and search on the left, the meeting on the right. Draws
/// `LibraryModel`; every state, string and decision comes from Core.
struct LibraryView: View {
    let model: LibraryModel
    let onRename: (URL) -> Void
    let onReveal: (URL) -> Void
    let onOpenFolder: () -> Void
    let onOpenSettings: () -> Void

    @State private var showingProblems = false

    var body: some View {
        HSplitView {
            listPane
                .frame(minWidth: 280, idealWidth: 340, maxWidth: 480)
            MeetingDetailView(model: model, onRename: onRename, onReveal: onReveal, onOpenSettings: onOpenSettings)
                .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
        }
        .sheet(isPresented: $showingProblems) {
            LibraryProblemsView(problems: model.problems, root: model.root, onReveal: onReveal) { showingProblems = false }
        }
    }

    // MARK: - List pane

    private var listPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            searchField
                .padding([.horizontal, .top], 12)
                .padding(.bottom, 8)
            let banners = model.banners
            if !banners.isEmpty || model.pause != nil {
                VStack(alignment: .leading, spacing: 8) {
                    inProgressRow
                    ForEach(Array(banners.enumerated()), id: \.offset) { _, banner in bannerView(banner) }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            Text(model.footer)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(LibraryWindowText.searchPrompt, text: Binding(get: { model.query }, set: { model.setQuery($0) }))
                .textFieldStyle(.plain)
            if !model.query.isEmpty {
                Button {
                    model.setQuery("")
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.quinary))
    }

    /// "Recording now · 12:41": the recording in progress is not in the library yet, and says so.
    @ViewBuilder private var inProgressRow: some View {
        if let since = model.recordingSince {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                inProgress(dot: .red, pulsing: true, title: LibraryWindowText.recordingNow(since: since, now: context.date))
            }
        } else if model.pause == .transcribing {
            inProgress(dot: .orange, pulsing: false, title: LibraryWindowText.transcribingNow)
        }
    }

    private func inProgress(dot: Color, pulsing: Bool, title: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            StatusDot(color: dot, pulsing: pulsing)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.body.weight(.semibold).monospacedDigit())
                Text(LibraryWindowText.inProgressDetail).font(.footnote).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder private func bannerView(_ banner: LibraryBanner) -> some View {
        switch banner {
        case .folderNotAnswering(let lastRead):
            LibraryNotice(title: LibraryWindowText.folderNotAnsweringTitle, message: model.lastReadBody(lastRead),
                          action: (LibraryWindowText.tryAgain, { Task { await model.tryAgain() } }))
        case .folderMissing(let path):
            LibraryNotice(title: LibraryWindowText.folderMissingTitle, message: path,
                          action: (LibraryWindowText.openSettings, onOpenSettings))
        case .firstBuild(let read, let total):
            LibraryNotice(symbol: "arrow.triangle.2.circlepath", tint: .secondary,
                          title: LibraryWindowText.firstBuildTitle(read: read, of: total), message: LibraryWindowText.firstBuildBody)
        case .unreadable(let count):
            LibraryNotice(title: nil, message: LibraryWindowText.unreadable(count),
                          action: (LibraryWindowText.show, { showingProblems = true }))
        case .skipped(let count):
            LibraryNotice(title: nil, message: LibraryWindowText.skipped(count),
                          action: (LibraryWindowText.show, { showingProblems = true }))
        case .searchUnavailable:
            LibraryNotice(title: nil, message: LibraryWindowText.searchUnavailable)
        case .fullCheckDeferred:
            LibraryNotice(symbol: "thermometer.medium", tint: .secondary, title: nil, message: LibraryWindowText.fullCheckDeferred)
        }
    }

    // MARK: - Content

    @ViewBuilder private var content: some View {
        switch model.listContent {
        case .loading, .searching:
            ProgressView().controlSize(.small)
        case .empty:
            placeholder(title: LibraryWindowText.emptyTitle, message: LibraryWindowText.emptyBody,
                        action: (LibraryWindowText.openRecordingsFolder, onOpenFolder))
        case .firstBuild(let read, let total):
            placeholder(title: LibraryWindowText.firstBuildTitle(read: read, of: total), message: LibraryWindowText.firstBuildBody)
        case .paused(let pause):
            placeholder(title: nil, message: LibraryWindowText.pausedEmpty(pause))
        case .unreachable:
            placeholder(title: nil, message: LibraryWindowText.unreachableEmpty)
        case .notReadYet(let count):
            placeholder(title: nil, message: LibraryWindowText.notReadYet(count),
                        action: (LibraryWindowText.tryAgain, { Task { await model.tryAgain() } }))
        case .noneReadable(let count):
            placeholder(title: nil, message: LibraryWindowText.noneReadable(count),
                        action: (LibraryWindowText.show, { showingProblems = true }))
        case .failed(let message), .noResults(let message):
            placeholder(title: nil, message: message)
        case .searchUnavailable:
            placeholder(title: nil, message: LibraryWindowText.searchUnavailable)
        case .searchTookTooLong:
            placeholder(title: nil, message: LibraryWindowText.searchTookTooLong)
        case .meetings(let sections):
            meetingList(sections)
        case .results(let results, let more):
            resultList(results, more: more)
        }
    }

    private func placeholder(title: String?, message: String, action: (String, () -> Void)? = nil) -> some View {
        VStack(spacing: 8) {
            if let title { Text(title).font(.headline) }
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let action { Button(action.0, action: action.1) }
        }
        .padding(20)
    }

    private var selectedKey: Binding<MeetingKey?> {
        Binding(get: { model.selection?.key },
                set: { key in if let key, key != model.selection?.key { Task { await model.select(key) } } })
    }

    private func meetingList(_ sections: [LibraryMonthSection]) -> some View {
        let last = sections.last?.rows.last?.key
        return List(selection: selectedKey) {
            ForEach(sections) { section in
                Section(section.title) {
                    ForEach(section.rows, id: \.key) { row in
                        MeetingRow(listing: row, date: model.rowDate(row))
                            .tag(row.key)
                            .onAppear { if row.key == last { Task { await model.loadMore() } } }
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }

    private func resultList(_ results: [MeetingSearchResult], more: Bool) -> some View {
        List(selection: selectedKey) {
            ForEach(results, id: \.meeting.key) { result in
                VStack(alignment: .leading, spacing: 4) {
                    MeetingRow(listing: result.meeting, date: model.rowDate(result.meeting))
                    if let excerpt = result.summaryExcerpt {
                        Text(excerpt).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                    }
                    ForEach(result.hits, id: \.line.ordinal) { hit in
                        Button {
                            Task { await model.select(result.meeting.key, line: hit.line.ordinal, highlights: hit.highlights) }
                        } label: {
                            (Text("\(hit.line.speaker) · \(LibraryWindowText.lineTime(hit.line.start))  ").foregroundStyle(.secondary)
                                + Text(highlighted(hit.line.text, hit.highlights)))
                                .font(.footnote)
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
                .tag(result.meeting.key)
            }
            if more {
                Text(LibraryWindowText.moreResults(results.count)).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .listStyle(.sidebar)
    }
}

/// A list row: the name, when and how long, who spoke.
private struct MeetingRow: View {
    let listing: MeetingListing
    let date: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(LibraryWindowText.shownTitle(listing.title)).lineLimit(1)
            Text("\(date) · \(LibraryWindowText.duration(listing.durationSeconds))")
                .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            Text(LibraryWindowText.people(listing.people))
                .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.vertical, 2)
    }
}

/// A quiet notice above the list ("Quiet Confidence": a quinary card, an orange symbol, one action). Not dismissable: it
/// says something true until it stops being true.
struct LibraryNotice: View {
    var symbol = "exclamationmark.triangle.fill"
    var tint: Color = .orange
    let title: String?
    let message: String
    var action: (String, () -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .font(.footnote)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                if let title { Text(title).font(.footnote.weight(.semibold)) }
                Text(message)
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                if let action {
                    Button(action.0, action: action.1).controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.quinary))
    }
}

/// "Show…": the recordings the index could not read and the files it skipped, each with Reveal in Finder.
private struct LibraryProblemsView: View {
    let problems: [LibraryProblem]
    let root: URL?
    let onReveal: (URL) -> Void
    let onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(LibraryWindowText.problemsTitle).font(.headline)
            List(problems) { problem in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(problem.relativePath).lineLimit(1).truncationMode(.middle)
                        Text(problem.reason).font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(LibraryWindowText.revealInFinder) {
                        if let root { onReveal(root.appendingPathComponent(problem.relativePath)) }
                    }
                    .controlSize(.small)
                    .disabled(root == nil)
                }
            }
            .frame(minHeight: 200)
            HStack {
                Spacer()
                Button("Done", action: onDone).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}

/// `text` with the character ranges `highlights` in bold (a search hit's matched words).
func highlighted(_ text: String, _ highlights: [Range<Int>]) -> AttributedString {
    var attributed = AttributedString(text)
    let count = text.count
    for range in highlights where range.lowerBound >= 0 && range.upperBound <= count && !range.isEmpty {
        let start = attributed.index(attributed.startIndex, offsetByCharacters: range.lowerBound)
        let end = attributed.index(attributed.startIndex, offsetByCharacters: range.upperBound)
        attributed[start..<end].inlinePresentationIntent = .stronglyEmphasized
    }
    return attributed
}
