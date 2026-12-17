import Testing
import Foundation
@testable import TranscriberCore

/// A meeting's id in the library, the window and the MCP server (#152): `<yyyy-MM-dd>/<HHMMSS[-name]>`, the day folder
/// and the session id. Built from synthetic names only.
@Suite struct MeetingKeyTests {

    @Test func aRecordingsTranscriptHasAKey() throws {
        let key = try #require(MeetingKey(transcript: URL(fileURLWithPath: "/r/2026-01-05/093000-weekly.json")))
        #expect(key.day == "2026-01-05")
        #expect(key.sessionId == "093000-weekly")
        #expect(key.time == "093000")
        #expect(key.name == "weekly")
        #expect(key.rawValue == "2026-01-05/093000-weekly")
        #expect(key.stamp == "2026-01-05/093000")
        #expect(key.description == key.rawValue)
    }

    @Test func anUnnamedRecordingHasAnEmptyName() throws {
        let key = try #require(MeetingKey(transcript: URL(fileURLWithPath: "/r/2026-01-05/093000.json")))
        #expect(key.name == "")
        #expect(key.sessionId == "093000")
    }

    /// One rule for "what is a transcript" (`PastRecordings.transcripts(in:)`): no session file, sidecar, hidden file or
    /// file outside a day folder is a meeting.
    @Test(arguments: [
        "/r/2026-01-05/session.json",
        "/r/2026-01-05/session-093000.json",
        "/r/2026-01-05/093000-weekly.diag.coverage.json",
        "/r/2026-01-05/093000-weekly.damaged.json",
        "/r/2026-01-05/093000-weekly.damaged-6F9619FF-8B86-D011-B42D-00C04FC964FF.json",
        "/r/2026-01-05/.093000.json",
        "/r/2026-01-05/093000-weekly.json.bak",
        "/r/2026-01-05/093000-weekly-summary.md",
        "/r/notes/093000-weekly.json",
        "/r/2026-1-5/093000-weekly.json",
        "/r/2026-01-05/0930-weekly.json",
        "/r/2026-01-05/093000-.json",
    ])
    func whatIsNotARecordingHasNoKey(_ path: String) {
        #expect(MeetingKey(transcript: URL(fileURLWithPath: path)) == nil)
    }

    @Test func theRawValueRoundTrips() throws {
        let key = try #require(MeetingKey(rawValue: "2026-01-05/093000-weekly sync"))
        #expect(key.rawValue == "2026-01-05/093000-weekly sync")
        #expect(MeetingKey(rawValue: key.rawValue) == key)
    }

    /// An id from an agent is untrusted: nothing that could name another file or folder is accepted.
    @Test(arguments: [
        "", "2026-01-05", "2026-01-05/", "/093000", "2026-01-05/093000/x", "../2026-01-05/093000",
        "2026-01-05/../093000", "2026-01-05/093000-a/b", "2026-01-05/.093000", "notaday/093000",
        "2026-01-05/session", "2026-01-05/093000.json", "2026-01-05/093000-weekly.diag.coverage",
    ])
    func aMalformedRawValueIsRefused(_ raw: String) {
        #expect(MeetingKey(rawValue: raw) == nil)
    }

    @Test func theTranscriptIsUnderTheRootsDayFolder() throws {
        let key = try #require(MeetingKey(rawValue: "2026-01-05/093000-weekly"))
        let root = URL(fileURLWithPath: "/Users/x/Recordings", isDirectory: true)
        #expect(key.transcript(in: root).path == "/Users/x/Recordings/2026-01-05/093000-weekly.json")
        #expect(key.summary(in: root).path == "/Users/x/Recordings/2026-01-05/093000-weekly-summary.md")
        #expect(MeetingKey(transcript: key.transcript(in: root)) == key)
    }

    @Test func keysOrderByDayThenTimeThenName() throws {
        let raw = ["2026-01-05/093000-b", "2026-01-04/235959", "2026-01-05/093000-a", "2026-01-05/080000-zeta", "2026-01-05/080000"]
        let sorted = try raw.map { try #require(MeetingKey(rawValue: $0)) }.sorted()
        #expect(sorted.map(\.rawValue) == ["2026-01-04/235959", "2026-01-05/080000", "2026-01-05/080000-zeta",
                                           "2026-01-05/093000-a", "2026-01-05/093000-b"])
    }

    @Test func aKeyEncodesAsItsRawValue() throws {
        let key = try #require(MeetingKey(rawValue: "2026-01-05/093000-weekly"))
        let data = try JSONEncoder().encode([key])
        #expect(String(decoding: data, as: UTF8.self) == #"["2026-01-05\/093000-weekly"]"#)
        #expect(try JSONDecoder().decode([MeetingKey].self, from: data) == [key])
        #expect(throws: DecodingError.self) { try JSONDecoder().decode([MeetingKey].self, from: Data(#"["../x"]"#.utf8)) }
    }

    // MARK: - Lookup

    private func keys(_ raw: String...) throws -> [MeetingKey] { try raw.map { try #require(MeetingKey(rawValue: $0)) } }

    @Test func anExactKeyIsFound() throws {
        let all = try keys("2026-01-05/093000-weekly", "2026-01-05/093000-other")
        #expect(MeetingKey.resolve(all[0], among: all) == .found(all[0], renamedFrom: nil))
    }

    /// The meeting was renamed since the agent saw its id: the one meeting with the same day and start time.
    @Test func aRenamedMeetingIsFoundByItsStamp() throws {
        let asked = try #require(MeetingKey(rawValue: "2026-01-05/093000"))
        let all = try keys("2026-01-05/093000-weekly", "2026-01-05/100000", "2026-01-06/093000")
        #expect(MeetingKey.resolve(asked, among: all) == .found(all[0], renamedFrom: asked))
    }

    @Test func twoCandidatesAreAmbiguousAndListedInOrder() throws {
        let asked = try #require(MeetingKey(rawValue: "2026-01-05/093000-gone"))
        let all = try keys("2026-01-05/093000-zeta", "2026-01-05/093000-alpha")
        #expect(MeetingKey.resolve(asked, among: all) == .ambiguous([all[1], all[0]]))
    }

    @Test func noCandidateIsNotFound() throws {
        let asked = try #require(MeetingKey(rawValue: "2026-01-05/093000"))
        let all = try keys("2026-01-05/093001", "2026-01-04/093000")
        #expect(MeetingKey.resolve(asked, among: all) == .notFound(asked))
        #expect(MeetingKey.resolve(asked, among: []) == .notFound(asked))
    }

    @Test func aLookupMapsItsValueAndKeepsTheRename() throws {
        let asked = try #require(MeetingKey(rawValue: "2026-01-05/093000"))
        let found = try #require(MeetingKey(rawValue: "2026-01-05/093000-weekly"))
        let lookup: MeetingLookup<MeetingKey> = .found(found, renamedFrom: asked)
        #expect(lookup.map(\.name) == .found("weekly", renamedFrom: asked))
        #expect(lookup.value == found)
        #expect(MeetingLookup<MeetingKey>.notFound(asked).map(\.name) == .notFound(asked))
        #expect(MeetingLookup<MeetingKey>.ambiguous([found]).map(\.name) == .ambiguous([found]))
        #expect(MeetingLookup<MeetingKey>.notFound(asked).value == nil)
    }
}
