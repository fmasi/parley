import Foundation
import Testing
@testable import TranscriberCore

/// The on-device model's errors, read by enum case name (zero-setup summaries, §4.1): macOS 26 throws
/// `LanguageModelSession.GenerationError`, macOS 27 `LanguageModelError` and friends, which the 26 SDK
/// does not have. These stand-ins carry the SDKs' case names and payload shapes.
@Suite struct OnDeviceModelFailureTests {

    /// macOS 26's `LanguageModelSession.GenerationError` (every case carries a context).
    enum GenerationErrorShape: Error {
        case exceededContextWindowSize(String)
        case assetsUnavailable(String)
        case guardrailViolation(String)
        case unsupportedGuide(String)
        case unsupportedLanguageOrLocale(String)
        case decodingFailure(String)
        case rateLimited(String)
        case concurrentRequests(String)
        case refusal(String, String)
    }

    /// macOS 27's `LanguageModelError`, `SystemLanguageModel.Error` and `LanguageModelSession.Error`.
    enum LanguageModelErrorShape: Error {
        case contextSizeExceeded(Int)
        case rateLimited(Int)
        case guardrailViolation(Int)
        case refusal(Int)
        case unsupportedCapability(Int)
        case unsupportedTranscriptContent(Int)
        case unsupportedGenerationGuide(Int)
        case unsupportedLanguageOrLocale(Int)
        case timeout(Int)
        case assetsUnavailable(Int)
        case concurrentRequests
        case transcriptMutationWhileResponding
    }

    @Test(arguments: [
        (GenerationErrorShape.exceededContextWindowSize("c"), OnDeviceModelFailure.contextExceeded),
        (.assetsUnavailable("c"), .assetsUnavailable),
        (.guardrailViolation("c"), .guardrail),
        (.unsupportedGuide("c"), .undecodable),
        (.unsupportedLanguageOrLocale("c"), .unsupportedLanguage),
        (.decodingFailure("c"), .undecodable),
        (.rateLimited("c"), .rateLimited),
        (.concurrentRequests("c"), .concurrent),
        (.refusal("r", "c"), .refusal),
    ])
    func everyMacOS26CaseIsClassified(error: GenerationErrorShape, expected: OnDeviceModelFailure) {
        #expect(OnDeviceModelFailure.classify(error) == expected)
    }

    @Test(arguments: [
        (LanguageModelErrorShape.contextSizeExceeded(1), OnDeviceModelFailure.contextExceeded),
        (.rateLimited(1), .rateLimited),
        (.guardrailViolation(1), .guardrail),
        (.refusal(1), .refusal),
        (.unsupportedCapability(1), .other),
        (.unsupportedTranscriptContent(1), .other),
        (.unsupportedGenerationGuide(1), .undecodable),
        (.unsupportedLanguageOrLocale(1), .unsupportedLanguage),
        (.timeout(1), .other),
        (.assetsUnavailable(1), .assetsUnavailable),
        (.concurrentRequests, .concurrent),
        (.transcriptMutationWhileResponding, .other),
    ])
    func everyMacOS27CaseIsClassified(error: LanguageModelErrorShape, expected: OnDeviceModelFailure) {
        #expect(OnDeviceModelFailure.classify(error) == expected)
    }

    @Test func anUnrelatedErrorIsOther() {
        #expect(OnDeviceModelFailure.classify(URLError(.timedOut)) == .other)
        #expect(OnDeviceModelFailure.classify(caseName: "") == .other)
        #expect(OnDeviceModelFailure.classify(caseName: "somethingNew") == .other)
    }

    @Test func aFailureClassifiesAsItself() {
        for failure in OnDeviceModelFailure.allCases {
            #expect(OnDeviceModelFailure.classify(failure) == failure)
        }
    }

    @Test func onlyRateLimitsConcurrencyAndMissingAssetsAreTransient() {
        let transient = OnDeviceModelFailure.allCases.filter(\.isTransient)
        #expect(Set(transient) == [.rateLimited, .concurrent, .assetsUnavailable])
    }
}
