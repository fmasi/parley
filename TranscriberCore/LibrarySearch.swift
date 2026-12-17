import Foundation

/// A page of search results, and how many meetings matched in all.
public struct LibrarySearchPage: Equatable, Sendable {
    public let results: [MeetingSearchResult]
    /// Meetings matching the query and the filters, before paging.
    public let total: Int

    public init(results: [MeetingSearchResult], total: Int) {
        self.results = results
        self.total = total
    }
}

/// Searching the index (#152), for the window and the MCP server alike (`LibrarySearchQuery` is the grammar).
///
/// - **Which meetings**: every unit of the query must match somewhere in the meeting — its name, the names of its people,
///   its summary or a visible line. Two words that fall in different lines still find the meeting.
/// - **Order**: `8 × units in the name + 4 × in the people + 3 × in the summary + min(3, ln(1 + matching lines))`, ties
///   newest first; or newest first alone (`Sort.date`).
/// - **Where**: the lines matching the most units, then in the meeting's order, each with the visible line before and after.
///
/// The index holds visible lines only, so a flagged line is never found. A unit in a script written without spaces is
/// matched by substring: a scan of the text, slower than the word index and exact about case.
extension LibraryDatabase {

    /// At most this many matching lines of one meeting are ranked per unit.
    static let hitScanLimit = 5_000
    /// Marks around a match in `highlight()`'s output: control characters no transcript line holds.
    private static let markOpen: Character = "\u{1}", markClose: Character = "\u{2}"

    /// How long one search may run. The text decides how much there is to read (a two-letter prefix over years of
    /// meetings); past this it is cut off and says so (`MeetingLibraryError.searchTookTooLong`).
    public static let searchDeadlineSeconds: Double = 3

    func search(_ request: MeetingSearchRequest, offset: Int = 0,
                deadlineSeconds: Double = LibraryDatabase.searchDeadlineSeconds) throws -> LibrarySearchPage {
        guard searchAvailable else { throw MeetingLibraryError.searchUnavailable }
        let query = LibrarySearchQuery(request.query, prefixLastWord: request.prefixLastWord)
        guard !query.isEmpty else { return LibrarySearchPage(results: [], total: 0) }
        do {
            return try bounded(seconds: deadlineSeconds) { try matches(of: query, request, offset: offset) }
        } catch Failure.tookTooLong {
            throw MeetingLibraryError.searchTookTooLong
        }
    }

    private func matches(of query: LibrarySearchQuery, _ request: MeetingSearchRequest, offset: Int) throws -> LibrarySearchPage {
        try reading {
            // 1. Per unit, the meetings it matches and where.
            var matches: [[MeetingMatchField: Set<Int64>]] = []
            var candidates: Set<Int64>?
            for unit in query.units {
                var fields: [MeetingMatchField: Set<Int64>] = [:]
                for term in unit.terms {
                    for field in MeetingMatchField.allCases {
                        fields[field, default: []].formUnion(try meetings(matching: term, in: field))
                    }
                }
                let anywhere = fields.values.reduce(into: Set<Int64>()) { $0.formUnion($1) }
                candidates = candidates.map { $0.intersection(anywhere) } ?? anywhere
                matches.append(fields)
                if candidates?.isEmpty == true { return LibrarySearchPage(results: [], total: 0) }
            }
            var found = candidates ?? []

            // 2. The filters.
            if request.person != nil || !request.dates.isUnbounded {
                let filter = Self.filter(person: request.person, dates: request.dates)
                found.formIntersection(try self.query("SELECT id FROM meetings m WHERE \(filter.sql)", filter.values) { $0.int(0) })
            }
            guard !found.isEmpty else { return LibrarySearchPage(results: [], total: 0) }

            // 3. The order.
            let lineCounts = try matchingLineCounts(query)
            var keys: [Int64: MeetingKey] = [:]
            for (id, key) in try self.query("SELECT id, key FROM meetings", [], { ($0.int(0), MeetingKey(rawValue: $0.text(1))) }) {
                keys[id] = key
            }
            func score(_ id: Int64) -> Double {
                func units(in field: MeetingMatchField) -> Double { Double(matches.filter { $0[field]?.contains(id) == true }.count) }
                return 8 * units(in: .title) + 4 * units(in: .people) + 3 * units(in: .summary)
                    + min(3, log(1 + Double(lineCounts[id] ?? 0)))
            }
            let ranked = found.compactMap { id in
                keys[id].map { Ranked(id: id, key: $0, score: request.sort == .relevance ? score(id) : 0) }
            }.sorted { $0.score != $1.score ? $0.score > $1.score : $0.key > $1.key }

            // 4. The page, each meeting with its best lines.
            let page = ranked.dropFirst(max(0, offset)).prefix(max(0, request.limit))
            let results = try page.compactMap { entry -> MeetingSearchResult? in
                guard let listing = try listing(id: entry.id) else { return nil }
                let matchedIn = Set(MeetingMatchField.allCases.filter { field in matches.contains { $0[field]?.contains(entry.id) == true } })
                return MeetingSearchResult(
                    meeting: listing, matchedIn: matchedIn,
                    hits: try hits(of: query, in: entry.id, limit: request.hitsPerMeeting),
                    summaryExcerpt: matchedIn.contains(.summary) ? try summaryExcerpt(of: query, in: entry.id) : nil)
            }
            return LibrarySearchPage(results: results, total: ranked.count)
        }
    }

    private struct Ranked {
        let id: Int64
        let key: MeetingKey
        let score: Double
    }

    // MARK: - Which meetings

    /// The meetings `term` matches in `field`.
    private func meetings(matching term: LibrarySearchQuery.Term, in field: MeetingMatchField) throws -> [Int64] {
        if term.isSubstring {
            let text: [Value] = [.text(term.text)]
            switch field {
            case .title: return try query("SELECT id FROM meetings WHERE instr(name, ?) > 0", text) { $0.int(0) }
            case .people: return try query("SELECT DISTINCT meeting_id FROM meeting_people WHERE named = 1 AND instr(label, ?) > 0", text) { $0.int(0) }
            case .summary: return try query("SELECT id FROM meetings WHERE summary IS NOT NULL AND instr(summary, ?) > 0", text) { $0.int(0) }
            case .transcript:
                return try query("SELECT DISTINCT rowid / \(Self.lineLimit) FROM line_fts WHERE instr(text, ?) > 0", text) { $0.int(0) }
            }
        }
        switch field {
        case .title, .people, .summary:
            // A column filter on a quoted string: the term stays text.
            return try query("SELECT rowid FROM meeting_fts WHERE meeting_fts MATCH ?", [.text("\(field.rawValue) : \(term.fts)")]) { $0.int(0) }
        case .transcript:
            return try query("SELECT DISTINCT rowid / \(Self.lineLimit) FROM line_fts WHERE line_fts MATCH ?", [.text(term.fts)]) { $0.int(0) }
        }
    }

    /// Per meeting, the lines matching any unit (a line a word matches and a substring term matches is counted twice;
    /// the score caps the count at about twenty lines either way).
    private func matchingLineCounts(_ query: LibrarySearchQuery) throws -> [Int64: Int] {
        var counts: [Int64: Int] = [:]
        if let any = query.anyFTS {
            for (id, count) in try self.query("SELECT rowid / \(Self.lineLimit), count(*) FROM line_fts WHERE line_fts MATCH ? GROUP BY 1",
                                              [.text(any)], { ($0.int(0), Int($0.int(1))) }) {
                counts[id, default: 0] += count
            }
        }
        for term in query.units.flatMap(\.terms) where term.isSubstring {
            for (id, count) in try self.query("SELECT rowid / \(Self.lineLimit), count(*) FROM line_fts WHERE instr(text, ?) > 0 GROUP BY 1",
                                              [.text(term.text)], { ($0.int(0), Int($0.int(1))) }) {
                counts[id, default: 0] += count
            }
        }
        return counts
    }

    // MARK: - Where in the meeting

    private func hits(of query: LibrarySearchQuery, in id: Int64, limit: Int) throws -> [MeetingLineHit] {
        guard limit > 0 else { return [] }
        let range = Self.rowids(of: id)
        let bounds: [Value] = [.integer(range.lowerBound), .integer(range.upperBound)]
        var unitsMatched: [Int64: Int] = [:]
        for unit in query.units {
            var rowids = Set<Int64>()
            for term in unit.terms {
                let found = term.isSubstring
                    ? try self.query("SELECT rowid FROM line_fts WHERE rowid >= ? AND rowid < ? AND instr(text, ?) > 0 ORDER BY rowid LIMIT \(Self.hitScanLimit)",
                                     bounds + [.text(term.text)]) { $0.int(0) }
                    : try self.query("SELECT rowid FROM line_fts WHERE line_fts MATCH ? AND rowid >= ? AND rowid < ? ORDER BY rowid LIMIT \(Self.hitScanLimit)",
                                     [.text(term.fts)] + bounds) { $0.int(0) }
                rowids.formUnion(found)
            }
            for rowid in rowids { unitsMatched[rowid, default: 0] += 1 }
        }
        // The lines matching the most units, then in the transcript's order (its lines are in time order).
        let best = unitsMatched.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(limit).map(\.key)
        let columns = "SELECT rowid, text, speaker, source, start_s, end_s FROM line_fts WHERE"
        return try best.compactMap { rowid -> MeetingLineHit? in
            guard let line = try self.query("\(columns) rowid = ?", [.integer(rowid)], { Self.line($0, in: range) }).first else { return nil }
            let before = try self.query("\(columns) rowid >= ? AND rowid < ? ORDER BY rowid DESC LIMIT 1",
                                        [.integer(range.lowerBound), .integer(rowid)]) { Self.line($0, in: range) }.first
            let after = try self.query("\(columns) rowid > ? AND rowid < ? ORDER BY rowid LIMIT 1",
                                       [.integer(rowid), .integer(range.upperBound)]) { Self.line($0, in: range) }.first
            return MeetingLineHit(line: line, before: before, after: after, highlights: try highlights(of: query, in: line, rowid: rowid))
        }
    }

    /// The matched words of a hit, as Character offsets in its text. The word matches are FTS5's own (`highlight()`), so
    /// they follow the tokenizer exactly — accents, case and prefixes included; substring matches are found in the text.
    private func highlights(of query: LibrarySearchQuery, in line: MeetingRecord.Line, rowid: Int64) throws -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        if let any = query.anyFTS, !line.text.contains(Self.markOpen), !line.text.contains(Self.markClose) {
            let marked = try self.query("SELECT highlight(line_fts, 0, ?, ?) FROM line_fts WHERE line_fts MATCH ? AND rowid = ?",
                                        [.text(String(Self.markOpen)), .text(String(Self.markClose)), .text(any), .integer(rowid)]) { $0.text(0) }.first
            var offset = 0, opened: Int?
            for character in marked ?? "" {
                if character == Self.markOpen {
                    opened = offset
                } else if character == Self.markClose {
                    if let start = opened, start < offset { ranges.append(start..<offset) }
                    opened = nil
                } else {
                    offset += 1
                }
            }
            if offset != line.text.count { ranges = [] }   // the marks changed how the text splits into characters: say nothing
        }
        for term in query.units.flatMap(\.terms) where term.isSubstring {
            var from = line.text.startIndex
            while let match = line.text.range(of: term.text, options: .literal, range: from..<line.text.endIndex), !match.isEmpty {
                ranges.append(line.text.distance(from: line.text.startIndex, to: match.lowerBound)
                              ..< line.text.distance(from: line.text.startIndex, to: match.upperBound))
                from = match.upperBound
            }
        }
        // Sorted, overlapping ones merged.
        var merged: [Range<Int>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) where !range.isEmpty {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    /// A few words of the summary around a match.
    private func summaryExcerpt(of query: LibrarySearchQuery, in id: Int64) throws -> String? {
        var excerpt: String?
        if let any = query.anyFTS {
            excerpt = try self.query("SELECT snippet(meeting_fts, 2, '', '', '…', 16) FROM meeting_fts WHERE meeting_fts MATCH ? AND rowid = ?",
                                     [.text("summary : (\(any))"), .integer(id)]) { $0.text(0) }.first
        }
        if excerpt == nil, let summary = try self.query("SELECT summary FROM meetings WHERE id = ?", [.integer(id)], { $0.optionalText(0) }).first ?? nil {
            for term in query.units.flatMap(\.terms) where term.isSubstring {
                guard let match = summary.range(of: term.text, options: .literal) else { continue }
                let start = summary.index(match.lowerBound, offsetBy: -40, limitedBy: summary.startIndex) ?? summary.startIndex
                let end = summary.index(match.upperBound, offsetBy: 40, limitedBy: summary.endIndex) ?? summary.endIndex
                excerpt = (start > summary.startIndex ? "…" : "") + summary[start..<end] + (end < summary.endIndex ? "…" : "")
                break
            }
        }
        return excerpt.map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    }
}
