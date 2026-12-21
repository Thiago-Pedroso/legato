import AVFoundation
import AppKit
import Combine
import CoreAudio
import FluidAudio
import LegatoCore

/// Where the local model stands, for the menu and the settings window.
enum ModelState: Equatable {
    case missing
    case downloading(Double)
    case loading
    case ready
    /// Downloaded but not in memory.
    case resting
    case failed(String)

    /// For the diagnostics log.
    var label: String {
        switch self {
        case .missing: return "missing"
        case .downloading: return "download"
        case .loading: return "loading"
        case .ready: return "ready"
        case .resting: return "resting"
        case .failed: return "failed"
        }
    }
}

enum DictationError: Error {
    /// A short clip came out in another language. Holds what the model wrote.
    case unclear(String)
}

/// Runs a dictation from key press to pasted text, and owns the pieces that takes.
@MainActor
final class Controller: ObservableObject {
    @Published var settings: Settings { didSet { settingsChanged(from: oldValue) } }
    @Published private(set) var entries: [HistoryEntry] = []
    @Published private(set) var modelState: ModelState = .missing
    @Published private(set) var hotkeyActive = false
    /// Vocabulary found by a folder scan, waiting for the user to accept or dismiss.
    @Published private(set) var suggestions: [Suggestion] = []
    /// A newer release on GitHub, when there is one.
    @Published private(set) var update: UpdateCheck.Available?
    private var updateTimer: Timer?

    let pill = PillPanel()
    private let history: HistoryStore
    private let recorder = Recorder()
    private let engine = ParakeetEngine()
    private let hotkey = HotkeyMonitor()
    private let watcher = CorrectionWatcher()
    private var machine = HotkeyStateMachine() { didSet { hotkey.capturing = machine.isRecording } }
    /// Dictations being transcribed right now. Their history entries are not failures yet.
    @Published private(set) var inFlight: Set<UUID> = []
    private var flashing = false
    private var pendingTap: DispatchWorkItem?
    private var unloadTimer: Timer?
    /// Answers `Legato --transcribe` with the model in memory, when the user turned that on.
    private var server: TranscriptionServer?
    /// Command-line requests being answered; the model stays in memory until they finish.
    private var serving = 0
    private var working = 0
    private var workingSince = Date()
    private var workingTicker: Timer?
    private var hideTimer: DispatchWorkItem?
    private var lastFailed: UUID?
    /// The app in front when the recording started, where the text is headed.
    private var targetApp: String?
    /// The speakers Legato muted for this recording, to unmute when it ends.
    private var mutedOutput: AudioDeviceID?
    /// Where the model stood when the key went down: "resting" means this dictation loaded it.
    private var modelAtPress = ""

    init() {
        history = HistoryStore(directory: AppPaths.support)
        if let saved = AppPaths.loadSettings() {
            settings = saved
        } else if let data = UserDefaults.standard.data(forKey: "settings"),
            let saved = try? JSONDecoder().decode(Settings.self, from: data)
        {
            // Settings from before they moved to a file the command-line tool can also read.
            settings = saved
            try? data.write(to: AppPaths.settings, options: .atomic)
        } else {
            settings = Settings()
        }
        suggestions = SuggestionStore.load(AppPaths.suggestions)
        entries = history.entries
        modelState = settings.localModel.isDownloaded ? .resting : .missing

        recorder.onLevel = { [weak self] level in self?.pill.model.push(level: level) }
        recorder.onFailure = { [weak self] _ in
            // Ends the dictation with whatever was captured; the error comes with it.
            self?.machine.reset()
            self?.finishRecording()
        }
        watcher.isWord = { [weak self] word in
            Spelling.isWord(word, in: [Spelling.dictionary(for: self?.settings.language ?? "auto")])
        }
        watcher.onCorrection = { [weak self] heard, typed in self?.learn(heard: heard, typed: typed) }
        pill.model.onTap = { [weak self] in self?.pillTapped() }
        hotkey.trigger = settings.trigger
        hotkey.onTrigger = { [weak self] down, time in self?.trigger(down, at: time) }
        hotkey.onOtherKey = { [weak self] time in
            guard let self else { return }
            self.perform(self.machine.otherKeyDown(at: time))
        }
        hotkey.onEscape = { [weak self] in
            guard let self else { return }
            self.perform(self.machine.escape())
        }
        Task { [weak self, engine] in
            await engine.onProgress { fraction in
                Task { @MainActor in
                    guard let self, case .downloading = self.modelState else { return }
                    self.modelState = fraction >= 1 ? .loading : .downloading(fraction)
                }
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.warmUp() }
        }
    }

    var recordingsFolder: URL { history.directory }
    var engineName: String { settings.engine == .local ? settings.localModel.title : settings.apiModel }
    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    // MARK: Start-up

    func launch() {
        restoreOutput()
        startHotkey()
        updateSharing()
        // The app is useful the moment it opens only if the model is already in memory.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.warmUp() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.checkForUpdates() }
        updateTimer = Timer.scheduledTimer(withTimeInterval: 24 * 60 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkForUpdates() }
        }
        watchdog = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkRecorder() }
        }
    }

    /// Legato does not update itself; it says when there is something newer to download.
    func checkForUpdates() {
        guard settings.checkForUpdates else {
            update = nil
            return
        }
        Task {
            // Offline or rate-limited: keep what an earlier check found.
            if let found = await UpdateCheck.newer(), settings.checkForUpdates { update = found }
        }
    }

    // MARK: Hung microphone

    /// Longer than opening any microphone takes, a Bluetooth headset waking up included.
    private static let hungAfter: TimeInterval = 8
    private static let relaunchedAtKey = "relaunchedAt"
    private var watchdog: Timer?
    private var hangReported = false

    /// Core Audio sometimes never returns while it opens the microphone, and
    /// recordings then show flat bars forever. The stuck thread cannot be stopped; only a
    /// fresh process gets the microphone back.
    private func checkRecorder() {
        guard recorder.busyFor > Self.hungAfter else {
            hangReported = false
            return
        }
        // A transcription in progress finishes first; a relaunch would interrupt it.
        guard working == 0, !hangReported else { return }
        hangReported = true
        machine.reset()
        restoreOutput()
        // A microphone that hangs every time is not helped by relaunching over and over.
        let last = UserDefaults.standard.double(forKey: Self.relaunchedAtKey)
        let relaunch = Date().timeIntervalSince1970 - last > 120
        // Written before exit, not on the background queue other lines use.
        var timing = DictationTiming()
        timing.model = modelState.label
        timing.outcome = relaunch ? "microphone hung, relaunched" : "microphone hung"
        DiagnosticsLog.append(timing, to: AppPaths.diagnostics)
        guard relaunch else {
            pill.show(.failed(L.t("The microphone stopped responding. Restart Legato", "O microfone travou. Reinicie o Legato")))
            return
        }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.relaunchedAtKey)
        UserDefaults.standard.synchronize()
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/bin/sh")
        open.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        guard (try? open.run()) != nil else { return }
        exit(0)
    }

    /// The key tap needs Accessibility; keep trying until the user grants it.
    func startHotkey() {
        hotkeyActive = hotkey.start()
        guard !hotkeyActive else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.startHotkey() }
    }

    private func settingsChanged(from old: Settings) {
        if let data = try? JSONEncoder().encode(settings) { try? data.write(to: AppPaths.settings, options: .atomic) }
        hotkey.trigger = settings.trigger
        if old.localModel != settings.localModel || old.engine != settings.engine {
            modelState = settings.localModel.isDownloaded ? .resting : .missing
            if settings.engine == .local { warmUp() } else { Task { await engine.unload() } }
        }
        if old.vocabulary != settings.vocabulary, modelState == .ready {
            let terms = settings.vocabulary
            Task { await engine.prepareVocabulary(terms) }
        }
        if old.historyLimit != settings.historyLimit { prune() }
        if old.unloadAfterMinutes != settings.unloadAfterMinutes, modelState == .ready { scheduleUnload() }
        if old.checkForUpdates != settings.checkForUpdates { checkForUpdates() }
        if old.shareModel != settings.shareModel || old.engine != settings.engine { updateSharing() }
    }

    // MARK: Model lifecycle

    /// Loads the local model in the background if it is on disk. Never downloads on its own.
    func warmUp() {
        guard settings.engine == .local, settings.localModel.isDownloaded else { return }
        loadModel()
    }

    /// Downloads if needed and loads. The settings window calls this from its Download button.
    func loadModel() {
        guard settings.engine == .local else { return }
        switch modelState {
        case .downloading, .loading: return
        default: break
        }
        let model = settings.localModel
        modelState = model.isDownloaded ? .loading : .downloading(0)
        Task {
            do {
                try await engine.load(model)
                guard settings.localModel == model else { return }
                modelState = .ready
                scheduleUnload()
                await engine.prepareVocabulary(settings.vocabulary)
            } catch {
                guard settings.localModel == model else { return }
                modelState = .failed(error.localizedDescription)
            }
        }
    }

    // MARK: Sharing the model with the command line

    /// Opens or closes the socket `Legato --transcribe` tries before loading a model of its own.
    func updateSharing() {
        guard settings.shareModel, settings.engine == .local else {
            server?.stop()
            server = nil
            return
        }
        guard server == nil else { return }
        let server = TranscriptionServer { [weak self] request in
            guard let self else { return .init(error: "Legato is quitting") }
            return await self.answer(request)
        }
        do {
            try server.start()
            self.server = server
        } catch {
            NSLog("Legato: could not share the model: \(error.localizedDescription)")
        }
    }

    func stopSharing() {
        server?.stop()
        server = nil
    }

    /// The same steps as `--transcribe`, on the model this app already has in memory.
    private func answer(_ request: TranscriptionChannel.Request) async -> TranscriptionChannel.Response {
        let settings = self.settings
        guard settings.engine == .local else { return .init(error: "Legato is set to transcribe with an API") }
        guard request.model == settings.localModel else {
            return .init(error: "Legato has \(settings.localModel.title) selected, not \(request.model.title)")
        }
        // A dictation goes first: the person waiting on it is right there.
        while working > 0 { try? await Task.sleep(nanoseconds: 50_000_000) }
        serving += 1
        defer { serving -= 1 }
        var response = TranscriptionChannel.Response()
        do {
            let path = request.path
            let samples = try await Task.detached { try AudioConverter().resampleAudioFile(path: path) }.value
            if modelState != .ready {
                let started = Date()
                if modelState != .loading { modelState = .loading }
                try await engine.load(request.model)
                response.loadSeconds = Date().timeIntervalSince(started)
                if self.settings.localModel == request.model { modelState = .ready }
            }
            await engine.prepareVocabulary(settings.vocabulary)
            await engine.vocabularyReady()
            let started = Date()
            let transcript = try await engine.transcribe(samples, model: request.model, language: settings.language)
            response.transcribeSeconds = Date().timeIntervalSince(started)
            response.audioSeconds = Double(samples.count) / Double(WAV.sampleRate)
            response.confidence = transcript.confidence
            response.heard = transcript.text
            response.heldBack = LanguageCheck.soundsLikeAnotherLanguage(
                transcript.text, expected: settings.language, duration: response.audioSeconds,
                confidence: transcript.confidence, vocabulary: settings.vocabulary)
            response.text = TextProcessor.process(
                transcript.corrected(language: settings.language), vocabulary: settings.vocabulary,
                replacements: settings.replacements, trailingSpace: false)
            if self.settings.localModel == request.model, modelState == .ready { scheduleUnload() }
        } catch {
            if case .loading = modelState { modelState = .resting }
            response.error = error.localizedDescription
        }
        return response
    }

    private func scheduleUnload() {
        unloadTimer?.invalidate()
        guard settings.unloadAfterMinutes > 0 else { return }
        unloadTimer = Timer.scheduledTimer(withTimeInterval: Double(settings.unloadAfterMinutes) * 60, repeats: false) {
            [weak self] _ in
            Task { @MainActor in
                guard let self, self.working == 0, self.serving == 0, !self.recorder.isRecording else { return }
                await self.engine.unload()
                if self.modelState == .ready { self.modelState = .resting }
            }
        }
    }

    // MARK: Key handling

    private func trigger(_ down: Bool, at time: TimeInterval) {
        let action = down ? machine.triggerDown(at: time) : machine.triggerUp(at: time)
        perform(action)
        pendingTap?.cancel()
        if let deadline = machine.pendingDeadline {
            // A lone tap: wait for the second one, then give up.
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.perform(self.machine.tick(at: Self.now))
            }
            pendingTap = work
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline - Self.now) + 0.01, execute: work)
        }
    }

    private func perform(_ action: HotkeyStateMachine.Action?) {
        switch action {
        case .start: startRecording()
        case .lock: pill.show(.recording(handsFree: true))
        case .finish: finishRecording()
        case .cancel: cancelRecording()
        case nil: break
        }
    }

    private func pillTapped() {
        switch pill.model.mode {
        case .recording(handsFree: true):
            machine.reset()
            finishRecording()
        case .failed:
            hideTimer?.cancel()
            flashing = false
            if let id = lastFailed { retry(id, paste: true) }
            // Shows the retry at work, or clears the pill if there was nothing left to retry.
            refreshPill()
        default: break
        }
    }

    // MARK: Recording

    private func startRecording() {
        guard Permissions.microphone == .authorized else {
            machine.reset()
            if Permissions.microphone == .notDetermined {
                Permissions.requestMicrophone { _ in }
            } else {
                flash(.failed(L.t("Microphone access is off", "Sem acesso ao microfone")), seconds: 4)
            }
            return
        }
        hideTimer?.cancel()
        flashing = false
        pill.model.resetLevels()
        // The pill first: the microphone takes a moment to open, and the press should show at once.
        pill.show(.recording(handsFree: false))
        let (chosen, avoidBluetooth) = (settings.microphone, settings.avoidBluetoothMicrophone)
        recorder.start {
            // A chosen microphone that is not connected right now falls back to the default.
            if !chosen.isEmpty { return AudioDevices.input(uid: chosen) }
            guard avoidBluetooth, let current = AudioDevices.defaultInput, AudioDevices.isBluetooth(current)
            else { return nil }
            return AudioDevices.builtInInput
        }
        modelAtPress = settings.engine == .local ? modelState.label : "api"
        targetApp = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        watcher.finish()
        if settings.sounds { Self.play("Tink") }
        if settings.muteWhileRecording {
            // After the start sound, which muting right away would cut off.
            DispatchQueue.main.asyncAfter(deadline: .now() + (settings.sounds ? 0.25 : 0)) { [weak self] in
                guard let self, self.recorder.isRecording else { return }
                self.muteOutput()
            }
        }
        // Start loading while the user is still talking, so the wait overlaps the speech.
        if modelState == .resting { loadModel() }
    }

    private func cancelRecording() {
        guard recorder.isRecording else { return }
        recorder.stop(tail: false) { _ in }
        restoreOutput()
        refreshPill()
    }

    private func finishRecording() {
        guard recorder.isRecording else { return }
        let app = targetApp
        let released = Date()
        recorder.stop { [weak self] ending in
            guard let self else { return }
            // Only now that the last word is in: the speakers or the stop sound would be recorded.
            self.restoreOutput()
            if self.settings.sounds { Self.play("Pop") }
            self.recorded(ending, app: app, released: released)
        }
    }

    private func recorded(_ ending: Recorder.Ending, app: String?, released: Date) {
        let samples = ending.samples
        var timing = DictationTiming()
        timing.microphone = ending.stats.device
        timing.microphoneRate = ending.stats.rate
        timing.soundDelay = ending.stats.soundDelay
        timing.tail = ending.stats.tail
        timing.reopenings = ending.stats.reopenings
        timing.audio = Double(samples.count) / Double(WAV.sampleRate)
        timing.model = modelAtPress
        if let output = AudioDevices.defaultOutput, AudioDevices.isBluetooth(output) {
            timing.bluetoothOutputRate = AudioDevices.sampleRate(of: output)
        }
        guard samples.count > WAV.sampleRate / 4 else {
            if let error = ending.error {
                flash(.failed(error.localizedDescription), seconds: 4)
                timing.outcome = "microphone error"
            } else if ending.silent {
                // A microphone that was open for a while and sent nothing at all is broken or
                // muted, not a slip of the finger: say so instead of vanishing.
                flash(.failed(L.t("The microphone sent no sound", "O microfone não mandou som")), seconds: 4)
                timing.outcome = "no sound"
            } else {
                refreshPill()
                timing.outcome = "too short"
            }
            Self.log(timing, released: released)
            return
        }
        // With an error but audio before it, as when a headset drops mid-dictation, what was
        // said still goes through.
        let entry: HistoryEntry
        do {
            // Audio goes to disk first. Whatever happens next, the dictation is not lost.
            entry = try history.begin(
                samples: samples, engine: engineName, error: L.t("Interrupted", "Interrompido"), app: app)
            entries = history.entries
        } catch {
            flash(.failed(error.localizedDescription), seconds: 4)
            timing.outcome = "not saved"
            Self.log(timing, released: released)
            return
        }
        transcribe(samples, entry: entry.id, paste: true, app: app, timing: (timing, released))
    }

    /// One line in the diagnostics log, written off the main thread.
    nonisolated private static func log(_ timing: DictationTiming, released: Date) {
        var timing = timing
        timing.total = Date().timeIntervalSince(released)
        DispatchQueue.global(qos: .utility).async { DiagnosticsLog.append(timing, to: AppPaths.diagnostics) }
    }

    func diagnosticsReport() -> String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        return DiagnosticsLog.report(DiagnosticsLog.load(AppPaths.diagnostics), version: version)
    }

    /// Kept on disk too: if Legato dies mid-recording, the next launch unmutes the speakers.
    private static let mutedOutputKey = "mutedOutput"

    private func muteOutput() {
        guard mutedOutput == nil, let output = AudioDevices.defaultOutput, AudioDevices.isMuted(output) == false
        else { return }
        UserDefaults.standard.set(AudioDevices.uid(of: output), forKey: Self.mutedOutputKey)
        AudioDevices.setMuted(output, true)
        mutedOutput = output
    }

    /// Unmutes only what Legato muted, so speakers the user silenced stay silent.
    func restoreOutput() {
        if mutedOutput == nil, let uid = UserDefaults.standard.string(forKey: Self.mutedOutputKey) {
            mutedOutput = AudioDevices.device(uid: uid)
        }
        UserDefaults.standard.removeObject(forKey: Self.mutedOutputKey)
        guard let output = mutedOutput else { return }
        AudioDevices.setMuted(output, false)
        mutedOutput = nil
    }

    // MARK: Transcription

    func retry(_ id: UUID, paste: Bool) {
        guard let data = try? Data(contentsOf: history.audioURL(for: id)), let samples = WAV.decode(data) else { return }
        // Asked for by hand, so the text goes through even if it looks like the wrong language.
        let app = history.entries.first { $0.id == id }?.app ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        transcribe(samples, entry: id, paste: paste, app: app, verify: false)
    }

    /// `timing` comes with a fresh dictation, never with a retry, and goes to the diagnostics log.
    private func transcribe(
        _ samples: [Float], entry id: UUID, paste: Bool, app: String?, verify: Bool = true,
        timing: (DictationTiming, released: Date)? = nil
    ) {
        guard !inFlight.contains(id) else { return }
        inFlight.insert(id)
        beginWork()
        let settings = self.settings
        Task {
            defer { inFlight.remove(id) }
            var record = timing?.0
            func finish(_ outcome: String) {
                guard var record, let released = timing?.released else { return }
                record.outcome = outcome
                Self.log(record, released: released)
            }
            do {
                var text: String
                let started = Date()
                switch settings.engine {
                case .local:
                    if modelState == .resting || modelState == .missing { loadModel() }
                    let transcript = try await engine.transcribe(
                        samples, model: settings.localModel, language: settings.language)
                    record?.transcription = Date().timeIntervalSince(started)
                    text = transcript.corrected(language: settings.language)
                    let seconds = Double(samples.count) / Double(WAV.sampleRate)
                    if verify,
                        LanguageCheck.soundsLikeAnotherLanguage(
                            text, expected: settings.language, duration: seconds, confidence: transcript.confidence,
                            vocabulary: settings.vocabulary)
                    {
                        throw DictationError.unclear(text)
                    }
                    if self.settings.localModel == settings.localModel, self.settings.engine == .local {
                        modelState = .ready
                        scheduleUnload()
                    }
                case .api:
                    text = try await APIEngine.transcribe(
                        samples, baseURL: settings.apiBaseURL, model: settings.apiModel, key: Keychain.get("api"),
                        language: settings.language, vocabulary: settings.vocabulary)
                    record?.transcription = Date().timeIntervalSince(started)
                }
                if settings.cleansUp(in: app), !text.isEmpty {
                    let cleaning = Date()
                    defer { record?.cleanup = Date().timeIntervalSince(cleaning) }
                    // Cleanup is a nicety: if it fails or stalls, the plain transcript goes through.
                    switch settings.cleanupEngine {
                    case .onDevice:
                        text = (try? await OnDeviceCleanup.cleanUp(text, prompt: settings.cleanupPrompt)) ?? text
                    case .api:
                        text = (try? await APIEngine.cleanUp(
                            text, baseURL: settings.cleanupBaseURL, model: settings.cleanupModel,
                            key: Keychain.get("cleanup"), prompt: settings.cleanupPrompt)) ?? text
                    }
                }
                let final = TextProcessor.process(
                    text, vocabulary: settings.vocabulary, replacements: settings.replacements,
                    trailingSpace: settings.trailingSpace)
                endWork()
                if final.isEmpty {
                    history.remove(id)
                    entries = history.entries
                    flash(.notice(L.t("Didn't catch that", "Não entendi")), seconds: 1.6)
                    finish("empty")
                    return
                }
                history.update(id) { $0.text = final; $0.status = .done; $0.error = nil; $0.engine = self.engineName }
                prune()
                if paste, Inserter.insert(final) {
                    if settings.learnFromCorrections { watcher.watch(pasted: final) }
                    refreshPill()
                    finish("pasted")
                } else {
                    Inserter.copy(final)
                    flash(.notice(L.t("Copied", "Copiado")), seconds: 1.6)
                    finish("copied")
                }
            } catch DictationError.unclear(let heard) {
                endWork()
                history.update(id) {
                    $0.status = .failed
                    $0.error = L.t("Sounded like another language: “\(heard)”", "Pareceu outra língua: “\(heard)”")
                }
                entries = history.entries
                flash(.notice(L.t("Didn't catch that", "Não entendi")), seconds: 1.6)
                finish("other language")
            } catch {
                endWork()
                history.update(id) { $0.status = .failed; $0.error = error.localizedDescription }
                entries = history.entries
                flash(.failed(L.t("Failed. Click to retry", "Falhou. Clique para tentar de novo")), seconds: 10, retry: id)
                finish("failed")
            }
        }
    }

    private func prune() {
        history.prune(keeping: settings.historyLimit)
        entries = history.entries
    }

    // MARK: Vocabulary suggestions

    /// The scan runs outside the app and leaves its results in a file; pick up what is there.
    func reloadSuggestions() {
        let known = Set(settings.vocabulary.map(TextProcessor.normalize))
        let loaded = SuggestionStore.load(AppPaths.suggestions).filter { !known.contains($0.id) }
        if loaded != suggestions { suggestions = loaded }
    }

    /// The user retyped a word of a dictation into something that is not ordinary language.
    private func learn(heard: String, typed: String) {
        let common = heard.split(separator: " ").allSatisfy { watcher.isWord($0.lowercased()) }
        let suggestion = Suggestion(
            term: typed, heard: [HeardForm(text: heard, common: common)],
            source: L.t("You corrected it", "Você corrigiu"))
        let merged = SuggestionStore.merge(
            SuggestionStore.load(AppPaths.suggestions), with: [suggestion], vocabulary: settings.vocabulary)
        try? SuggestionStore.save(merged, to: AppPaths.suggestions)
        reloadSuggestions()
    }

    func accept(_ ids: Set<String>) {
        for suggestion in suggestions where ids.contains(suggestion.id) {
            if !settings.vocabulary.contains(suggestion.term) { settings.vocabulary.append(suggestion.term) }
            for rule in suggestion.replacements
            where !settings.replacements.contains(where: { $0.from.lowercased() == rule.from.lowercased() }) {
                settings.replacements.append(rule)
            }
        }
        dismiss(ids)
    }

    func dismiss(_ ids: Set<String>) {
        suggestions.removeAll { ids.contains($0.id) }
        try? SuggestionStore.save(suggestions, to: AppPaths.suggestions)
    }

    // MARK: History

    func delete(_ id: UUID) {
        history.remove(id)
        entries = history.entries
    }

    func clearHistory() {
        history.removeAll()
        entries = []
    }

    func audioURL(_ id: UUID) -> URL? { history.hasAudio(id) ? history.audioURL(for: id) : nil }

    // MARK: Pill

    private func beginWork() {
        working += 1
        guard working == 1 else { return }
        workingSince = Date()
        refreshPill()
        workingTicker = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshPill() }
        }
    }

    private func endWork() {
        working = max(0, working - 1)
        if working == 0 {
            workingTicker?.invalidate()
            workingTicker = nil
        }
    }

    /// Shows what is true right now: recording wins over working, working over nothing.
    private func refreshPill() {
        if recorder.isRecording {
            pill.show(.recording(handsFree: machine.state == .locked || machine.state == .ending))
            return
        }
        // A notice or a failure stays up for its time; the ticker must not wipe it.
        if flashing { return }
        guard working > 0 else {
            pill.show(.hidden)
            return
        }
        let elapsed = Int(Date().timeIntervalSince(workingSince))
        var detail: String?
        switch modelState {
        case .loading: detail = L.t("Loading model", "Carregando modelo")
        case .downloading(let fraction): detail = L.t("Downloading model", "Baixando modelo") + " \(Int(fraction * 100))%"
        default: if elapsed >= 3 { detail = "\(elapsed)s" }
        }
        pill.show(.working(detail))
    }

    /// `retry` is the dictation a click on the pill runs again; other messages have none, so a
    /// click on, say, a microphone error never brings back an older failed dictation.
    private func flash(_ mode: PillModel.Mode, seconds: Double, retry: UUID? = nil) {
        // Never cover a recording in progress: its bars and stop button matter more.
        // A failure is still reachable from the menu and the History tab.
        guard !recorder.isRecording else { return }
        lastFailed = retry
        hideTimer?.cancel()
        flashing = true
        pill.show(mode)
        let work = DispatchWorkItem { [weak self] in
            self?.flashing = false
            self?.refreshPill()
        }
        hideTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private static func play(_ name: String) {
        guard let sound = NSSound(named: name)?.copy() as? NSSound else { return }
        sound.volume = 0.25
        sound.play()
    }
}
