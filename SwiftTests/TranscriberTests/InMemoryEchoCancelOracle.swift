import Foundation
@testable import TranscriberCore

/// The canceller over samples already in memory: what re-detect ran on an archive's whole decoded channels until it
/// streamed (#342, the file path since). Kept in the tests only, as the oracle the file path is pinned to
/// (`MicEchoCancellationTests`, `RedetectStreamedDecodeTests`): the delay estimated over the whole clip first (#361),
/// then the stream a block at a time, the guard over the whole clip. A reference shorter than the mic counts as
/// silence past its end; a longer one is cut to the mic.
extension LocalVQEMicEchoCanceller {
    func cancelEcho(microphone mic: [Float], reference: [Float]) throws -> (samples: [Float], framesReverted: Int) {
        let rate = LocalVQEEchoCanceller.sampleRate
        let canceller = try LocalVQEEchoCanceller(assetsDirectory: assetsDirectory)
        let block = Self.blockSeconds * rate
        let estimate = LocalVQEEchoCanceller.DelayEstimate(canceller)
        try mic.withUnsafeBufferPointer { m in
            try reference.withUnsafeBufferPointer { r in
                var offset = 0
                while offset < m.count {
                    let n = min(block, m.count - offset)
                    let refBlock = Self.referenceBlock(r, from: offset, count: n)
                    try refBlock.withUnsafeBufferPointer { rb in
                        try estimate.push(microphone: UnsafeBufferPointer(rebasing: m[offset..<(offset + n)]), reference: rb)
                    }
                    offset += n
                }
            }
        }
        let stream = try LocalVQEEchoCanceller.Stream(canceller, delay: estimate)
        let frame = NearEndGuard.frameLength(sampleRate: rate, parameters: guardParameters)
        var micLevels = NearEndGuard.Frames(frame: frame), refLevels = micLevels
        var cleaned = [Float]()
        cleaned.reserveCapacity(mic.count)
        try mic.withUnsafeBufferPointer { m in
            try reference.withUnsafeBufferPointer { r in
                var offset = 0
                while offset < m.count {
                    let n = min(block, m.count - offset)
                    let micBlock = UnsafeBufferPointer(rebasing: m[offset..<(offset + n)])
                    let refBlock = Self.referenceBlock(r, from: offset, count: n)
                    try refBlock.withUnsafeBufferPointer { rb in
                        micLevels.add(micBlock); refLevels.add(rb)
                        cleaned.append(contentsOf: try stream.push(microphone: micBlock, reference: rb))
                    }
                    offset += n
                }
            }
        }
        cleaned.append(contentsOf: try stream.finish())
        let frames = (mic.count + frame - 1) / frame
        var cleanLevels = NearEndGuard.Frames(frame: frame)
        cleaned.withUnsafeBufferPointer { cleanLevels.add($0) }
        let mask = NearEndGuard.revertMask(micDB: micLevels.levels(frames: frames), cleanDB: cleanLevels.levels(frames: frames),
                                           refDB: refLevels.levels(frames: frames), parameters: guardParameters)
        let blend = NearEndGuard.Blend(mask: mask, frame: frame, count: mic.count, sampleRate: rate, parameters: guardParameters)
        if blend.revertedFrames > 0 { blend.apply(microphone: mic[...], to: &cleaned[...], from: 0) }
        return (cleaned, blend.revertedFrames)
    }

    /// The reference cut to the mic, and silence past its own end.
    private static func referenceBlock(_ reference: UnsafeBufferPointer<Float>, from offset: Int, count n: Int) -> [Float] {
        let available = max(0, min(n, reference.count - offset))
        var block = available > 0 ? Array(reference[offset..<(offset + available)]) : []
        if available < n { block.append(contentsOf: repeatElement(0, count: n - available)) }
        return block
    }
}
