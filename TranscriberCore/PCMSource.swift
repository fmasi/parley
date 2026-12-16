import AVFoundation
import CoreMedia
import Foundation

/// The reading side of a decode into 16-bit PCM, behind a seam: an `AVAssetReader` in the app, a fake in the tests, so a
/// reader that will not start, or stops part-way, is tested without a damaged file. Used by the import's mono extraction
/// and by `AudioSourceResolver`'s archive split: neither may take a decode that stopped short for the whole file.
struct PCMSource {
    /// Starts reading. False: the reader refused; `failure()` says why.
    let start: () -> Bool
    /// The next buffer's interleaved samples; nil once the stream ended — or stopped, which only `failure()` tells.
    let next: () throws -> [Int16]?
    /// Why reading stopped short of the end, read once `next` returned nil (or `start` false); nil when it completed.
    let failure: () -> String?

    /// What an `AVAssetReader` delivers through `output` (already added to it, its settings 16-bit interleaved PCM).
    static func reading(_ reader: AVAssetReader, _ output: AVAssetReaderOutput) -> PCMSource {
        PCMSource(
            start: { reader.startReading() },
            next: {
                while let buffer = output.copyNextSampleBuffer() {
                    guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
                    let length = CMBlockBufferGetDataLength(block)
                    guard length >= MemoryLayout<Int16>.size else { continue }
                    var samples = [Int16](repeating: 0, count: length / MemoryLayout<Int16>.size)
                    let status = samples.withUnsafeMutableBytes { raw in
                        CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: raw.count, destination: raw.baseAddress!)
                    }
                    guard status == kCMBlockBufferNoErr else { throw PCMSourceError.copyFailed(status) }
                    return samples
                }
                return nil
            },
            failure: {
                // Only `.completed` read the whole file: `.failed`, `.cancelled` and a reader that never started all stopped short.
                reader.status == .completed ? nil
                    : (reader.error?.localizedDescription ?? "decoding stopped before the end (reader status \(reader.status.rawValue))")
            })
    }
}

enum PCMSourceError: Error, LocalizedError {
    case copyFailed(OSStatus)
    var errorDescription: String? {
        switch self {
        case .copyFailed(let status): return "a decoded buffer could not be read (\(status))"
        }
    }
}
