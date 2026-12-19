import Foundation
@testable import TranscriberCore

extension AudioDecode {
    /// A whole file as 16 kHz mono: the production streamed append (`appendMono16kHzFloat`) into an empty buffer. The
    /// app never decodes a file whole on its own (re-detect appends each chunk into its channel); the tests do.
    static func mono16kHzFloat(contentsOf url: URL) throws -> [Float] {
        var samples: [Float] = []
        try appendMono16kHzFloat(contentsOf: url, to: &samples)
        return samples
    }
}
