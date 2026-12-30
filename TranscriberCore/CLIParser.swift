import Foundation

public enum SplitMode: Equatable {
    /// Force L/R channel split (app convention: L=mic, R=system)
    case split
    /// Force single-stream processing (external recording)
    case noSplit
    /// Prompt the user interactively
    case ask
}

public struct TranscribeOptions {
    public let inputs: [String]
    public let outputDir: String?
    public let format: String
    public let noDiarize: Bool
    public let engine: String?
    public let debug: Bool
    public let splitMode: SplitMode
    /// `--echo-cancel`: cancel the speaker echo in the mic before transcribing it, as the app does
    /// with `mic_echo_cancel` on (#342). Needs two streams (`--split`, or two inputs).
    public var echoCancel: Bool = false
}

public struct SummarizeOptions {
    public let input: String
    public let provider: String?
    public let endpoint: String?
    public let apiKey: String?
    public let model: String?
    public let contextLength: Int?
}

public enum CLICommand {
    case transcribe(TranscribeOptions)
    case rename(String)
    case renameGUI(String)
    case summarize(SummarizeOptions)
    /// Download the diarization + VAD models without a UI. Lets CI (and a headless setup) fetch
    /// what the ground-truth diarization guard needs — without it those tests silently skip, and a
    /// regression that collapses every speaker into one would ship with the suite green.
    /// `--asr` (`includeASR`) also fetches the Parakeet speech model (~500 MB), for a headless
    /// transcription: the memory-fit workflow runs the whole pipeline on a fresh runner.
    case downloadModels(includeASR: Bool)
}

public enum CLIParser {

    /// Every subcommand `parse` accepts. The app enters CLI mode only for these, so this is the one
    /// list: a name the app routed here but the parser rejected (`benchmark`, #299) printed
    /// "Unknown subcommand" instead of launching the GUI.
    public static let subcommands: [String] = [
        "transcribe", "rename", "rename-gui", "summarize", "download-models",
    ]

    public enum ParseError: LocalizedError {
        case missingSubcommand
        case unknownSubcommand(String)
        case missingRequiredArg(String)
        case conflictingFlags(String)
        case unknownOption(String)

        public var errorDescription: String? {
            switch self {
            case .missingSubcommand: return "Usage: Parley <transcribe|rename|rename-gui|summarize|download-models|mcp>"
            case .unknownSubcommand(let cmd): return "Unknown subcommand: \(cmd)"
            case .missingRequiredArg(let arg): return "Missing required argument: \(arg)"
            case .conflictingFlags(let msg): return "Conflicting flags: \(msg)"
            case .unknownOption(let option): return "Unknown option: \(option)"
            }
        }
    }

    public static func parse(_ args: [String]) throws -> CLICommand? {
        guard args.count > 1 else { return nil }

        let subcommand = args[1]
        let rest = Array(args.dropFirst(2))

        switch subcommand {
        case "transcribe":
            return .transcribe(try parseTranscribe(rest))
        case "rename":
            return .rename(try parseRename(rest))
        case "rename-gui":
            return .renameGUI(try parseRename(rest))
        case "summarize":
            return .summarize(try parseSummarize(rest))
        case "download-models":
            return .downloadModels(includeASR: try parseDownloadModels(rest))
        default:
            throw ParseError.unknownSubcommand(subcommand)
        }
    }

    /// `download-models [--asr]`. Anything else is refused, so a mistyped flag never downloads
    /// less than was asked for while looking like it succeeded.
    private static func parseDownloadModels(_ args: [String]) throws -> Bool {
        var includeASR = false
        for arg in args {
            guard arg == "--asr" else { throw ParseError.unknownOption(arg) }
            includeASR = true
        }
        return includeASR
    }

    private static func parseTranscribe(_ args: [String]) throws -> TranscribeOptions {
        var inputs: [String] = []
        var outputDir: String?
        var format = "json"
        var noDiarize = false
        var engine: String?
        var debug = false
        var hasSplit = false
        var hasNoSplit = false
        var echoCancel = false

        var i = 0
        while i < args.count {
            switch args[i] {
            case "-i", "--input":
                i += 1
                guard i < args.count else { throw ParseError.missingRequiredArg("-i") }
                inputs.append(args[i])
            case "--output-dir":
                i += 1
                guard i < args.count else { throw ParseError.missingRequiredArg("--output-dir") }
                outputDir = args[i]
            case "-f", "--format":
                i += 1
                guard i < args.count else { throw ParseError.missingRequiredArg("-f") }
                format = args[i]
            case "--no-diarize":
                noDiarize = true
            case "--engine":
                i += 1
                guard i < args.count else { throw ParseError.missingRequiredArg("--engine") }
                engine = args[i]
            case "--debug":
                debug = true
            case "--split":
                hasSplit = true
            case "--no-split":
                hasNoSplit = true
            case "--echo-cancel":
                echoCancel = true
            default:
                break
            }
            i += 1
        }

        guard !inputs.isEmpty else { throw ParseError.missingRequiredArg("-i") }

        if hasSplit && hasNoSplit {
            throw ParseError.conflictingFlags("--split and --no-split cannot be used together")
        }

        let splitMode: SplitMode
        if hasSplit { splitMode = .split }
        else if hasNoSplit { splitMode = .noSplit }
        else { splitMode = .ask }

        return TranscribeOptions(
            inputs: inputs, outputDir: outputDir, format: format,
            noDiarize: noDiarize, engine: engine, debug: debug,
            splitMode: splitMode, echoCancel: echoCancel
        )
    }

    private static func parseRename(_ args: [String]) throws -> String {
        var input: String?
        var i = 0
        while i < args.count {
            if args[i] == "-i" || args[i] == "--input" {
                i += 1
                guard i < args.count else { throw ParseError.missingRequiredArg("-i") }
                input = args[i]
            }
            i += 1
        }
        guard let input else { throw ParseError.missingRequiredArg("-i") }
        return input
    }

    private static func parseSummarize(_ args: [String]) throws -> SummarizeOptions {
        var input: String?
        var provider: String?
        var endpoint: String?
        var apiKey: String?
        var model: String?
        var contextLength: Int?

        var i = 0
        while i < args.count {
            switch args[i] {
            case "-i", "--input":
                i += 1
                guard i < args.count else { throw ParseError.missingRequiredArg("-i") }
                input = args[i]
            case "--provider":
                i += 1
                guard i < args.count else { throw ParseError.missingRequiredArg("--provider") }
                provider = args[i]
            case "--endpoint":
                i += 1
                guard i < args.count else { throw ParseError.missingRequiredArg("--endpoint") }
                endpoint = args[i]
            case "--api-key":
                i += 1
                guard i < args.count else { throw ParseError.missingRequiredArg("--api-key") }
                apiKey = args[i]
            case "--model":
                i += 1
                guard i < args.count else { throw ParseError.missingRequiredArg("--model") }
                model = args[i]
            case "--context-length":
                i += 1
                guard i < args.count else { throw ParseError.missingRequiredArg("--context-length") }
                contextLength = Int(args[i])
            default:
                break
            }
            i += 1
        }

        guard let input else { throw ParseError.missingRequiredArg("-i") }
        return SummarizeOptions(
            input: input, provider: provider, endpoint: endpoint,
            apiKey: apiKey, model: model, contextLength: contextLength
        )
    }
}
