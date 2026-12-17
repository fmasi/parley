import Foundation
import Testing
@testable import TranscriberCore

/// stdio framing for `Parley mcp` (#152): one JSON-RPC message per line, whatever chunks the pipe delivers, and a line
/// over the 1 MB cap refused once and skipped, never held in memory.
@Suite struct MCPLineFramerTests {

    private func lines(_ events: [MCPLineFramer.Event]) -> [String] {
        events.map {
            switch $0 {
            case .line(let data): return String(decoding: data, as: UTF8.self)
            case .tooLong: return "<too long>"
            }
        }
    }

    @Test func linesAreSplitWhereverTheChunksFall() {
        var framer = MCPLineFramer()
        var events = framer.feed(Data("{\"a\":1}\n{\"b\"".utf8))
        events += framer.feed(Data(":2}\n\n{\"c\":3}\r\n".utf8))
        #expect(lines(events) == ["{\"a\":1}", "{\"b\":2}", "{\"c\":3}"], "empty lines skipped, CR dropped")
    }

    @Test func aLastLineWithoutANewlineIsReadAtEndOfFile() {
        var framer = MCPLineFramer()
        #expect(framer.feed(Data("{\"a\":1}".utf8)).isEmpty)
        #expect(lines(framer.finish()) == ["{\"a\":1}"])
        #expect(framer.finish().isEmpty)
    }

    @Test func aLineOverTheCapIsRefusedOnceAndSkipped() {
        var framer = MCPLineFramer(maxLineBytes: 10)
        var events = framer.feed(Data("0123456789AB".utf8))
        events += framer.feed(Data("CDEF".utf8))
        events += framer.feed(Data("GH\n{\"ok\":1}\n".utf8))
        #expect(lines(events) == ["<too long>", "{\"ok\":1}"])
    }

    @Test func aLineOfExactlyTheCapIsKept() {
        var framer = MCPLineFramer(maxLineBytes: 10)
        #expect(lines(framer.feed(Data("0123456789\n".utf8))) == ["0123456789"])
    }

    @Test func anOverlongLineAtEndOfFileIsRefused() {
        var framer = MCPLineFramer(maxLineBytes: 4)
        #expect(lines(framer.feed(Data("123456".utf8))) == ["<too long>"])
        #expect(framer.finish().isEmpty, "already refused")
    }

    @Test func theDefaultCapIsOneMegabyte() {
        #expect(MCPLineFramer.defaultMaxLineBytes == 1_048_576)
        #expect(MCPServer.maxRequestBytes == MCPLineFramer.defaultMaxLineBytes)
    }
}
