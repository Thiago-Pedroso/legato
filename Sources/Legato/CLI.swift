import AppKit
import FluidAudio
import Foundation
import LegatoCore

/// The command-line side of the binary: test a model on a file, or work on the vocabulary.
enum CLI {
    static func note(_ message: String) {
        FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    }

    /// Runs async work to completion from the synchronous entry point.
    static func wait(_ work: @escaping () async throws -> Void) -> Int32 {
        let done = DispatchSemaphore(value: 0)
        var status: Int32 = 0
        Task.detached {
            do { try await work() } catch {
                note("error: \(error.localizedDescription)")
                status = 1
            }
            done.signal()
        }
        done.wait()
        return status
    }

    static func run(_ arguments: [String]) -> Int32 {
        var rest = arguments
        let command = rest.removeFirst()
        switch command {
        case "--transcribe":
            return transcribe(rest)
        case "--render-assets":
            guard let folder = rest.first else { return usage() }
            _ = NSApplication.shared
            do {
                try MainActor.assumeIsolated { try Assets.render(to: URL(fileURLWithPath: folder)) }
                return 0
            } catch {
                note("error: \(error.localizedDescription)")
                return 1
            }
        case "--snapshot":
            guard let folder = rest.first else { return usage() }
            _ = NSApplication.shared
            try? MainActor.assumeIsolated { try Assets.snapshotSettings(to: URL(fileURLWithPath: folder)) }
            return 0
        case "--debug-pill":
            // Shows each pill state for a moment and prints the window frame it ends up with.
            _ = NSApplication.shared
            MainActor.assumeIsolated {
                let pill = PillPanel()
                let modes: [PillModel.Mode] = [
                    .recording(handsFree: false), .recording(handsFree: true), .working(nil),
                    .working("Carregando modelo"), .failed("Falhou. Clique para tentar de novo"), .notice("Copiado"),
                    .working(nil), .hidden,
                ]
                for mode in modes {
                    pill.show(mode)
                    RunLoop.main.run(until: Date().addingTimeInterval(0.6))
                    print("\(mode)  ->  \(pill.frame)")
                }
            }
            return 0
        case "--cleanup":
            // Runs the on-device cleanup on a line of text, to check it outside a dictation.
            guard let text = rest.first else { return usage() }
            if let reason = OnDeviceCleanup.unavailableReason { note("unavailable: \(reason)") }
            return wait { print(try await OnDeviceCleanup.cleanUp(text, prompt: Settings.defaultCleanupPrompt)) }
        case "vocab":
            return Vocab.run(rest)
        default:
            return usage()
        }
    }

    static func usage() -> Int32 {
        note(
            """
            usage:
              Legato --transcribe <audio>... [--model v3]   transcribe files the way the app would, with your vocabulary
              Legato --cleanup <text>                       tidy a line with Apple's on-device model
              Legato vocab candidates <folder>...           list names and jargon found in the folders' prose
              Legato vocab probe <term>...                  speak each term and report how the model hears it
              Legato vocab suggest --source <label>         read probe results on stdin and queue them for approval
            """)
        return 2
    }

    /// Hands the files to the open app, which already has the model in memory. Nil when the app
    /// is closed, not sharing, set to another model, or fails: the caller then loads the model itself.
    /// Files already printed are not sent again.
    private static func transcribeInApp(_ paths: inout [String], model: LocalModel) -> Int32? {
        while let path = paths.first {
            let absolute = URL(fileURLWithPath: path).standardizedFileURL.path
            let response: TranscriptionChannel.Response
            do {
                response = try TranscriptionChannel.send(.init(path: absolute, model: model))
            } catch {
                note("open app not used (\(error.localizedDescription)); loading the model here")
                return nil
            }
            note("transcribed by the open Legato app")
            if let load = response.loadSeconds {
                note("\(model.title) loaded in \(String(format: "%.2f", load))s")
            }
            note(
                "\(String(format: "%.1f", response.audioSeconds))s of audio in \(String(format: "%.2f", response.transcribeSeconds))s, confidence \(String(format: "%.2f", response.confidence))")
            note("heard: \(response.heard)")
            if response.heldBack { note("held back: sounds like another language") }
            print(response.text)
            fflush(stdout)
            paths.removeFirst()
        }
        return 0
    }

    /// `--transcribe a.wav b.wav [--model v3]`: all files go through one loaded model, in order.
    private static func transcribe(_ arguments: [String]) -> Int32 {
        var paths = arguments
        var model = LocalModel.parakeetUltra
        if let option = paths.firstIndex(of: "--model") {
            if paths.count > option + 1, paths[option + 1] == "v3" { model = .parakeetV3 }
            paths.removeSubrange(option..<min(option + 2, paths.count))
        }
        guard !paths.isEmpty else { return usage() }
        if let status = transcribeInApp(&paths, model: model) { return status }
        return wait {
            let engine = ParakeetEngine()
            var clock = Date()
            try await engine.load(model)
            note("\(model.title) loaded in \(String(format: "%.2f", Date().timeIntervalSince(clock)))s")
            let settings = AppPaths.loadSettings() ?? Settings()
            await engine.prepareVocabulary(settings.vocabulary)
            await engine.vocabularyReady()
            for path in paths {
                let samples = try AudioConverter().resampleAudioFile(path: path)
                clock = Date()
                let transcript = try await engine.transcribe(samples, model: model, language: settings.language)
                let seconds = Double(samples.count) / Double(WAV.sampleRate)
                note(
                    "\(String(format: "%.1f", seconds))s of audio in \(String(format: "%.2f", Date().timeIntervalSince(clock)))s, confidence \(String(format: "%.2f", transcript.confidence))")
                note("heard: \(transcript.text)")
                if LanguageCheck.soundsLikeAnotherLanguage(
                    transcript.text, expected: settings.language, duration: seconds, confidence: transcript.confidence,
                    vocabulary: settings.vocabulary)
                {
                    note("held back: sounds like another language")
                }
                print(
                    TextProcessor.process(
                        transcript.corrected(language: settings.language), vocabulary: settings.vocabulary,
                        replacements: settings.replacements, trailingSpace: false))
            }
        }
    }
}
