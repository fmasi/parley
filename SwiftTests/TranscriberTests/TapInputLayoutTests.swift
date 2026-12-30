import Testing
@testable import TranscriberCore

/// Which input the tap's aggregate hands the IOProc, and when Parley refuses to record it.
///
/// The aggregate holds the clock anchor as a sub-device and the tap in its tap list. A sub-device brings every
/// stream it has into the aggregate, in sub-device order (`kAudioAggregateDevicePropertyFullSubDeviceList`), and the
/// IOProc gets one buffer per input stream (`kAudioDevicePropertyStreamConfiguration`). Nothing in the SDK says where
/// the tap's stream sits among them, and a sub-device or sub-tap has no streams of its own to trace one back to. So
/// an anchor with a microphone (a USB headset, a speakerphone, a dock, an audio interface) put a second input stream
/// beside the tap's, and the IOProc took the first by position: possibly that microphone, recorded as the other side,
/// with real audio in it, so nothing alarmed. The rule is by elimination: when the anchor has no input streams,
/// every input stream of the aggregate is the tap's, and there must be exactly one.
@Suite struct TapInputLayoutTests {

    @Test func anchorWithoutInputsAndOneStreamIsTheTap() {
        #expect(TapInputLayout.refusal(anchorInputStreams: 0, aggregateInputStreams: 1) == nil)
    }

    /// The aggregate's streams can be briefly unreadable on a rebuild (#111): the anchor still settles identity,
    /// and the IOProc's buffer check holds the count.
    @Test func anchorWithoutInputsAndStreamsUnreadableStillReads() {
        #expect(TapInputLayout.refusal(anchorInputStreams: 0, aggregateInputStreams: nil) == nil)
        #expect(TapInputLayout.refusal(anchorInputStreams: 0, aggregateInputStreams: 0) == nil)
    }

    /// The finding: a headset or speakerphone clocking the aggregate. Whatever the aggregate reports, the first
    /// stream may be its microphone. Never recorded as the other side.
    @Test(arguments: [nil, 0, 1, 2, 3] as [Int?])
    func anchorWithAMicrophoneIsRefused(aggregate: Int?) {
        #expect(TapInputLayout.refusal(anchorInputStreams: 1, aggregateInputStreams: aggregate) == .anchorHasInputs)
        #expect(TapInputLayout.refusal(anchorInputStreams: 2, aggregateInputStreams: aggregate) == .anchorHasInputs)
    }

    /// An anchor whose streams cannot be read cannot be ruled out: refused, not guessed.
    @Test func anchorInputsUnreadableIsRefused() {
        #expect(TapInputLayout.refusal(anchorInputStreams: nil, aggregateInputStreams: 1) == .anchorInputsUnreadable)
    }

    /// More than one input stream with an anchor that has none: not the layout this code knows. Refused.
    @Test func moreThanOneStreamIsRefused() {
        #expect(TapInputLayout.refusal(anchorInputStreams: 0, aggregateInputStreams: 2) == .extraInputStreams)
    }

    /// How many buffers the tap's one stream fills in the IOProc: one when interleaved (one buffer per stream,
    /// `kAudioDevicePropertyStreamConfiguration`), one per channel if its format were ever non-interleaved.
    @Test func buffersPerTapStream() {
        #expect(TapInputLayout.buffersPerStream(channels: 2, nonInterleaved: false) == 1)
        #expect(TapInputLayout.buffersPerStream(channels: 1, nonInterleaved: false) == 1)
        #expect(TapInputLayout.buffersPerStream(channels: 2, nonInterleaved: true) == 2)
        #expect(TapInputLayout.buffersPerStream(channels: 0, nonInterleaved: true) == 1)
    }

    /// The IOProc's check, a plain integer compare: no more buffers than the tap's stream fills. None is nothing to
    /// read, as before. More means the aggregate's streams changed under the capture (an anchor that grew an input),
    /// and no buffer may be taken as the tap's by position.
    @Test func bufferCountCheck() {
        #expect(TapInputLayout.holdsOnlyTheTap(bufferCount: 1, tapBuffers: 1))
        #expect(TapInputLayout.holdsOnlyTheTap(bufferCount: 0, tapBuffers: 1))
        #expect(!TapInputLayout.holdsOnlyTheTap(bufferCount: 2, tapBuffers: 1))
        #expect(!TapInputLayout.holdsOnlyTheTap(bufferCount: 5, tapBuffers: 1))
        #expect(TapInputLayout.holdsOnlyTheTap(bufferCount: 2, tapBuffers: 2))
        #expect(!TapInputLayout.holdsOnlyTheTap(bufferCount: 3, tapBuffers: 2))
    }

    /// A layout that changes under the capture rebuilds the aggregate (which checks again), at most twice a
    /// session: a device that keeps changing must not rebuild in a loop. The alarm stays up meanwhile.
    @Test func layoutRebuildsAreBounded() {
        #expect(TapInputLayout.maxLayoutRebuilds == 2)
        var latch = TapInputLayout.FaultLatch()
        let first = latch.fault(stopping: false)
        #expect(first == .report(rebuild: true), "the first fault of a build reports and rebuilds")
        let sameBuild = latch.fault(stopping: false)
        #expect(sameBuild == .none, "once per build: the cycles after it are dropped silently")
        #expect(latch.reportedThisBuild)
        latch.newBuild()
        #expect(!latch.reportedThisBuild)
        let second = latch.fault(stopping: false)
        #expect(second == .report(rebuild: true))
        latch.newBuild()
        let third = latch.fault(stopping: false)
        #expect(third == .report(rebuild: false), "reported, but no third rebuild: a device that keeps changing cannot loop")
        latch.newBuild()
        let fourth = latch.fault(stopping: false)
        #expect(fourth == .report(rebuild: false))
        #expect(latch.rebuilds == TapInputLayout.maxLayoutRebuilds)
    }

    /// Stable words in the record (`.diag.jsonl` reason).
    @Test func refusalWords() {
        #expect(TapInputLayout.Refusal.anchorHasInputs.rawValue == "anchor_has_inputs")
        #expect(TapInputLayout.Refusal.anchorInputsUnreadable.rawValue == "anchor_inputs_unreadable")
        #expect(TapInputLayout.Refusal.extraInputStreams.rawValue == "extra_input_streams")
        #expect(TapInputLayout.bufferCountReason == "buffer_count")
    }

    /// What a failed start says: what is wrong and what the user can do.
    @Test func refusalMessageNamesTheFix() {
        let m = TapInputLayout.Refusal.anchorHasInputs.message
        #expect(m.contains("microphone"))
        #expect(m.contains("Connect headphones"))
        for r in [TapInputLayout.Refusal.anchorInputsUnreadable, .extraInputStreams] {
            #expect(!r.message.isEmpty)
            #expect(r.message.contains("other side"))
        }
    }

    /// A refused or changed layout is the other side NOT recorded: it counts against the recording's quality.
    @Test func layoutEventCountsAgainstQuality() {
        #expect(CaptureEventKind.qualityCompromising.contains(.tapStreamLayout))
        #expect(CaptureEventKind.tapStreamLayout.rawValue == "tapStreamLayout")
    }

    /// A stop under way: nothing is reported or rebuilt, and the build's report is still owed.
    @Test func aStoppingSessionNeitherReportsNorRebuilds() {
        var latch = TapInputLayout.FaultLatch()
        let stopping = latch.fault(stopping: true)
        #expect(stopping == .none && !latch.reportedThisBuild && latch.rebuilds == 0)
    }

    /// A refusal while recording says what to do in the alarm, not only in the log: no "start again" mid-session.
    @Test func midSessionRefusalsSayWhatToDo() {
        for refusal in [TapInputLayout.Refusal.anchorHasInputs, .anchorInputsUnreadable, .extraInputStreams] {
            #expect(refusal.alarmMessage.contains("isn’t being recorded"))
            #expect(refusal.alarmMessage.contains("System Settings > Sound"))
            #expect(!refusal.alarmMessage.contains("start again"))
            #expect(refusal.message.contains("start again"))
        }
        #expect(TapInputLayout.Refusal.anchorHasInputs.message.contains("Connect headphones or choose another output"))
        #expect(!TapInputLayout.Refusal.anchorHasInputs.message.contains("speakers"),
                "speakers without a microphone would already have been chosen")
    }
}
