import Foundation

/// stdio framing for `Parley mcp` (#152): the MCP stdio transport is one JSON-RPC message per line, UTF-8, no embedded
/// newline. Turns whatever chunks the pipe delivers into lines; a line longer than the cap is reported once (the server
/// answers it with an invalid-request error) and its bytes are dropped up to the next newline, so a client cannot make
/// the server hold an unbounded line in memory. Empty lines are skipped; a trailing CR is dropped.
public struct MCPLineFramer {
    /// The request cap: 1 MB. Every request the seven tools take is far smaller.
    public static let defaultMaxLineBytes = 1_048_576

    public enum Event: Equatable {
        case line(Data)
        /// A line over the cap, already dropped.
        case tooLong
    }

    private let maxLineBytes: Int
    private var buffer = Data()
    /// Dropping an overlong line until its newline.
    private var skipping = false

    public init(maxLineBytes: Int = MCPLineFramer.defaultMaxLineBytes) {
        self.maxLineBytes = maxLineBytes
    }

    /// The complete lines in `chunk` and before it.
    public mutating func feed(_ chunk: Data) -> [Event] {
        var events: [Event] = []
        var rest = chunk[...]
        while let newline = rest.firstIndex(of: 0x0A) {
            let piece = rest[rest.startIndex..<newline]
            rest = rest[rest.index(after: newline)...]
            if skipping {
                skipping = false
                buffer.removeAll(keepingCapacity: true)
                continue
            }
            if buffer.count + piece.count > maxLineBytes + 1 {   // + 1: a CR before the newline is not the line's
                buffer.removeAll(keepingCapacity: true)
                events.append(.tooLong)
                continue
            }
            buffer.append(contentsOf: piece)
            if let event = takeLine() { events.append(event) }
        }
        guard !skipping else { return events }
        buffer.append(contentsOf: rest)
        if buffer.count > maxLineBytes + 1 {
            buffer.removeAll(keepingCapacity: false)
            skipping = true
            events.append(.tooLong)
        }
        return events
    }

    /// At end of file: a last line with no newline.
    public mutating func finish() -> [Event] {
        defer { buffer.removeAll(); skipping = false }
        guard !skipping, let event = takeLine() else { return [] }
        return [event]
    }

    private mutating func takeLine() -> Event? {
        var line = buffer
        buffer.removeAll(keepingCapacity: true)
        if line.last == 0x0D { line.removeLast() }
        guard !line.isEmpty else { return nil }
        guard line.count <= maxLineBytes else { return .tooLong }
        return .line(line)
    }
}
