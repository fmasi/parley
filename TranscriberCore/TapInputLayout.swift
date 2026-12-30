import Foundation

/// Which input stream of the tap's aggregate device is the tap, and when Parley refuses to record any of them.
///
/// The aggregate is built from the clock anchor (a sub-device) and the tap (its tap list). Per the SDK headers, a
/// sub-device brings every stream it has into the aggregate, in sub-device order
/// (`kAudioAggregateDevicePropertyFullSubDeviceList`: "the order of the streams of the AudioAggregateDevice"), and the
/// IOProc receives one buffer per input stream (`kAudioDevicePropertyStreamConfiguration`: "This corresponds to what
/// will be passed into the IOProc"). Nothing documents where the tap's input stream sits among the sub-devices' input
/// streams, and an AudioSubDevice or AudioSubTap has no streams of its own to trace one back to its owner. So an
/// anchor with a microphone (a USB headset, a speakerphone, a dock, an audio interface) puts a second input stream
/// beside the tap's, and reading the first buffer by position may record that microphone as the other side: real
/// audio, so no silence check alarms, and the remote side is lost without a word.
///
/// The rule is identity by elimination: when the anchor has no input streams, every input stream of the aggregate is
/// the tap's, and there must be exactly one. `ClockAnchorPolicy` keeps a device with inputs off the clock; this is the
/// check that the aggregate it built holds what that promised, before a frame is recorded, and on every IO cycle.
public enum TapInputLayout {

    /// Why a tap's aggregate is refused. The raw value is the `reason` of the `tapStreamLayout` event.
    public enum Refusal: String, Equatable, Sendable {
        /// The anchor has input streams of its own: one of the aggregate's inputs may be its microphone.
        case anchorHasInputs = "anchor_has_inputs"
        /// The anchor's input streams could not be read, so a microphone cannot be ruled out.
        case anchorInputsUnreadable = "anchor_inputs_unreadable"
        /// The aggregate reports more than one input stream although the anchor has none: not a layout this code
        /// knows, so no stream is taken as the tap's by position.
        case extraInputStreams = "extra_input_streams"

        /// What a start that fails on this says (the helper's "Capture failed: …" reply). An output without a
        /// microphone, the Mac's speakers among them, would already have been chosen to keep time: what is left is
        /// headphones or another output.
        public var message: String {
            switch self {
            case .anchorHasInputs:
                return "The other side can't be recorded while the sound plays through a device that also has a microphone, and no output without one was found to keep time. Connect headphones or choose another output in System Settings > Sound, then start again."
            case .anchorInputsUnreadable:
                return "The other side can't be recorded: the sound output device didn't say whether it has a microphone. Connect headphones or choose another output in System Settings > Sound, then start again."
            case .extraInputStreams:
                return "The other side can't be recorded: the system audio capture came back with more than one input, and Parley can't tell which one is the call. Choose another output in System Settings > Sound, then start again."
            }
        }

        /// What the alarm says when a rebuild during a recording is refused (the output changed under it): the
        /// recording goes on with the microphone, and the user can act now.
        public var alarmMessage: String {
            switch self {
            case .anchorHasInputs:
                return "The other side isn’t being recorded: the sound now plays through a device that also has a microphone, and no output without one was found to keep time. Connect headphones or choose another output in System Settings > Sound."
            case .anchorInputsUnreadable:
                return "The other side isn’t being recorded: the sound output device didn’t say whether it has a microphone. Connect headphones or choose another output in System Settings > Sound."
            case .extraInputStreams:
                return "The other side isn’t being recorded: the system audio capture came back with more than one input, and Parley can’t tell which one is the call. Choose another output in System Settings > Sound."
            }
        }
    }

    /// The check at build time, before the aggregate starts. `anchorInputStreams` is the clock anchor's input stream
    /// count (nil when it could not be read); `aggregateInputStreams` the aggregate's (nil or 0 when not readable yet,
    /// which happens on a rebuild: the anchor settles identity then, and `holdsOnlyTheTap` holds the count per cycle).
    public static func refusal(anchorInputStreams: Int?, aggregateInputStreams: Int?) -> Refusal? {
        guard let anchor = anchorInputStreams else { return .anchorInputsUnreadable }
        if anchor > 0 { return .anchorHasInputs }
        if let aggregate = aggregateInputStreams, aggregate > 1 { return .extraInputStreams }
        return nil
    }

    /// How many buffers the tap's one stream fills in the IOProc: one per stream when interleaved
    /// (`kAudioDevicePropertyStreamConfiguration`: "the list of streams and the number of channels in each stream"),
    /// one per channel should its format ever be non-interleaved. The tap is "a stereo stream"
    /// (`CATapDescription`), so this is 1 in practice; it is derived from the format the build read, never assumed.
    public static func buffersPerStream(channels: Int, nonInterleaved: Bool) -> Int {
        nonInterleaved ? max(1, channels) : 1
    }

    /// The check on every IO cycle, a plain integer compare (nothing allocated, locked or logged): no more buffers
    /// than the tap's stream fills (`tapBuffers`, from `buffersPerStream` at build). None is nothing to read, as
    /// before. More means the aggregate's streams changed under the capture (an anchor that grew an input), and no
    /// buffer may be taken as the tap's by position.
    @inline(__always)
    public static func holdsOnlyTheTap(bufferCount: Int, tapBuffers: Int) -> Bool { bufferCount <= tapBuffers }

    /// The `reason` of the `tapStreamLayout` event the IOProc's check raises.
    public static let bufferCountReason = "buffer_count"

    /// A layout that changes under the capture rebuilds the aggregate (whose build checks again), at most this many
    /// times a session, so a device that keeps changing cannot rebuild in a loop. Its cycles are dropped meanwhile,
    /// and the write-progress alarm ("The other side's audio arrives but can't be recorded") stays up.
    public static let maxLayoutRebuilds = 2

    /// The IOProc's layout fault (`holdsOnlyTheTap` false): reported once per build, and a rebuild asked for at most
    /// `maxLayoutRebuilds` times a session. The helper holds one under its state lock; the IO cycle reads
    /// `reportedThisBuild` (a Bool), and only the first fault of a build calls `fault`.
    public struct FaultLatch: Equatable, Sendable {
        public enum Action: Equatable, Sendable {
            /// Already reported for this build, or the session is stopping.
            case none
            /// Report it; rebuild while the session's rebuilds last.
            case report(rebuild: Bool)
        }

        public private(set) var reportedThisBuild = false
        public private(set) var rebuilds = 0

        public init() {}

        /// A build published its format: its faults are reported again. The session's rebuild count stays.
        public mutating func newBuild() { reportedThisBuild = false }

        public mutating func fault(stopping: Bool) -> Action {
            guard !reportedThisBuild, !stopping else { return .none }
            reportedThisBuild = true
            guard rebuilds < TapInputLayout.maxLayoutRebuilds else { return .report(rebuild: false) }
            rebuilds += 1
            return .report(rebuild: true)
        }
    }
}
