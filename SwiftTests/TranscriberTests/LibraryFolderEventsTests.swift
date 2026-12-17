import CoreServices
import Foundation
import Testing
@testable import TranscriberCore

/// Which day folders a change names (#152, spec §4.2): a file the app wrote, or what FSEvents reported on the recordings
/// folder. Each only says "this day folder may have changed"; the reconcile decides. Never a request for what is not the
/// library's, and, when a change cannot be placed, everything (the safe direction: a pass over an unchanged folder only
/// lists it).
@Suite struct LibraryFolderEventsTests {
    private typealias Scope = LibraryReconcile.Scope
    private let root = URL(fileURLWithPath: "/Users/ana/Recordings", isDirectory: true)

    // MARK: - A file the app wrote

    @Test func aFileInADayFolderNamesThatDay() {
        let day = Scope.days(["2026-01-05"])
        #expect(LibraryReconcile.scope(ofFile: root.appendingPathComponent("2026-01-05/100000-weekly.json"), roots: [root]) == day)
        #expect(LibraryReconcile.scope(ofFile: root.appendingPathComponent("2026-01-05/100000-weekly-summary.md"), roots: [root]) == day)
        #expect(LibraryReconcile.scope(ofFile: URL(fileURLWithPath: "/Users/ana/Recordings/./x/../2026-01-05/100000.json"),
                                       roots: [URL(fileURLWithPath: "/Users/ana/Recordings/")]) == day, "compared lexically, standardized")
    }

    /// The root as the app knows it and as it is on disk (a symlink, `/var` → `/private/var`), in any case: a file named by
    /// either is the library's, as for FSEvents (one rule).
    @Test func aFileIsPlacedUnderEveryFormOfTheRootInAnyCase() {
        let day = Scope.days(["2026-01-05"])
        let forms = [root, URL(fileURLWithPath: "/Volumes/Data/Users/ana/Recordings", isDirectory: true)]
        #expect(LibraryReconcile.scope(ofFile: URL(fileURLWithPath: "/Volumes/Data/Users/ana/Recordings/2026-01-05/1.json"),
                                       roots: forms) == day, "the real path")
        #expect(LibraryReconcile.scope(ofFile: URL(fileURLWithPath: "/users/ANA/recordings/2026-01-05/1.json"), roots: forms) == day,
                "another case")
        #expect(LibraryReconcile.scope(ofFile: URL(fileURLWithPath: "/Volumes/Data/Users/ana/Other/2026-01-05/1.json"),
                                       roots: forms) == nil)
        #expect(LibraryReconcile.scope(ofFile: URL(fileURLWithPath: "/Users/ana/Recordings/2026-01-05/1.json"), roots: []) == nil,
                "no recordings folder")
    }

    @Test func aFileThatIsNotInTheLibraryNamesNothing() {
        #expect(LibraryReconcile.scope(ofFile: URL(fileURLWithPath: "/tmp/2026-01-05/100000.json"), roots: [root]) == nil,
                "another folder's day folder")
        #expect(LibraryReconcile.scope(ofFile: root.appendingPathComponent("100000.json"), roots: [root]) == nil, "not in a day folder")
        #expect(LibraryReconcile.scope(ofFile: root.appendingPathComponent("Exports/100000.json"), roots: [root]) == nil,
                "a folder that is not a day folder")
        #expect(LibraryReconcile.scope(ofFile: root.appendingPathComponent("2026-01-05/sub/100000.json"), roots: [root]) == nil,
                "transcripts sit directly in a day folder")
        #expect(LibraryReconcile.scope(ofFile: URL(fileURLWithPath: "/Users/ana/RecordingsOld/2026-01-05/1.json"), roots: [root]) == nil,
                "a sibling whose name starts like the root")
    }

    // MARK: - FSEvents on the recordings folder

    private var roots: [String] { ["/Users/ana/Recordings", "/Volumes/Data/Users/ana/Recordings"] }

    @Test func aDayFolderThatChangedNamesThatDay() {
        #expect(LibraryFolderEvents.scope(paths: ["/Users/ana/Recordings/2026-01-05/"], rescan: false, roots: roots) == .days(["2026-01-05"]))
        #expect(LibraryFolderEvents.scope(paths: ["/Users/ana/Recordings/2026-01-05", "/Users/ana/Recordings/2026-01-06/"],
                                          rescan: false, roots: roots) == .days(["2026-01-05", "2026-01-06"]))
        #expect(LibraryFolderEvents.scope(paths: ["/Users/ana/Recordings/2026-01-05/sub/"], rescan: false, roots: roots) == .days(["2026-01-05"]))
    }

    /// FSEvents reports the path as it is on disk: the root's real path, in the disk's case.
    @Test func theRootIsMatchedInEveryFormItHas() {
        #expect(LibraryFolderEvents.scope(paths: ["/Volumes/Data/Users/ana/Recordings/2026-01-05/"], rescan: false, roots: roots)
                == .days(["2026-01-05"]), "the real path")
        #expect(LibraryFolderEvents.scope(paths: ["/users/ANA/recordings/2026-01-05/"], rescan: false, roots: roots)
                == .days(["2026-01-05"]), "another case")
    }

    /// The root itself changed: a day folder came, went or was renamed.
    @Test func theRootItselfMeansEverything() {
        #expect(LibraryFolderEvents.scope(paths: ["/Users/ana/Recordings/"], rescan: false, roots: roots) == .all)
        #expect(LibraryFolderEvents.scope(paths: ["/Users/ana/Recordings", "/Users/ana/Recordings/2026-01-05"], rescan: false, roots: roots) == .all)
    }

    @Test func aFolderThatIsNotADayFolderNamesNothing() {
        #expect(LibraryFolderEvents.scope(paths: ["/Users/ana/Recordings/Exports/"], rescan: false, roots: roots) == nil)
        #expect(LibraryFolderEvents.scope(paths: [], rescan: false, roots: roots) == nil)
    }

    /// A path that cannot be placed under the root, or a stream that dropped events, is everything: never nothing.
    @Test func whatCannotBePlacedIsEverything() {
        #expect(LibraryFolderEvents.scope(paths: ["/Users/ana/RecordingsOld/2026-01-05/"], rescan: false, roots: roots) == .all)
        #expect(LibraryFolderEvents.scope(paths: ["/Users/ana/Recordings/2026-01-05/"], rescan: true, roots: roots) == .all)
        #expect(LibraryFolderEvents.scope(paths: [], rescan: true, roots: roots) == .all)
    }

    @Test func droppedEventsAndAMovedRootAskForARescan() {
        for flag in [kFSEventStreamEventFlagMustScanSubDirs, kFSEventStreamEventFlagUserDropped, kFSEventStreamEventFlagKernelDropped,
                     kFSEventStreamEventFlagEventIdsWrapped, kFSEventStreamEventFlagRootChanged, kFSEventStreamEventFlagMount,
                     kFSEventStreamEventFlagUnmount] {
            #expect(LibraryFolderEvents.needsRescan(flags: [0, UInt32(flag)]), "flag \(flag)")
        }
        #expect(!LibraryFolderEvents.needsRescan(flags: [0, UInt32(kFSEventStreamEventFlagNone), UInt32(kFSEventStreamEventFlagItemCreated)]))
        #expect(!LibraryFolderEvents.needsRescan(flags: []))
    }

    // MARK: - What is watched

    @Test func onlyAnIdleParleyWatchesItsRecordingsFolder() {
        let index = URL(fileURLWithPath: "/Users/ana/Library/Application Support/Parley", isDirectory: true)
        #expect(LibraryFolderWatch.target(idle: true, root: root, indexFolder: index) == root)
        #expect(LibraryFolderWatch.target(idle: false, root: root, indexFolder: index) == nil, "recording or transcribing")
        #expect(LibraryFolderWatch.target(idle: true, root: nil, indexFolder: index) == nil)
    }

    /// The index's own writes in its folder would wake the watcher, which would ask for a pass, which writes: never.
    @Test func theIndexFolderItselfIsNeverWatched() {
        let index = URL(fileURLWithPath: "/Users/ana/Library/Application Support/Parley", isDirectory: true)
        #expect(LibraryFolderWatch.target(idle: true, root: index, indexFolder: index) == nil)
        #expect(LibraryFolderWatch.target(idle: true, root: URL(fileURLWithPath: "/Users/ana/Library/Application Support/Parley/"),
                                          indexFolder: URL(fileURLWithPath: "/Users/ana/Library/Application Support/Parley")) == nil)
        let inside = index.appendingPathComponent("Recordings", isDirectory: true)
        #expect(LibraryFolderWatch.target(idle: true, root: inside, indexFolder: index) == inside, "a folder inside it holds no index file")
    }
}
