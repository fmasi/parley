import Foundation

/// What the Meetings window and the MCP server read from the index (#152): `MeetingLibraryReading`, synchronously, on
/// whatever queue owns the connection (`LibraryReader` is the async face). Each call reads one snapshot of the index.
extension LibraryDatabase {

    func status() throws -> LibraryStatus {
        try reading {
            let totals = try query("SELECT count(*), max(started_at) FROM meetings") { (Int($0.int(0)), $0.optionalDate(1)) }.first
            // Per day folder: a recording on disk with no row is not searchable. Counted by folder, so rows of a folder
            // that could not be listed this time never hide another folder's unread recordings.
            let folders = try query("""
                SELECT count(*), coalesce(sum(on_disk), 0),
                       coalesce(sum(max(0, on_disk - (SELECT count(*) FROM meetings m WHERE m.day = f.day))), 0)
                FROM folders f
                """) { (Int($0.int(0)), Int($0.int(1)), Int($0.int(2))) }.first ?? (0, 0, 0)
            let checkedAt = try meta(.checkedAt).flatMap(Double.init).map(Date.init(timeIntervalSince1970:))
            let state = try meta(.state).flatMap(LibraryStatus.State.init(rawValue:)) ?? .building
            let listed = folders.0 > 0 || checkedAt != nil
            // A `.json` the library could not key (a transcript renamed by hand) is not searchable either: counted, so
            // neither the window nor an agent is told "up to date" over it (#152 PR 5).
            let skipped = try self.skipped().count
            let deferredSince = try meta(.fullCheckDeferredSince).flatMap(Double.init).map(Date.init(timeIntervalSince1970:))
            return LibraryStatus(state: state, meetings: totals?.0 ?? 0, onDisk: listed ? folders.1 : nil,
                                 newestMeetingAt: totals?.1, checkedAt: checkedAt, unreadRecordings: folders.2 + skipped,
                                 searchAvailable: searchAvailable, fullCheckDeferredSince: deferredSince)
        }
    }

    func list(_ request: MeetingListRequest) throws -> MeetingListPage {
        try reading {
            let filter = Self.filter(person: request.person, dates: request.dates)
            let total = try query("SELECT count(*) FROM meetings m WHERE \(filter.sql)", filter.values) { Int($0.int(0)) }.first ?? 0
            let ids = try query("SELECT id FROM meetings m WHERE \(filter.sql) ORDER BY \(Self.newestFirst) LIMIT ? OFFSET ?",
                                filter.values + [.integer(Int64(max(0, request.limit))), .integer(Int64(max(0, request.offset)))]) { $0.int(0) }
            return MeetingListPage(meetings: try ids.compactMap { try listing(id: $0) }, total: total)
        }
    }

    /// Newest first, as `MeetingKey` orders them (day, start time, name).
    static let newestFirst = "m.day DESC, m.time DESC, m.name DESC"

    /// The person and date filters of the list and the search, as a condition on `meetings m`. A person is matched on the
    /// stored fold of their label, whole (`MeetingRecord.Person.matches`); a name that folds to nothing names nobody. A
    /// meeting with no known start is outside every bounded range.
    static func filter(person: String?, dates: MeetingDateRange) -> (sql: String, values: [Value]) {
        var conditions: [String] = ["1"]
        var values: [Value] = []
        if let after = dates.after {
            conditions.append("m.started_at >= ?")
            values.append(.real(after.timeIntervalSince1970))
        }
        if let before = dates.before {
            conditions.append("m.started_at < ?")
            values.append(.real(before.timeIntervalSince1970))
        }
        if let person {
            let folded = MeetingRecord.Person.fold(person)
            if folded.isEmpty {
                conditions.append("0")
            } else {
                conditions.append("EXISTS (SELECT 1 FROM meeting_people p WHERE p.folded = ? AND p.meeting_id = m.id)")
                values.append(.text(folded))
            }
        }
        return (conditions.joined(separator: " AND "), values)
    }

    func meeting(_ key: MeetingKey) throws -> MeetingLookup<MeetingDetail> {
        try reading {
            try resolve(key).map { found in
                guard let detail = try detail(of: found) else { throw MeetingLibraryError.indexUnreadable }
                return detail
            }
        }
    }

    func lines(_ request: MeetingLinesRequest) throws -> MeetingLookup<MeetingLinesPage> {
        try reading {
            try resolve(request.key).map { found in
                guard let header = try header(of: found) else { throw MeetingLibraryError.indexUnreadable }
                // The lines' text is in the FTS table only: without it there is nothing to page, and saying "no lines"
                // would be a wrong answer.
                guard searchAvailable else { throw MeetingLibraryError.searchUnavailable }
                let range = Self.rowids(of: header.id)
                let limit = max(0, request.maxLines)
                var sql = "SELECT rowid, text, speaker, source, start_s, end_s FROM line_fts WHERE rowid >= ? AND rowid < ?"
                var values: [Value] = [.integer(range.lowerBound + Int64(max(0, min(request.fromLine, Self.lineLimit)))),
                                       .integer(range.upperBound)]
                if let start = request.startSeconds {
                    sql += " AND end_s >= ?"
                    values.append(.real(start))
                }
                if let end = request.endSeconds {
                    sql += " AND start_s <= ?"
                    values.append(.real(end))
                }
                var lines = try query(sql + " ORDER BY rowid LIMIT ?", values + [.integer(Int64(limit) + 1)]) { Self.line($0, in: range) }
                let next = lines.count > limit ? lines[limit].ordinal : nil
                if lines.count > limit { lines.removeLast(lines.count - limit) }
                var page = MeetingLinesPage(key: found, totalLines: header.lineCount, lines: lines, nextFromLine: next,
                                            hiddenLines: header.hiddenLines, source: header.source)
                page.screenshots = try screenshots(of: header.id)
                page.marks = try marks(of: header.id)
                return page
            }
        }
    }

    func summary(of key: MeetingKey) throws -> MeetingLookup<MeetingSummaryText> {
        try reading {
            try resolve(key).map { found in
                let rows = try query("SELECT has_summary, summary, summary_size, summary_mtime_ns FROM meetings WHERE key = ?",
                                     [.text(found.rawValue)]) { row -> MeetingSummaryText in
                    let stamp = row.optionalInt(2).flatMap { size in row.optionalInt(3).map { SourceStamp(size: size, modifiedNanoseconds: $0) } }
                    return MeetingSummaryText(key: found, hasSummary: row.int(0) != 0, source: stamp, markdown: row.optionalText(1))
                }
                guard let summary = rows.first else { throw MeetingLibraryError.indexUnreadable }
                return summary
            }
        }
    }

    /// One person per folded name (the person filter's own grouping), under the spelling of their latest meeting, the most
    /// recently heard first.
    func people(limit: Int) throws -> [PersonListing] {
        try query("""
            SELECT (SELECT p2.label FROM meeting_people p2 JOIN meetings m ON m.id = p2.meeting_id
                    WHERE p2.folded = p.folded ORDER BY \(Self.newestFirst), p2.position LIMIT 1),
                   max(p.named), count(DISTINCT p.meeting_id), max(m1.started_at)
            FROM meeting_people p JOIN meetings m1 ON m1.id = p.meeting_id
            WHERE p.folded <> ''
            GROUP BY p.folded
            ORDER BY max(m1.started_at) IS NULL, max(m1.started_at) DESC, p.folded
            LIMIT ?
            """, [.integer(Int64(max(0, limit)))]) { row in
            PersonListing(name: row.text(0), named: row.int(1) != 0, meetings: Int(row.int(2)), lastMeetingAt: row.optionalDate(3))
        }
    }

    // MARK: - Rows

    /// Which meeting `key` names (`MeetingKey.resolve`): itself, or — renamed since — the one that started in the same second.
    func resolve(_ key: MeetingKey) throws -> MeetingLookup<MeetingKey> {
        let sameStart = try query("SELECT key FROM meetings WHERE day = ? AND time = ?", [.text(key.day), .text(key.time)]) {
            MeetingKey(rawValue: $0.text(0))
        }.compactMap { $0 }
        return MeetingKey.resolve(key, among: sameStart)
    }

    struct Header {
        let id: Int64
        let lineCount: Int
        let hiddenLines: Int
        let source: SourceStamp
    }

    func header(of key: MeetingKey) throws -> Header? {
        try query("SELECT id, line_count, hidden_lines, json_size, json_mtime_ns FROM meetings WHERE key = ?", [.text(key.rawValue)]) {
            Header(id: $0.int(0), lineCount: Int($0.int(1)), hiddenLines: Int($0.int(2)),
                   source: SourceStamp(size: $0.int(3), modifiedNanoseconds: $0.int(4)))
        }.first
    }

    /// A meeting's list row.
    func listing(id: Int64) throws -> MeetingListing? {
        let people = try people(of: id)
        return try query("""
            SELECT key, name, started_at, duration, has_summary, line_count,
                   (SELECT count(*) FROM screenshots WHERE meeting_id = meetings.id),
                   (SELECT count(*) FROM marks WHERE meeting_id = meetings.id)
            FROM meetings WHERE id = ?
            """, [.integer(id)]) {
            row -> MeetingListing? in
            guard let key = MeetingKey(rawValue: row.text(0)) else { return nil }
            let name = row.text(1)
            var listing = MeetingListing(key: key, title: name.isEmpty ? MeetingRecord.unnamedTitle : name, startedAt: row.optionalDate(2),
                                         durationSeconds: row.double(3), people: people, hasSummary: row.int(4) != 0, lineCount: Int(row.int(5)))
            listing.screenshotCount = Int(row.int(6))
            listing.markCount = Int(row.int(7))
            return listing
        }.first ?? nil
    }

    private func people(of id: Int64) throws -> [MeetingRecord.Person] {
        try query("SELECT label, named, source, seconds FROM meeting_people WHERE meeting_id = ? ORDER BY position", [.integer(id)]) {
            MeetingRecord.Person(label: $0.text(0), isNamed: $0.int(1) != 0, source: $0.text(2), seconds: $0.double(3))
        }
    }

    /// A meeting's screenshot rows (#209), in time order (unplaced ones last).
    func screenshots(of id: Int64) throws -> [MeetingScreenshot] {
        try query("""
            SELECT n, file, offset_s, line, app, width, height, bytes, sha256, time_source FROM screenshots
            WHERE meeting_id = ? ORDER BY offset_s IS NULL, offset_s, n
            """, [.integer(id)]) { row in
            MeetingScreenshot(number: Int(row.int(0)), file: row.text(1), offsetSeconds: row.optionalDouble(2),
                              line: row.optionalInt(3).map(Int.init), app: row.optionalText(4),
                              pixelWidth: row.optionalInt(5).map(Int.init), pixelHeight: row.optionalInt(6).map(Int.init),
                              bytes: row.optionalInt(7).map(Int.init), sha256: row.optionalText(8), timeSource: row.text(9))
        }
    }

    func marks(of id: Int64) throws -> [MeetingMark] {
        try query("SELECT n, offset_s, line FROM marks WHERE meeting_id = ? ORDER BY offset_s IS NULL, offset_s, n",
                  [.integer(id)]) { row in
            MeetingMark(number: Int(row.int(0)), offsetSeconds: row.optionalDouble(1), line: row.optionalInt(2).map(Int.init))
        }
    }

    /// The recordings folder the index was built from (`meta.root`); nil before its first listing.
    func indexedRoot() throws -> String? { try meta(.root) }

    private func detail(of key: MeetingKey) throws -> MeetingDetail? {
        guard let header = try header(of: key), let listing = try listing(id: header.id) else { return nil }
        let shots = try screenshots(of: header.id), marks = try marks(of: header.id)
        return try query("SELECT language, quality, audio, disclosure, indexed_at FROM meetings WHERE id = ?", [.integer(header.id)]) { row in
            MeetingDetail(listing: listing, language: row.optionalText(0), hiddenLines: header.hiddenLines, quality: row.optionalText(1),
                          // A form this build does not know (a newer status word) claims no audio rather than all of it.
                          audio: RecordingAudioAvailability(storageForm: row.text(2))
                              ?? RecordingAudioAvailability(status: .notListed, redetectable: []),
                          disclosure: row.optionalText(3), source: header.source, indexedAt: row.optionalDate(4))
        }.first.map { detail in
            var detail = detail
            detail.screenshots = shots
            detail.marks = marks
            return detail
        }
    }

    /// A `line_fts` row (rowid, text, speaker, source, start, end) as the meeting's line.
    static func line(_ row: Row, in range: Range<Int64>) -> MeetingRecord.Line {
        MeetingRecord.Line(ordinal: Int(row.int(0) - range.lowerBound), start: row.double(4), end: row.double(5),
                           speaker: row.text(2), source: row.text(3), text: row.text(1))
    }
}
