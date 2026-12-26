import Foundation
import Testing
@testable import TranscriberCore

/// Parley's Apple Events (#209, spec §3.7): the result grammar (golden), every command over every activity, the
/// debounces, and the config keys of the screenshots.
struct ParleyScriptResultTests {
    static let now = Date(timeIntervalSince1970: 2_000_000)

    /// Every result the commands can answer, once each: a change is a red diff a reviewer approves.
    ///     UPDATE_GOLDEN=1 bash scripts/swift-test.sh ParleyScriptResultTests
    static var everyResult: [ParleyScriptResult] {
        [.taken(3), .marked(2), .started, .naming, .alreadyRecording, .stopped, .notRecording,
         .status(.idle), .status(.starting), .status(.recording(seconds: 1923, shots: 3, marks: 1)), .status(.stopping),
         .status(.transcribing), .status(.importing)] + ParleyScriptReason.allCases.map { .refused($0) }
    }

    static var goldenURL: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("fixtures/parley-script-results.golden.txt")
    }

    @Test func theGrammarMatchesTheGoldenFile() throws {
        let actual = Self.everyResult.map(\.text).joined(separator: "\n") + "\n"
        if ProcessInfo.processInfo.environment["UPDATE_GOLDEN"] == "1" { try Data(actual.utf8).write(to: Self.goldenURL) }
        #expect(actual == (try String(contentsOf: Self.goldenURL, encoding: .utf8)))
    }

    @Test func everyResultIsOneLineOfFixedWordsAndIntegers() {
        for result in Self.everyResult {
            #expect(ParleyScriptResult.isWellFormed(result.text), "\(result.text)")
            #expect(!result.text.contains("\n"))
        }
        #expect(!ParleyScriptResult.isWellFormed("taken 3 Zoom"))
        #expect(!ParleyScriptResult.isWellFormed("refused because"))
        #expect(!ParleyScriptResult.isWellFormed("recording 1 2"))
        #expect(!ParleyScriptResult.isWellFormed("started /Users/x"))
    }

    @Test func everyScreenshotReasonIsAScriptReason() {
        for reason in ScreenshotRefusalReason.allCases {
            #expect(ParleyScriptReason(reason).rawValue == reason.rawValue)
        }
        #expect(ParleyScriptDecisions.screenshot(.taken(4)) == .taken(4))
        #expect(ParleyScriptDecisions.screenshot(.refused(.atCap)).text == "refused at_cap")
    }

    @Test func theCommandCodesAreTheContracts() {
        #expect(ParleyScriptCommands.commands.map(\.code) == ["PRLYshot", "PRLYmark", "PRLYstrt", "PRLYstop", "PRLYstat"])
        #expect(ParleyScriptCommands.commands.map(\.name)
                == ["take screenshot", "mark moment", "start recording", "stop recording", "get status"])
    }
}

struct ParleyScriptDecisionTests {
    static let now = Date(timeIntervalSince1970: 2_000_000)

    @Test func startOverEveryActivity() {
        let expected: [ParleyActivity: ParleyScriptDecisions.StartAction] = [
            .idle: .quickStart, .importing: .quickStart, .naming: .answer(.refused(.namingOpen)),
            .starting: .answer(.refused(.starting)), .recording: .answer(.alreadyRecording),
            .stopping: .answer(.refused(.stopping)), .transcribing: .answer(.refused(.transcribing)),
        ]
        for activity in ParleyActivity.allCases {
            #expect(ParleyScriptDecisions.start(activity: activity, naming: .quick, mandatoryPermissionsMissing: false,
                                                lastStartOrStopAt: nil, now: Self.now) == expected[activity], "\(activity)")
        }
        #expect(ParleyScriptDecisions.start(activity: .idle, naming: .ask, mandatoryPermissionsMissing: false,
                                            lastStartOrStopAt: nil, now: Self.now) == .openNaming)
        #expect(ParleyScriptDecisions.start(activity: .idle, naming: .quick, mandatoryPermissionsMissing: true,
                                            lastStartOrStopAt: nil, now: Self.now) == .answer(.refused(.permissionMissing)))
    }

    @Test func startAndStopRefuseWithinThreeSecondsOfEither() {
        let recent = Self.now.addingTimeInterval(-2.9)
        #expect(ParleyScriptDecisions.start(activity: .idle, naming: .quick, mandatoryPermissionsMissing: false,
                                            lastStartOrStopAt: recent, now: Self.now) == .answer(.refused(.tooSoon)))
        #expect(ParleyScriptDecisions.stop(activity: .recording, lastStartOrStopAt: recent, now: Self.now)
                == .answer(.refused(.tooSoon)))
        #expect(ParleyScriptDecisions.stop(activity: .recording, lastStartOrStopAt: Self.now.addingTimeInterval(-3),
                                           now: Self.now) == .stop)
    }

    @Test func stopOverEveryActivity() {
        let expected: [ParleyActivity: ParleyScriptDecisions.StopAction] = [
            .idle: .answer(.notRecording), .naming: .answer(.notRecording), .importing: .answer(.notRecording),
            .transcribing: .answer(.notRecording), .starting: .answer(.refused(.starting)),
            .stopping: .answer(.refused(.stopping)), .recording: .stop,
        ]
        for activity in ParleyActivity.allCases {
            #expect(ParleyScriptDecisions.stop(activity: activity, lastStartOrStopAt: nil, now: Self.now) == expected[activity],
                    "\(activity)")
        }
    }

    @Test func markOnlyWhileRecordingAndDebounced() {
        #expect(ParleyScriptDecisions.mark(activity: .recording, marksSoFar: 1, lastMarkAt: nil, now: Self.now) == .mark(2))
        #expect(ParleyScriptDecisions.mark(activity: .recording, marksSoFar: 1, lastMarkAt: Self.now.addingTimeInterval(-0.5),
                                           now: Self.now) == .answer(.refused(.tooSoon)))
        for activity in ParleyActivity.allCases where activity != .recording {
            guard case .answer(.refused) = ParleyScriptDecisions.mark(activity: activity, marksSoFar: 0, lastMarkAt: nil,
                                                                      now: Self.now) else {
                Issue.record("\(activity) marked"); continue
            }
        }
    }

    @Test func statusHasNoSideEffectAndSaysOnlyCounts() {
        #expect(ParleyScriptDecisions.status(activity: .recording, recordingSince: Self.now.addingTimeInterval(-61.9),
                                             now: Self.now, shots: 3, marks: 1).text == "recording 61 3 1")
        #expect(ParleyScriptDecisions.status(activity: .naming, recordingSince: nil, now: Self.now, shots: 0, marks: 0).text
                == "idle")
        for activity in ParleyActivity.allCases {
            let text = ParleyScriptDecisions.status(activity: activity, recordingSince: Self.now, now: Self.now, shots: 0,
                                                    marks: 0).text
            #expect(ParleyScriptResult.isWellFormed(text), "\(text)")
        }
    }
}

struct ScreenshotConfigTests {
    static func decode(_ json: String) throws -> Config {
        var base = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Config.default)) as! [String: Any]
        for key in ["screenshots", "screenshot_shortcut", "screenshot_max_long_edge", "screenshot_quality",
                    "screenshot_max_per_recording", "screenshot_permission_offered"] { base[key] = nil }
        let extra = try JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
        base.merge(extra) { $1 }
        return try JSONDecoder().decode(Config.self, from: JSONSerialization.data(withJSONObject: base))
    }

    @Test func theFeatureIsOnByDefaultAndOnlyOffTurnsItOff() throws {
        #expect(Config.default.screenshots == .on)
        #expect(try Self.decode("{}").screenshots == .on)
        #expect(try Self.decode(#"{"screenshots": "off"}"#).screenshots == .off)
        #expect(try Self.decode(#"{"screenshots": "maybe"}"#).screenshots == .on)
        #expect(try Self.decode(#"{"screenshots": false}"#).screenshots == .on, "a wrong type never fails the config")
    }

    @Test func theSizesAreClampedAndAWrongTypeIsTheDefault() throws {
        let config = try Self.decode(#"{"screenshot_max_long_edge": 99999, "screenshot_quality": 0.01, "screenshot_max_per_recording": 0}"#)
        #expect(config.resolvedScreenshotMaxLongEdge == 5120)
        #expect(config.resolvedScreenshotQuality == 0.3)
        #expect(config.resolvedScreenshotMaxPerRecording == 1)
        let wrong = try Self.decode(#"{"screenshot_max_long_edge": "big", "screenshot_quality": "x", "screenshot_shortcut": 7, "screenshot_permission_offered": "yes"}"#)
        #expect(wrong.resolvedScreenshotMaxLongEdge == 2560)
        #expect(wrong.resolvedScreenshotQuality == 0.55)
        #expect(wrong.resolvedScreenshotShortcut == .default)
        #expect(wrong.screenshotPermissionOffered == false)
        #expect(Config.default.resolvedScreenshotMaxPerRecording == 500)
    }

    @Test func theShortcutRoundTrips() throws {
        var config = Config.default
        config.screenshotShortcut = "ctrl+cmd+9"
        config.screenshotPermissionOffered = true
        let back = try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(config))
        #expect(back.resolvedScreenshotShortcut.displayString == "⌃⌘9")
        #expect(back.screenshotPermissionOffered)
    }
}

struct ParleyScriptSenderTests {
    @Test func anAppSenderIsItsOwnBundleID() {
        #expect(ParleyScriptSender.bundleID(pid: 10, bundleOf: { $0 == 10 ? "com.logi.plugin" : nil },
                                            responsible: { _ in nil }, parent: { _ in nil }) == "com.logi.plugin")
    }

    @Test func osascriptFallsBackToTheResponsibleAppThenItsAncestors() {
        let bundles: [Int32: String] = [30: "com.apple.Terminal"]
        #expect(ParleyScriptSender.bundleID(pid: 10, bundleOf: { bundles[$0] }, responsible: { _ in 30 },
                                            parent: { _ in nil }) == "com.apple.Terminal")
        let parents: [Int32: Int32] = [10: 20, 20: 30, 30: 1]
        #expect(ParleyScriptSender.bundleID(pid: 10, bundleOf: { bundles[$0] }, responsible: { _ in nil },
                                            parent: { parents[$0] }) == "com.apple.Terminal")
    }

    @Test func noBundleAnywhereIsUnknownNeverAFailure() {
        let loop: [Int32: Int32] = [10: 10]
        #expect(ParleyScriptSender.bundleID(pid: 10, bundleOf: { _ in nil }, responsible: { $0 }, parent: { loop[$0] })
                == "unknown")
        #expect(ParleyScriptSender.bundleID(pid: nil, bundleOf: { _ in "x" }, responsible: { _ in nil }, parent: { _ in nil })
                == "unknown")
    }

    @Test func theNamingCodesResolve() {
        #expect(ParleyScriptSender.fourCharCode("PRna") == 0x5052_6E61)
        #expect(ParleyScriptSender.naming(code: 0x5052_6E61) == .ask)
        #expect(ParleyScriptSender.naming(code: 0x5052_6E71) == .quick)
        #expect(ParleyScriptSender.naming(code: nil) == .quick)
    }
}

/// The dictionary the app ships (`packaging/Parley.sdef`, §3.7) against the contract: Cocoa scripting loads it from a
/// bundle, every command resolves by its code to its class, the `naming` enumeration and parameter resolve, and the app
/// declares each class under the name the sdef gives. The Info.plist names the sdef.
struct ParleySdefTests {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    @Test func cocoaScriptingResolvesEveryCommandOfTheShippedDictionary() throws {
        let bundleURL = FileManager.default.temporaryDirectory.appendingPathComponent("sdef-\(UUID().uuidString).bundle")
        let resources = bundleURL.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bundleURL) }
        try FileManager.default.copyItem(at: Self.root.appendingPathComponent("packaging/Parley.sdef"),
                                         to: resources.appendingPathComponent("Parley.sdef"))
        let plist: [String: Any] = ["CFBundleIdentifier": "eu.fmasi.parley.sdef-test-\(UUID().uuidString)",
                                    "CFBundlePackageType": "BNDL", "OSAScriptingDefinition": "Parley.sdef",
                                    "NSAppleScriptEnabled": true]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: bundleURL.appendingPathComponent("Contents/Info.plist"))
        let bundle = try #require(Bundle(url: bundleURL))
        let registry = NSScriptSuiteRegistry.shared()
        // The app's own launch reads the sdef the Info.plist names; outside an app, Foundation's sdef loader is reached
        // by its selector (test only). Present on every macOS Parley supports; a missing one fails here by name.
        let loader = NSSelectorFromString("_loadSuitesFromSDEFData:bundle:")
        try #require(registry.responds(to: loader), "Foundation's sdef loader is gone")
        let sdef = try Data(contentsOf: resources.appendingPathComponent("Parley.sdef")) as NSData
        _ = registry.perform(loader, with: sdef, with: bundle)
        #expect(registry.suiteNames.contains("Parley Suite"))

        let suite = ParleyScriptSender.fourCharCode(ParleyScriptCommands.suiteCode)
        let source = try String(contentsOf: Self.root.appendingPathComponent("TranscriberApp/Scripting/ParleyScriptCommands.swift"),
                                encoding: .utf8)
        for command in ParleyScriptCommands.commands {
            let code = ParleyScriptSender.fourCharCode(String(command.code.dropFirst(4)))
            let description = try #require(registry.commandDescription(withAppleEventClass: suite, andAppleEventCode: code),
                                           "\(command.name)")
            #expect(description.commandName == command.name)
            #expect(source.contains("@objc(\(description.commandClassName))"), "\(description.commandClassName) is declared")
            #expect(description.returnType == "text", "\(command.name) answers text")
        }
        let start = try #require(registry.commandDescription(withAppleEventClass: suite,
                                                              andAppleEventCode: ParleyScriptSender.fourCharCode("strt")))
        #expect(start.argumentNames.contains("naming"))
        #expect(start.appleEventCodeForArgument(withName: "naming") == ParleyScriptSender.fourCharCode("PRnm"))
        #expect(start.isOptionalArgument(withName: "naming"))
        #expect(start.typeForArgument(withName: "naming") == "naming")
    }

    @Test func theInfoPlistNamesTheDictionary() throws {
        let data = try Data(contentsOf: Self.root.appendingPathComponent("packaging/Info.plist"))
        let plist = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["OSAScriptingDefinition"] as? String == "Parley.sdef")
        #expect(plist["NSAppleScriptEnabled"] as? Bool == true)
        let packaging = try String(contentsOf: Self.root.appendingPathComponent("package_app.sh"), encoding: .utf8)
        #expect(packaging.contains("packaging/Parley.sdef"))
    }

    @Test func theDictionaryHoldsOnlyTheContract() throws {
        let sdef = try String(contentsOf: Self.root.appendingPathComponent("packaging/Parley.sdef"), encoding: .utf8)
        #expect(sdef.components(separatedBy: "<suite ").count == 2, "one suite, no standard suite")
        #expect(sdef.components(separatedBy: "<command ").count == ParleyScriptCommands.commands.count + 1)
        for code in ["PRnm", "PRnq", "PRna"] { #expect(sdef.contains("code=\"\(code)\"")) }
        #expect(!sdef.contains("<class "), "no object model: nothing of the meeting can be addressed")
    }
}
