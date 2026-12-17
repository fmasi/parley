import Foundation
import Testing
@testable import TranscriberCore

/// The one way the library index changes (#152), as a pure diff: what was indexed against what a listing found. A
/// transcript is read when it is new or its stamp or the rules changed, and removed only when a folder that WAS listed
/// no longer holds it. A folder or a root that could not be listed removes nothing: a disconnected drive never empties
/// the library.
@Suite struct LibraryReconcileTests {

    private typealias R = LibraryReconcile

    private func key(_ raw: String) -> MeetingKey { MeetingKey(rawValue: raw)! }
    private func stamp(_ n: Int64) -> SourceStamp { SourceStamp(size: n, modifiedNanoseconds: n * 1_000) }

    private func row(_ raw: String, _ source: Int64 = 1, summary: Int64? = nil, rules: Int = 1) -> R.Indexed {
        R.Indexed(key: key(raw), source: stamp(source), summary: summary.map(stamp), rulesVersion: rules)
    }

    private func file(_ raw: String, _ source: Int64? = 1, summary: Int64? = nil) -> R.OnDisk {
        R.OnDisk(key: key(raw), source: source.map(stamp), summary: summary.map(stamp))
    }

    private func listing(_ days: [String: R.Day], folders: Set<String>? = nil) -> R.Listing {
        R.Listing(dayFolders: folders ?? Set(days.keys), days: days)
    }

    private func plan(_ indexed: [R.Indexed], _ listing: R.Listing, failures: [LibraryFailure] = [], scope: R.Scope = .all,
                      rules: Int = 1) -> R.Plan {
        R.plan(indexed: indexed, failures: failures, listing: listing, scope: scope, rulesVersion: rules)
    }

    private let a = "2026-01-05/100000-a", b = "2026-01-05/110000-b", c = "2026-01-06/090000-c"

    // MARK: - New, changed, gone

    @Test func aNewTranscriptIsReadAnUnchangedOneIsNot() {
        let result = plan([row(a)], listing(["2026-01-05": .listed([file(a), file(b)])]))
        #expect(result.read == [key(b)])
        #expect(result.remove.isEmpty && result.forget.isEmpty && result.goneDays.isEmpty && !result.unreachable)
    }

    @Test func aChangedStampIsReadAgain() {
        let day = "2026-01-05"
        #expect(plan([row(a, 1)], listing([day: .listed([file(a, 2)])])).read == [key(a)], "the transcript changed")
        #expect(plan([row(a, 1)], listing([day: .listed([file(a, 1, summary: 7)])])).read == [key(a)], "a summary appeared")
        #expect(plan([row(a, 1, summary: 7)], listing([day: .listed([file(a, 1, summary: 8)])])).read == [key(a)], "the summary changed")
        #expect(plan([row(a, 1, summary: 7)], listing([day: .listed([file(a, 1)])])).read == [key(a)], "the summary went")
        #expect(plan([row(a, 1, summary: 7)], listing([day: .listed([file(a, 1, summary: 7)])])).read.isEmpty)
        // Same size, another nanosecond: still a change.
        let later = R.OnDisk(key: key(a), source: SourceStamp(size: 1, modifiedNanoseconds: 1_001), summary: nil)
        #expect(plan([row(a, 1)], listing([day: .listed([later])])).read == [key(a)])
    }

    /// A row made under other rules is read again, whichever way the version moved.
    @Test func aRowReadUnderOtherRulesIsReadAgain() {
        let days = listing(["2026-01-05": .listed([file(a), file(b)])])
        #expect(plan([row(a, rules: 1), row(b, rules: 2)], days, rules: 2).read == [key(a)])
        #expect(plan([row(a, rules: 2), row(b, rules: 2)], days, rules: 1).read == [key(b), key(a)], "an older build reads them again too")
    }

    // MARK: - Is the folder that listed the library?

    /// A drive that was unmounted can leave its mount point behind as an empty folder: it lists, and it is not the
    /// library. An index that holds anything never believes an empty recordings folder.
    @Test func anEmptyRootIsNotAnEmptyLibrary() {
        #expect(R.rootVerdict(dayFolders: [], volume: "A", storedVolume: "A", indexHasContent: true) == .unreachable)
        #expect(R.rootVerdict(dayFolders: [], volume: nil, storedVolume: nil, indexHasContent: true) == .unreachable)
        #expect(R.rootVerdict(dayFolders: [], volume: "A", storedVolume: nil, indexHasContent: false) == .same,
                "a new, empty library is only empty")
        #expect(R.rootVerdict(dayFolders: ["2026-01-05"], volume: "A", storedVolume: "A", indexHasContent: true) == .same)
    }

    /// The same path on another volume (the mount point's folder on the startup disk, another disk under the old name)
    /// is not the library until its files say so.
    @Test func aRootOnAnotherVolumeIsNotTakenOnTrust() {
        let days: Set<String> = ["2026-01-05"]
        #expect(R.rootVerdict(dayFolders: days, volume: "B", storedVolume: "A", indexHasContent: true) == .anotherVolume)
        #expect(R.rootVerdict(dayFolders: days, volume: nil, storedVolume: "A", indexHasContent: true) == .anotherVolume,
                "a volume that no longer says which it is")
        #expect(R.rootVerdict(dayFolders: days, volume: "B", storedVolume: nil, indexHasContent: true) == .same,
                "an index from before the volume was kept learns it")
        #expect(R.rootVerdict(dayFolders: days, volume: "B", storedVolume: "A", indexHasContent: false) == .same,
                "nothing to protect")
    }

    /// A library moved whole to another disk (a new Mac, a restored backup) is known by its files: a transcript the
    /// index read is there, byte for byte and to the nanosecond.
    @Test func aLibraryMovedToAnotherVolumeIsKnownByItsFiles() {
        let day = "2026-01-05"
        #expect(R.holdsIndexedLibrary(indexed: [row(a, 1), row(b, 1)], listing: listing([day: .listed([file(a, 1)])])))
        #expect(!R.holdsIndexedLibrary(indexed: [row(a, 1)], listing: listing([day: .listed([file(a, 2)])])), "same name, another file")
        #expect(!R.holdsIndexedLibrary(indexed: [row(a, 1)], listing: listing([day: .listed([file(b, 1)])])), "another recording")
        #expect(!R.holdsIndexedLibrary(indexed: [row(a, 1)], listing: listing([day: .listed([file(a, nil)])])), "a stamp that could not be read")
        #expect(!R.holdsIndexedLibrary(indexed: [row(a, 1)], listing: listing([day: .unreadable])))
        #expect(!R.holdsIndexedLibrary(indexed: [], listing: listing([day: .listed([file(a, 1)])])))
    }

    @Test func aTranscriptGoneFromAListedFolderIsRemoved() {
        let result = plan([row(a), row(b), row(c)], listing(["2026-01-05": .listed([file(a)]), "2026-01-06": .listed([file(c)])]))
        #expect(result.remove == [key(b)])
        #expect(result.read.isEmpty)
    }

    /// A session renamed on disk is another file: its old row goes, its new one is read.
    @Test func aRenamedSessionIsOneRemoveAndOneRead() {
        let renamed = "2026-01-05/100000-renamed"
        let result = plan([row(a)], listing(["2026-01-05": .listed([file(renamed)])]))
        #expect(result.remove == [key(a)])
        #expect(result.read == [key(renamed)])
    }

    @Test func theNewestIsReadFirst() {
        let result = plan([], listing(["2026-01-05": .listed([file(a), file(b)]), "2026-01-06": .listed([file(c)])]))
        #expect(result.read == [key(c), key(b), key(a)])
    }

    // MARK: - A folder that could not be listed

    /// The rule the library stands on: no listing, no removal.
    @Test func aRootThatCouldNotBeListedRemovesNothing() {
        let result = plan([row(a), row(b), row(c)], R.Listing(dayFolders: nil, days: [:]),
                          failures: [LibraryFailure(key: key("2026-01-06/120000-bad"), reason: .notJSON, source: stamp(1), seenAt: nil)])
        #expect(result.remove.isEmpty && result.forget.isEmpty && result.goneDays.isEmpty && result.read.isEmpty)
        #expect(result.unreachable)
    }

    @Test func aDayFolderThatCouldNotBeListedKeepsItsRows() {
        let result = plan([row(a), row(b), row(c)],
                          listing(["2026-01-05": .unreadable, "2026-01-06": .listed([])]))
        #expect(result.remove == [key(c)], "the listed folder is reconciled")
        #expect(result.unreachable)
        #expect(result.goneDays.isEmpty)
    }

    /// A day folder the pass did not get to (it stopped for a recording) is not a folder that was listed.
    @Test func aDayFolderThatWasNotScannedKeepsItsRows() {
        let result = plan([row(a), row(c)], R.Listing(dayFolders: ["2026-01-05", "2026-01-06"], days: ["2026-01-06": .listed([file(c)])]))
        #expect(result.remove.isEmpty && result.read.isEmpty && !result.unreachable)
    }

    /// The root listed, and the day folder is not in it: the folder itself is gone, and so are its recordings.
    @Test func aDayFolderGoneFromAListedRootIsRemoved() {
        let bad = LibraryFailure(key: key("2026-01-05/120000-bad"), reason: .notJSON, source: stamp(1), seenAt: nil)
        let result = plan([row(a), row(b), row(c)], listing(["2026-01-06": .listed([file(c)])]), failures: [bad])
        #expect(Set(result.remove) == [key(a), key(b)])
        #expect(result.forget == [bad.key])
        #expect(result.goneDays == ["2026-01-05"])
        #expect(!result.unreachable)
    }

    /// A transcript that was listed but whose stamp could not be read is neither read nor removed: nothing says it is gone.
    @Test func aTranscriptWhoseStampCouldNotBeReadIsLeftAlone() {
        let result = plan([row(a)], listing(["2026-01-05": .listed([file(a, nil), file(b, nil)])]))
        #expect(result.read.isEmpty && result.remove.isEmpty)
    }

    // MARK: - Failures

    /// A file that would not parse is not parsed again until it changes; one that could not be READ is tried every pass
    /// (a permission fixed changes no stamp).
    @Test func aFailureIsRetriedWhenItsFileChangesOrItWasOnlyUnreadable() {
        let day = "2026-01-05"
        func failure(_ reason: LibraryFailure.Reason, _ source: Int64? = 1) -> LibraryFailure {
            LibraryFailure(key: key(a), reason: reason, source: source.map(stamp), seenAt: nil)
        }
        #expect(plan([], listing([day: .listed([file(a, 1)])]), failures: [failure(.notJSON)]).read.isEmpty)
        #expect(plan([], listing([day: .listed([file(a, 1)])]), failures: [failure(.notATranscript)]).read.isEmpty)
        #expect(plan([], listing([day: .listed([file(a, 2)])]), failures: [failure(.notJSON)]).read == [key(a)])
        #expect(plan([], listing([day: .listed([file(a, 1)])]), failures: [failure(.unreadable)]).read == [key(a)])
        #expect(plan([], listing([day: .listed([file(a, 1)])]), failures: [failure(.notJSON, nil)]).read == [key(a)])
        // Partly read has its row: an unchanged file is not read again, and its note stays.
        let partly = plan([row(a)], listing([day: .listed([file(a, 1)])]), failures: [failure(.partlyRead)])
        #expect(partly.read.isEmpty && partly.forget.isEmpty)
    }

    @Test func aFailureWhoseFileIsGoneIsForgotten() {
        let failure = LibraryFailure(key: key(b), reason: .notJSON, source: stamp(1), seenAt: nil)
        let result = plan([row(a)], listing(["2026-01-05": .listed([file(a)])]), failures: [failure])
        #expect(result.forget == [key(b)])
        #expect(result.remove.isEmpty)
    }

    // MARK: - Scope

    /// A trigger names the day folder that may have changed: only it is reconciled, the rest of the index is not judged.
    @Test func aScopedPassJudgesOnlyItsDays() {
        let scope = R.Scope.days(["2026-01-06"])
        let result = plan([row(a), row(c)], R.Listing(dayFolders: ["2026-01-06"], days: ["2026-01-06": .listed([])]), scope: scope)
        #expect(result.remove == [key(c)], "2026-01-05 is not in the root's listing, but it was not asked about")
        #expect(result.goneDays.isEmpty)
        let gone = plan([row(a), row(c)], R.Listing(dayFolders: ["2026-01-05"], days: [:]), scope: scope)
        #expect(gone.remove == [key(c)] && gone.goneDays == ["2026-01-06"], "the asked-about folder itself is gone")
    }

    @Test func scopesAddUp() {
        #expect(R.Scope.days(["a"]).union(.days(["b"])) == .days(["a", "b"]))
        #expect(R.Scope.days(["a"]).union(.all) == .all)
        #expect(R.Scope.all.union(.days(["b"])) == .all)
        #expect(R.Scope.all.includes("2026-01-05") && R.Scope.days(["2026-01-05"]).includes("2026-01-05"))
        #expect(!R.Scope.days(["2026-01-05"]).includes("2026-01-06"))
    }

    // MARK: - What is a transcript

    /// One rule with the recording picker (`PastRecordings.transcripts`): never a session file, a sidecar, a summary, a
    /// hidden file or a backup.
    @Test func onlyARecordingsTranscriptIsOne() {
        let names = ["100000-weekly.json", "100000-weekly-summary.md", "100000-weekly.m4a", "100000-weekly.txt", "100000-weekly.srt",
                     "session.json", "session-2.json", "100000-weekly.diag.coverage.json", "100000-weekly.damaged.json",
                     "100000-weekly.json.bak", ".100000-weekly.finalized", ".hidden.json", "notes.json", "110000.json",
                     "100000-weekly.diag.jsonl"]
        #expect(R.transcripts(day: "2026-01-05", names: names).map(\.rawValue) == ["2026-01-05/100000-weekly", "2026-01-05/110000"])
        #expect(R.transcripts(day: "elsewhere", names: names).isEmpty, "only in a day folder")
    }

    @Test func theDayFoldersAreTheStorageLimitsOwn() {
        #expect(R.dayFolders(among: ["2026-01-05", "2026-1-5", "notes", ".DS_Store", "2026-01-06", "20260107"]) == ["2026-01-05", "2026-01-06"])
    }
}
