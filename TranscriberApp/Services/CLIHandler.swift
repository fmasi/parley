import AppKit
import Foundation
import os
import TranscriberCore

enum CLIHandler {

    static func run() -> Never {
        let args = CommandLine.arguments

        let command: CLICommand
        do {
            guard let parsed = try CLIParser.parse(args) else {
                printUsage()
                exit(1)
            }
            command = parsed
        } catch {
            // Say what was wrong (an unknown option, a missing argument) before the usage, not the usage alone.
            fputs("Error: \(error.localizedDescription)\n\n", stderr)
            printUsage()
            exit(1)
        }

        // rename-gui needs NSApplication for the NSPanel to be interactive
        if case .renameGUI(let path) = command {
            let app = NSApplication.shared
            app.setActivationPolicy(.regular)
            Task { @MainActor in
                do {
                    try await handleRenameGUI(path)
                } catch {
                    fputs("Error: \(error.localizedDescription)\n", stderr)
                }
                exit(0)
            }
            app.run()
            exit(0)
        }

        // Use MainActor task + RunLoop to avoid deadlock — TranscriptionRunner is @MainActor,
        // so DispatchSemaphore.wait() on the main thread would block the actor hop.
        var finished = false
        var exitCode: Int32 = 0

        Task { @MainActor in
            do {
                switch command {
                case .transcribe(let opts):
                    try await handleTranscribe(opts)
                case .rename(let path):
                    try handleRename(path)
                case .renameGUI:
                    break  // handled above, before semaphore
                case .summarize(let opts):
                    try await handleSummarize(opts)
                case .downloadModels(let includeASR):
                    try await handleDownloadModels(includeASR: includeASR)
                }
            } catch {
                fputs("Error: \(error.localizedDescription)\n", stderr)
                exitCode = 1
            }
            finished = true
        }

        while !finished {
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.1))
        }
        exit(exitCode)
    }

    private static func handleTranscribe(_ opts: TranscribeOptions) async throws {
        // Spawn log stream for --debug (streams unified logs to stderr alongside normal output).
        // If the subprocess fails to launch (binary missing, sandbox denial, …) we degrade
        // gracefully: warn and continue without the debug stream rather than crashing (#62).
        var logProcess: Process?
        if opts.debug {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/log")
            proc.arguments = [
                "stream", "--level", "debug", "--style", "compact",
                "--predicate", "subsystem == \"eu.fmasi.parley\""
            ]
            proc.standardOutput = FileHandle.standardError
            do {
                try proc.run()
                logProcess = proc
            } catch {
                // Leave logProcess nil so teardown never terminates an unlaunched Process.
                fputs("Warning: --debug log stream unavailable: \(error.localizedDescription)\n", stderr)
                Logger.transcription.warning("--debug: failed to launch /usr/bin/log: \(error.localizedDescription, privacy: .private)")
            }
        }
        // Only terminate a process that actually launched and is still running (#62).
        defer {
            if let logProcess, logProcess.isRunning {
                logProcess.terminate()
            }
        }

        let config = ConfigManager.shared.config

        // Validate inputs exist
        let inputURLs = opts.inputs.map { URL(fileURLWithPath: $0) }
        for url in inputURLs {
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw CLIError.fileNotFound(url.path)
            }
        }

        let outputDir: URL
        if let output = opts.outputDir {
            outputDir = URL(fileURLWithPath: output)
        } else {
            outputDir = inputURLs[0].deletingLastPathComponent()
        }
        // #246: before any work, so a missing --output-dir is created (and an impossible one is
        // refused by name) up front rather than after the whole transcription, at the write.
        try OutputDirectory.ensureExists(outputDir)

        // Resolve stereo channel handling for single-file AAC input
        let systemAudio: URL
        let micAudio: URL?
        let isSingleStereoAac = inputURLs.count == 1
            && inputURLs[0].pathExtension.lowercased() == "m4a"

        if isSingleStereoAac {
            let shouldSplit: Bool
            switch opts.splitMode {
            case .split:
                shouldSplit = true
            case .noSplit:
                shouldSplit = false
            case .ask:
                shouldSplit = promptForStereoHandling()
            }

            // Splitting a MONO file is meaningless: the resolver upmixes to 2 channels, so L and R
            // are identical and the speaker is transcribed as both sides of the conversation — then
            // echo dedup fights itself over the duplicate. Check the real channel count rather than
            // trusting the extension.
            let channelCount = try? await AudioSourceResolver.channelCount(of: inputURLs[0])
            if shouldSplit, let channelCount, channelCount < 2 {
                fputs("""
                Refusing --split: '\(inputURLs[0].lastPathComponent)' is mono (\(channelCount) channel).
                Splitting it would duplicate the same audio into both the local and remote streams.
                Re-run without --split (or with --no-split) to transcribe it as a single stream.

                """, stderr)
                // exit(1) like every other CLI error path — exit code 2 means permission denied.
                exit(1)
            }

            if shouldSplit {
                let split = try await AudioSourceResolver.splitChannels(
                    stereoAac: inputURLs[0], outputDirectory: outputDir
                )
                systemAudio = split.remote
                micAudio = split.local
            } else {
                systemAudio = inputURLs[0]
                micAudio = nil
            }
        } else {
            systemAudio = inputURLs[0]
            micAudio = inputURLs.count > 1 ? inputURLs[1] : nil
        }

        let runner = await TranscriptionRunner()
        if opts.noDiarize {
            await runner.disableDiarization()
        }

        var runConfig = config
        if let engineStr = opts.engine, let engineID = EngineID(rawValue: engineStr) {
            runConfig.engine = engineID
        }
        runConfig.outputFormat = opts.format

        var echoCancel = MicEchoCancelSetup.off
        if opts.echoCancel {
            guard micAudio != nil else {
                fputs("--echo-cancel needs two streams: use --split on an app recording, or give the system and mic files.\n", stderr)
                exit(1)
            }
            guard let canceller = LocalVQEMicEchoCanceller.bundled() else {
                fputs("--echo-cancel: this build does not carry the echo canceller's model.\n", stderr)
                exit(1)
            }
            echoCancel = .on(canceller)
        }

        let result = try await runner.run(
            systemAudio: systemAudio,
            micAudio: micAudio,
            outputDirectory: outputDir,
            config: runConfig,
            micEchoCancel: echoCancel,
            keepInputs: true
        )

        print("Output saved to: \(result.jsonPath.path)")
    }

    /// Fetch the diarization + VAD models with no UI (~23 MB). Exists so CI can actually RUN the
    /// ground-truth diarization guard: without the models those tests skip, the suite reports green,
    /// and a regression that collapses every speaker into one ships unnoticed — which is exactly how
    /// the original bug survived for months. `--asr` also fetches the Parakeet speech model (~500 MB),
    /// so a fresh machine can run `transcribe` headless (.github/workflows/memory-fit.yml).
    private static func handleDownloadModels(includeASR: Bool) async throws {
        if FluidAudioDiarizer.isFullyReady() {
            print("Diarization + VAD models already present.")
        } else {
            print("Downloading diarization + VAD models...")
            try await FluidAudioDiarizer.preDownloadModels()
            guard FluidAudioDiarizer.isFullyReady() else {
                fputs("Error: model download completed but models are still not cached\n", stderr)
                exit(1)
            }
        }
        if includeASR {
            if FluidAudioEngine.isModelCached() {
                print("Speech model (Parakeet) already present.")
            } else {
                print("Downloading the speech model (Parakeet)...")
                try await FluidAudioEngine.preDownloadModel()
                guard FluidAudioEngine.isModelCached() else {
                    fputs("Error: speech model download completed but the model is still not cached\n", stderr)
                    exit(1)
                }
            }
        }
        print("Done.")
    }

    private static func handleRename(_ jsonPathStr: String) throws {
        let jsonPath = URL(fileURLWithPath: jsonPathStr)
        guard FileManager.default.fileExists(atPath: jsonPath.path) else {
            throw CLIError.fileNotFound(jsonPathStr)
        }
        try CLIRename.run(jsonPath: jsonPath)
    }

    @MainActor
    private static func handleRenameGUI(_ jsonPathStr: String) async throws {
        let jsonPath = URL(fileURLWithPath: jsonPathStr)
        guard FileManager.default.fileExists(atPath: jsonPath.path) else {
            throw CLIError.fileNotFound(jsonPathStr)
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            RenameWindowController.shared.show(
                jsonPath: jsonPath,
                onDismiss: { _ in continuation.resume() }
            )
        }
    }

    private static func handleSummarize(_ opts: SummarizeOptions) async throws {
        let jsonPath = URL(fileURLWithPath: opts.input)
        guard FileManager.default.fileExists(atPath: jsonPath.path) else {
            throw CLIError.fileNotFound(opts.input)
        }

        let config = ConfigManager.shared.config

        let providerStr = opts.provider ?? config.summary?.provider.rawValue ?? "openai"
        let endpoint = opts.endpoint ?? config.summary?.endpoint
        // #48: no `config.summary?.apiKey` to fall back to any more — the key lives in the
        // Keychain, not config.json. A `--api-key` flag still overrides it, same as before.
        let apiKey = opts.apiKey ?? SummaryAPIKeyStore.load()
        let model = opts.model ?? config.summary?.model
        let contextLength = opts.contextLength ?? config.summary?.contextLength

        guard let endpoint, let model else {
            fputs("Error: No endpoint/model configured. Use --endpoint and --model flags, or configure in Settings.\n", stderr)
            throw CLIError.missingConfig("summary endpoint and model")
        }

        let providerType = SummaryProviderType(rawValue: providerStr) ?? .openai
        let summaryConfig = SummaryConfig(
            enabled: true,
            provider: providerType,
            endpoint: endpoint,
            model: model,
            contextLength: contextLength
        )
        let provider = MeetingSummarizer.createProvider(from: summaryConfig, apiKey: apiKey)
        try await MeetingSummarizer.summarize(transcriptPath: jsonPath, provider: provider, endpoint: endpoint)

        let baseName = jsonPath.deletingPathExtension().lastPathComponent
        let summaryPath = jsonPath.deletingLastPathComponent().appendingPathComponent(baseName + "-summary.md")
        print("Summary saved to: \(summaryPath.path)")
    }

    /// Prompt the user to choose stereo channel handling. Returns true for split, false for single stream.
    /// Defaults to single stream (false) when stdin is not a terminal.
    private static func promptForStereoHandling() -> Bool {
        guard isatty(fileno(stdin)) != 0 else {
            fputs("Note: Stereo AAC detected, treating as single stream (use --split to override)\n", stderr)
            return false
        }

        print("""

        Stereo audio detected. How should channels be handled?
          [1] Split L/R channels (app recording: L=mic, R=system)
          [2] Mix to single stream (external recording)
        """)
        print("Choice [2]: ", terminator: "")

        if let input = readLine()?.trimmingCharacters(in: .whitespaces) {
            return input == "1"
        }
        return false
    }

    private static func printUsage() {
        let usage = """
        Usage: Parley <subcommand> [options]

        Subcommands:
          transcribe  Transcribe audio files
            -i <file>        Input audio file (required, can specify twice for dual-stream)
            --output-dir <dir>  Output directory, created if missing (default: same as input file)
            -f <format>      Output format: json, srt, txt (default: json)
            --engine <id>    Engine: speech_analyzer, fluid_audio (default: from config)
            --no-diarize     Skip speaker diarization
            --split          Force L/R channel split for stereo AAC (L=mic, R=system)
            --no-split       Force single-stream processing (external recordings)
            --debug          Stream unified logs to stderr

          rename      Rename speakers in a transcript (CLI)
            -i <file>        Input JSON transcript (required)

          rename-gui  Rename speakers with the GUI dialog
            -i <file>        Input JSON transcript (required)

          download-models  Download the diarization + VAD models (no UI)
            --asr            Also download the speech model (Parakeet, ~500 MB)

          summarize   Generate meeting summary from transcript
            -i <file>        Input JSON transcript (required)
            --provider <type> Provider: openai, lmstudio (default: from config)
            --endpoint <url> LLM endpoint URL (default: from config)
            --api-key <key>  API key (default: from config)
            --model <name>   Model name (default: from config)
            --context-length <n> Context window size (LM Studio only)
        """
        print(usage)
    }

    enum CLIError: LocalizedError {
        case fileNotFound(String)
        case missingConfig(String)

        var errorDescription: String? {
            switch self {
            case .fileNotFound(let path): return "File not found: \(path)"
            case .missingConfig(let what): return "Missing configuration: \(what)"
            }
        }
    }
}
