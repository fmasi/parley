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

    /// Review of f3034fb9: a command still running at its bound answers the status word of that moment, per activity.
    static var deadlineAnswers: [String] {
        ParleyActivity.allCases.map { activity in
            let answer = ParleyScriptDecisions.atDeadline(activity: activity, recordingSince: now.addingTimeInterval(-61),
                                                          now: now, shots: 2, marks: 1)
            return "at the bound, \(activity): \(answer.text)"
        }
    }

    @Test func theGrammarMatchesTheGoldenFile() throws {
        let actual = Self.everyResult.map(\.text).joined(separator: "\n") + "\n"
            + Self.deadlineAnswers.joined(separator: "\n") + "\n"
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

    @Test func theBoundAnswersTheStatusNeverARefusal() {
        for activity in ParleyActivity.allCases {
            let answer = ParleyScriptDecisions.atDeadline(activity: activity, recordingSince: Self.now, now: Self.now,
                                                          shots: 0, marks: 0)
            #expect(answer == ParleyScriptDecisions.status(activity: activity, recordingSince: Self.now, now: Self.now,
                                                           shots: 0, marks: 0))
            #expect(!answer.text.hasPrefix("refused"))
            #expect(ParleyScriptResult.isWellFormed(answer.text))
        }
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
            #expect(ParleyScriptDecisions.start(activity: activity, naming: .quick, mandatoryPermissionsMissing: false, launchReady: true, recoveringAtLaunch: false,
                                                lastStartOrStopAt: nil, now: Self.now) == expected[activity], "\(activity)")
        }
        #expect(ParleyScriptDecisions.start(activity: .idle, naming: .ask, mandatoryPermissionsMissing: false, launchReady: true, recoveringAtLaunch: false,
                                            lastStartOrStopAt: nil, now: Self.now) == .openNaming)
        #expect(ParleyScriptDecisions.start(activity: .idle, naming: .quick, mandatoryPermissionsMissing: true, launchReady: true, recoveringAtLaunch: false,
                                            lastStartOrStopAt: nil, now: Self.now) == .answer(.refused(.permissionMissing)))
    }

    /// Review of f3034fb9: an Apple Event start never runs ahead of the launch gate (permissions and the model) or launch
    /// recovery, whatever the naming asked for.
    @Test func startWaitsForTheLaunchGateAndLaunchRecovery() {
        for naming in [ParleyScriptDecisions.Naming.quick, .ask] {
            #expect(ParleyScriptDecisions.start(activity: .idle, naming: naming, mandatoryPermissionsMissing: false,
                                                launchReady: false, recoveringAtLaunch: false, lastStartOrStopAt: nil,
                                                now: Self.now) == .answer(.refused(.permissionMissing)))
            #expect(ParleyScriptDecisions.start(activity: .idle, naming: naming, mandatoryPermissionsMissing: false,
                                                launchReady: true, recoveringAtLaunch: true, lastStartOrStopAt: nil,
                                                now: Self.now) == .answer(.refused(.notIdle)))
        }
    }

    @Test func startAndStopRefuseWithinThreeSecondsOfEither() {
        let recent = Self.now.addingTimeInterval(-2.9)
        #expect(ParleyScriptDecisions.start(activity: .idle, naming: .quick, mandatoryPermissionsMissing: false, launchReady: true, recoveringAtLaunch: false,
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

    /// The shipped dictionary, read as XML (no private loader: CI's macOS must run it too, gotcha 130): every command of the
    /// contract with its code, its `<cocoa class>` declared `@objc` under that name in the app, a text result; `start
    /// recording`'s optional `naming` parameter of the `naming` enumeration, whose enumerators are quick and ask.
    @Test func theShippedDictionaryDeclaresEveryCommandOfTheContract() throws {
        let document = try XMLDocument(contentsOf: Self.root.appendingPathComponent("packaging/Parley.sdef"),
                                       options: [.nodeLoadExternalEntitiesNever])
        let suites = try document.nodes(forXPath: "/dictionary/suite") as? [XMLElement] ?? []
        try #require(suites.count == 1)
        let suite = suites[0]
        #expect(suite.attribute(forName: "code")?.stringValue == ParleyScriptCommands.suiteCode)
        let source = try String(contentsOf: Self.root.appendingPathComponent("TranscriberApp/Scripting/ParleyScriptCommands.swift"),
                                encoding: .utf8)
        let commands = suite.elements(forName: "command")
        #expect(commands.map { $0.attribute(forName: "code")?.stringValue } == ParleyScriptCommands.commands.map(\.code))
        for (element, command) in zip(commands, ParleyScriptCommands.commands) {
            #expect(element.attribute(forName: "name")?.stringValue == command.name)
            let cocoa = element.elements(forName: "cocoa").first?.attribute(forName: "class")?.stringValue
            #expect(cocoa == command.className, "\(command.name)")
            #expect(source.contains("@objc(\(command.className))\nfinal class \(command.className): ParleyScriptCommand"),
                    "\(command.className) is declared under its Objective-C name")
            #expect(element.elements(forName: "result").first?.attribute(forName: "type")?.stringValue == "text")
        }
        #expect(source.contains("class ParleyScriptCommand: NSScriptCommand"))
        let start = try #require(commands.first { $0.attribute(forName: "code")?.stringValue == "PRLYstrt" })
        let parameter = try #require(start.elements(forName: "parameter").first)
        #expect(parameter.attribute(forName: "name")?.stringValue == "naming")
        #expect(parameter.attribute(forName: "code")?.stringValue == ParleyScriptCommands.namingParameterCode)
        #expect(parameter.attribute(forName: "type")?.stringValue == "naming")
        #expect(parameter.attribute(forName: "optional")?.stringValue == "yes")
        #expect(parameter.elements(forName: "cocoa").first?.attribute(forName: "key")?.stringValue == "naming")
        let enumeration = try #require(suite.elements(forName: "enumeration").first)
        #expect(enumeration.attribute(forName: "name")?.stringValue == "naming")
        #expect(enumeration.elements(forName: "enumerator").map {
            [$0.attribute(forName: "name")?.stringValue ?? "", $0.attribute(forName: "code")?.stringValue ?? ""]
        } == ParleyScriptCommands.namingEnumerators.map { [$0.name, $0.code] })
        #expect(ParleyScriptSender.naming(code: ParleyScriptSender.fourCharCode("PRna")) == .ask)
        #expect(ParleyScriptSender.naming(code: ParleyScriptSender.fourCharCode("PRnq")) == .quick)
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
