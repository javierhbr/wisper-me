import SwiftUI
import Combine
import UIKit
import WisprCore
import WisprMobileCore
import WisprMobileInference

@MainActor final class MobileModel: ObservableObject {
    enum Phase: String { case idle, preparing, authorizing, recording, transcribing, polishing, rewriting, cancelling }
    @Published var tab = 0
    @Published var preferences: MobilePreferences { didSet {
        if let data = try? JSONEncoder().encode(preferences) { defaults.set(data, forKey: "mobile.preferences.v1") }
        if oldValue.historyEnabled && !preferences.historyEnabled {
            removeLocalHistory()
        }
        if oldValue.polishMode != preferences.polishMode || oldValue.serverEndpoint != preferences.serverEndpoint {
            polishTask?.cancel()
        }
        if oldValue.language != preferences.language { refreshAppleIntelligenceAvailability() }
        if oldValue != preferences {
            cancelRewrite()
            rewriteError = nil
        }
    } }
    @Published private(set) var phase = Phase.idle
    @Published private(set) var loadedID: String?
    @Published private(set) var textModelID: String?
    @Published private(set) var progress: Double = 0
    @Published private(set) var appleIntelligenceStatus = AppleIntelligencePolisher.availability(language: "auto")
    @Published private(set) var modelStorage: [String: ModelStorageUsage] = [:]
    @Published private(set) var totalModelStorage: ModelStorageUsage?
    @Published private(set) var measuringModelStorage = false
    @Published private(set) var modelStorageError: String?
    private var modelStorageRefreshID = UUID()
    @Published var transcript = "" {
        didSet {
            guard oldValue != transcript, !applyingRewrite else { return }
            if phase == .rewriting { cancelRewrite() }
            rewrite.textChanged()
            rewriteHistoryID = nil
            rewriteError = nil
        }
    }
    @Published var rewritePresented = false
    @Published var rewriteProvider = RewriteProvider.appleIntelligence {
        didSet { if oldValue != rewriteProvider { cancelRewrite(); rewriteError = nil } }
    }
    @Published var rewriteGoal = RewriteGoal.defaultClarity {
        didSet { if oldValue != rewriteGoal { cancelRewrite(); rewriteError = nil } }
    }
    @Published var rewriteDirections = "" {
        didSet { if oldValue != rewriteDirections { cancelRewrite(); rewriteError = nil } }
    }
    @Published private(set) var rewrite = IdeaRewriteSession()
    @Published private(set) var rewriteError: String?
    private var applyingRewrite = false
    private var rewriteHistoryID: UUID?
    var canUndoRewrite: Bool { !busy && rewrite.canUndo(currentText: transcript) }
    @Published var message = "Choose a local model to begin."
    @Published var error: String?
    @Published private(set) var history: [Transcript] = []
    @Published private(set) var receipts: [String: ModelReceipt] = [:]
    let recorder = AudioRecorder()
    private let defaults: UserDefaults
    let transcriptSync: TranscriptSync
    private var syncSubscription: AnyCancellable?
    private let speech = SpeechRuntime()
    private let textRuntime = TextRuntime()
    private let server = Polisher()
    private var work: Task<Void, Never>?
    private var initialRestoreAttempted = false
    private var speculativeSpeechPreparation = false
    private var cachingTextModel = false
    private var pressureReleaseRequested = false
    private var backgroundIdleExpired = false
    private var idleReleaseTask: Task<Void, Never>?
    // Only this owner releases ASR; new preparation awaits it before loading.
    private var speechReleaseTask: Task<Void, Never>?
    private var preparationProgressID = UUID()
    private var polishTask: Task<String, Error>?
    private var recordingPreferences: MobilePreferences?
    private var needsCopy = false
    private var isIntegrationRun = false
    #if DEBUG
    private var integrationUnpolishedText = ""
    private var integrationRewriteRequestCount = 0
    private var integrationPolishingCompleted = false
    private var integrationSpeechDownloadAllowed = true
    private var integrationSpeechPreparationCount = 0
    private var integrationModelStorageScanCount = 0
    private var integrationTextCacheDownloadCompleted = false
    private var integrationTextCacheDownloadRetainedSpeech = false
    private var integrationResourcePressureDuringRun = false
    private var integrationLifecycleDeltas: [String: Int] = [:]
    #endif
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    var busy: Bool { phase != .idle }
    var ready: Bool { loadedID == preferences.speechChoice.id }

    init() {
        let store = MobilePaths.integration ? UserDefaults(suiteName: (Bundle.main.bundleIdentifier ?? "wisprM") + ".integration")! : .standard
        defaults = store
        transcriptSync = TranscriptSync(file: MobilePaths.support.appendingPathComponent("transcript-sync.json"),
            defaults: store, available: MobilePaths.integration ? false : nil)
        preferences = store.data(forKey: "mobile.preferences.v1")
            .flatMap { try? JSONDecoder().decode(MobilePreferences.self, from: $0) } ?? MobilePreferences()
        refreshAppleIntelligenceAvailability()
        receipts = store.data(forKey: "mobile.models.v1")
            .flatMap { try? JSONDecoder().decode([String: ModelReceipt].self, from: $0) } ?? [:]
        do {
            try MobilePaths.prepare()
            if preferences.historyEnabled { history = try MobilePaths.archive.load() }
            else { try MobilePaths.archive.clear() }
        } catch { self.error = error.localizedDescription }
        recorder.onFinish = { [weak self] url in
            guard let self else { return }
            self.process(url, snapshot: self.recordingPreferences ?? self.preferences)
        }
        recorder.onError = { [weak self] error in self?.phase = .idle; self?.error = error.localizedDescription }
        syncSubscription = transcriptSync.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        transcriptSync.onHistoryChange = { [weak self] values in
            guard let self, self.preferences.historyEnabled, self.transcriptSync.enabled else { return }
            let entries = values.map { Transcript(id: $0.id, text: $0.text, date: $0.date, model: $0.model) }
            try MobilePaths.archive.save(entries)
            self.history = entries
        }
        if preferences.historyEnabled && transcriptSync.enabled { setTranscriptSyncEnabled(true) }
        else if !preferences.historyEnabled {
            removeLocalHistory()
        }
    }

    var cachedSpeechFolder: URL? {
        SpeechRuntime.cachedFolder(preferences.speechChoice, directory: MobilePaths.models,
            existing: receipts[preferences.modelID]?.folder)
    }
    var canDictate: Bool { ready || cachedSpeechFolder != nil }

    private var resourcePressure: InferenceResourcePressure {
        switch ProcessInfo.processInfo.thermalState {
        case .critical: return .critical
        case .serious: return .constrained
        default: return pressureReleaseRequested ? .constrained : .normal
        }
    }
    func restoreSelectedSpeechModelIfNeeded(trigger: SpeechPreloadTrigger = .dictateSelected) {
        guard InferenceEnergyPolicy.shouldPreloadSpeech(trigger: trigger,
            dictateVisible: tab == 0 && UIApplication.shared.applicationState != .background, pressure: resourcePressure),
            !busy, !ready, cachedSpeechFolder != nil else { return }
        beginSpeechLoad(allowDownload: false, speculative: true)
    }
    func restoreSpeechOnLaunch() async {
        guard !initialRestoreAttempted else { return }
        initialRestoreAttempted = true
        restoreSelectedSpeechModelIfNeeded(trigger: .coldLaunch)
        if let work { await work.value }
    }
    func loadSpeech() { beginSpeechLoad(allowDownload: true) }
    private func beginSpeechLoad(allowDownload: Bool, speculative: Bool = false) {
        guard !busy else { return }
        speculativeSpeechPreparation = speculative
        let choice = preferences.speechChoice
        phase = .preparing; progress = 0; error = nil
        work = Task {
            defer { phase = .idle; work = nil; speculativeSpeechPreparation = false; releaseSpeechIfNeeded() }
            do { try await prepareSpeech(choice, allowDownload: allowDownload) }
            catch {
                await speech.unload(); loadedID = nil
                if error is CancellationError || Task.isCancelled { message = "Model loading cancelled." }
                else { self.error = error.localizedDescription }
            }
        }
    }
    private func prepareSpeech(_ choice: SpeechChoice, allowDownload: Bool) async throws {
        if let release = speechReleaseTask { await release.value }
        try Task.checkCancellation()
        let progressID = UUID()
        preparationProgressID = progressID
        defer {
            if preparationProgressID == progressID { preparationProgressID = UUID() }
        }
        let cached = SpeechRuntime.cachedFolder(choice, directory: MobilePaths.models, existing: receipts[choice.id]?.folder)
        if choice.repository == "local", cached == nil {
            throw MobileFailure.message("This imported model is missing or incomplete. Import its folder again from Files.")
        }
        phase = .preparing; progress = 0; error = nil; loadedID = nil
        message = cached != nil ? "Loading cached \(choice.name)…" : "Downloading \(choice.name)…"
        #if DEBUG
        integrationSpeechDownloadAllowed = allowDownload
        integrationSpeechPreparationCount += 1
        #endif
        await textRuntime.unload(); textModelID = nil
        let folder = try await speech.prepare(choice, directory: MobilePaths.models, existing: cached,
            allowDownload: allowDownload, progress: { [weak self] value in
                Task { @MainActor in
                    guard let self, self.phase == .preparing, self.preparationProgressID == progressID else { return }
                    self.progress = value
                    if cached != nil { self.message = "Preparing cached \(choice.name) · \(Int(value * 100))%" }
                }
            })
        try Task.checkCancellation()
        let bytes: Int64
        if let receipt = receipts[choice.id], InferenceEnergyPolicy.reuseReceipt(recordedFolder: receipt.folder,
            cachedFolder: cached, loadedFolder: folder, bytes: receipt.bytes) { bytes = receipt.bytes }
        else {
            #if DEBUG
            integrationModelStorageScanCount += 1
            #endif
            do { bytes = try await Task.detached(priority: .utility) { try ModelReceipt.measure(folder) }.value }
            catch { throw MobileFailure.message("Model storage inspection failed: \(error.localizedDescription)") }
        }
        try Task.checkCancellation()
        let prefix = MobilePaths.models.path + "/"
        guard folder.path.hasPrefix(prefix) else { throw MobileFailure.message("The model was loaded outside its storage directory.") }
        receipts[choice.id] = ModelReceipt(relativePath: String(folder.path.dropFirst(prefix.count)), bytes: bytes)
        saveReceipts()
        if let data = try? JSONEncoder().encode(preferences) { defaults.set(data, forKey: "mobile.preferences.v1") }
        loadedID = choice.id; message = "\(choice.name) ready. Audio stays on iPhone."
    }
    func loadTextModel() {
        guard !busy else { return }
        let id = preferences.localTextModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let local = localTextDirectory(preferences)
        phase = .preparing; progress = 0; message = "Downloading text model…"; error = nil
        cachingTextModel = true
        work = Task {
            defer { phase = .idle; work = nil; cachingTextModel = false; releaseSpeechIfNeeded() }
            do {
                if let release = speechReleaseTask { await release.value }
                try Task.checkCancellation()
                try MobilePaths.prepareModels()
                try await textRuntime.cacheModel(id: id, localDirectory: local, cacheDirectory: MobilePaths.models.appendingPathComponent("Text")) { [weak self] value in
                    Task { @MainActor in if self?.cachingTextModel == true { self?.progress = value } }
                }
                message = "Text model downloaded. It will load when local polishing runs."
                #if DEBUG
                integrationTextCacheDownloadCompleted = true
                integrationTextCacheDownloadRetainedSpeech = ready
                #endif
            } catch {
                if error is CancellationError { message = "Text model download cancelled." }
                else { self.error = error.localizedDescription }
            }
        }
    }

    func start() {
        guard !busy else { return }
        guard canDictate else { tab = 1; error = "Download the selected speech model first."; return }
        let snapshot = preferences; recordingPreferences = snapshot
        phase = ready ? .authorizing : .preparing; error = nil
        work = Task {
            defer { work = nil; releaseSpeechIfNeeded() }
            do {
                if !ready { try await prepareSpeech(snapshot.speechChoice, allowDownload: false) }
                try Task.checkCancellation()
                phase = .authorizing
                try await recorder.start(in: MobilePaths.recordings)
                try Task.checkCancellation()
                phase = .recording; message = "Listening. Tap Finish when you are done."
            } catch {
                if !ready { await speech.unload() }
                recorder.cancel(); phase = .idle
                if !(error is CancellationError) { self.error = error.localizedDescription }
            }
        }
    }
    func finish() { if phase == .recording { recorder.finish() } }

    private func process(_ url: URL, snapshot: MobilePreferences) {
        phase = .transcribing; message = "Transcribing on your iPhone…"
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Finish dictation") { [weak self] in
            self?.endBackgroundWork()
            self?.cancel()
        }
        work = Task {
            defer {
                try? FileManager.default.removeItem(at: url)
                endBackgroundWork()
                phase = .idle; work = nil; polishTask = nil; releaseSpeechIfNeeded()
            }
            do {
                let conversion = Task.detached(priority: .userInitiated) { try AudioDecoder.samples(from: url) }
                let samples: [Float]
                do { samples = try await withTaskCancellationHandler { try await conversion.value } onCancel: { conversion.cancel() } }
                catch is CancellationError { throw CancellationError() }
                catch { throw MobileFailure.message("Audio conversion failed: \(error.localizedDescription)") }
                var text: String
                do { text = try await speech.transcribe(samples, choice: snapshot.speechChoice, language: snapshot.language) }
                catch is CancellationError { throw CancellationError() }
                catch { throw MobileFailure.message("Speech recognition failed: \(error.localizedDescription)") }
                try Task.checkCancellation()
                guard !text.isEmpty else { throw MobileFailure.message("No speech was recognized. Try a clearer or longer recording.") }
                text = TextFormatter().format(text, style: snapshot.style,
                    locale: snapshot.language == "auto" ? "und" : snapshot.language, interpretCommands: snapshot.spokenCommands)
                #if DEBUG
                if isIntegrationRun { integrationUnpolishedText = text; integrationPolishingCompleted = false }
                #endif
                if snapshot.polishMode.requiresForeground && UIApplication.shared.applicationState != .active && mayPolish(snapshot) {
                    self.error = "On-device polishing requires wisprM to remain open. Local cleanup was kept."
                }
                if mayPolish(snapshot) && (!snapshot.polishMode.requiresForeground || UIApplication.shared.applicationState == .active) {
                    phase = .polishing; message = "Polishing your words…"
                    let original = text
                    let polishing = Task<String, Error> {
                        guard !InferenceEnergyPolicy.cancelPolishing(mode: snapshot.polishMode, pressure: resourcePressure) else {
                            throw MobileFailure.message("Polishing was skipped to reduce memory or thermal pressure.")
                        }
                        if snapshot.polishMode == .appleIntelligence {
                            let availability = AppleIntelligencePolisher.availability(language: snapshot.language)
                            guard availability.isAvailable else { throw MobileFailure.message(availability.message) }
                            let retainSpeech = InferenceEnergyPolicy.retainSpeechForApple(
                                foreground: UIApplication.shared.applicationState == .active, pressure: resourcePressure)
                            if !retainSpeech { await speech.unload(); loadedID = nil }
                            await textRuntime.unload(); textModelID = nil
                            return try await AppleIntelligencePolisher.polish(original,
                                language: snapshot.language, style: snapshot.style.rawValue)
                        }
                        if snapshot.polishMode == .local {
                            await speech.unload(); loadedID = nil
                            try await textRuntime.prepare(id: snapshot.localTextModel, localDirectory: localTextDirectory(snapshot), cacheDirectory: MobilePaths.models.appendingPathComponent("Text")) { _ in }
                            try Task.checkCancellation()
                            return try await textRuntime.polish(original, modelID: snapshot.localTextModel, style: snapshot.style.rawValue)
                        }
                        return try await server.polish(original, style: snapshot.style, configuration: .init(
                            endpoint: snapshot.serverEndpoint, model: snapshot.serverModel,
                            apiKey: MobileCredentialStore.read(endpoint: snapshot.serverEndpoint)))
                    }
                    polishTask = polishing
                    let polishResult = await polishing.result
                    if snapshot.polishMode == .local { await textRuntime.unload(); textModelID = nil }
                    do {
                        let result = try polishResult.get()
                        if mayPolish(snapshot) {
                            text = result
                            #if DEBUG
                            if isIntegrationRun { integrationPolishingCompleted = true }
                            #endif
                        }
                    }
                    catch {
                        try Task.checkCancellation()
                        if mayPolish(snapshot) { self.error = "Polishing was unavailable; local cleanup was kept. " + error.localizedDescription }
                    }
                }
                try Task.checkCancellation()
                let result = Transcript(text: text, model: snapshot.speechChoice.name)
                transcript = text; needsCopy = true
                if snapshot.historyEnabled && preferences.historyEnabled {
                    history.insert(result, at: 0); history = Array(history.prefix(30))
                    do { try MobilePaths.archive.save(history); syncTranscript(result) } catch { self.error = error.localizedDescription }
                }
                do { try MobilePaths.exchange?.publish(result) } catch { self.error = "Text is ready, but keyboard sharing failed. " + error.localizedDescription }
                message = "Text is ready. Open the wisprM keyboard to insert it, or paste from the clipboard."
                copyWhenActive()
            } catch {
                if error is CancellationError { message = "Cancelled. No text was inserted." }
                else { self.error = error.localizedDescription }
            }
        }
    }

    func openRewrite() {
        guard !busy, !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        rewrite.cancel()
        rewriteDirections = ""
        rewriteGoal = .defaultClarity
        switch preferences.polishMode {
        case .off, .appleIntelligence: rewriteProvider = .appleIntelligence
        case .local: rewriteProvider = .local
        case .server: rewriteProvider = .server
        }
        rewriteError = nil
        rewritePresented = true
    }

    func generateRewrite() {
        guard !busy, !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let source = transcript
        let customDirections = rewriteDirections
        let goal = rewriteGoal
        if goal == .custom && customDirections.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rewriteError = "Add directions for Custom, or choose a preset goal."
            return
        }
        let directions = goal.directions(custom: customDirections)
        let provider = rewriteProvider
        let snapshot = preferences
        let style = goal == .professional ? WritingStyle.professional : snapshot.style
        let maximumBytes = provider == .appleIntelligence ? 6_000 : provider == .local ? 32_000 : 64 * 1024
        do {
            _ = try IdeaRewritePrompt.input(text: source, directions: directions, maximumBytes: maximumBytes)
        } catch {
            rewriteError = error.localizedDescription
            return
        }
        let attempt = rewrite.begin(source: source)
        rewriteError = nil
        phase = .rewriting
        work = Task {
            defer { phase = .idle; work = nil; polishTask = nil; releaseSpeechIfNeeded() }
            guard !Task.isCancelled, rewritePresented, rewrite.isGenerating else { return }
            #if DEBUG
            integrationRewriteRequestCount += 1
            #endif
            let request = Task<String, Error> {
                try Task.checkCancellation()
                guard !provider.requiresForeground || UIApplication.shared.applicationState == .active else {
                    throw MobileFailure.message("Keep wisprM open while rewriting on this iPhone.")
                }
                guard !InferenceEnergyPolicy.cancelPolishing(mode: provider.polishMode, pressure: resourcePressure) else {
                    throw MobileFailure.message("Rewriting is unavailable under current memory or thermal pressure.")
                }
                if provider == .appleIntelligence {
                    let status = AppleIntelligencePolisher.availability(language: snapshot.language)
                    guard status.isAvailable else { throw MobileFailure.message(status.message) }
                    if !InferenceEnergyPolicy.retainSpeechForApple(
                        foreground: UIApplication.shared.applicationState == .active, pressure: resourcePressure) {
                        if let release = speechReleaseTask { await release.value }
                        await speech.unload(); loadedID = nil
                    }
                    return try await AppleIntelligencePolisher.rewrite(source, directions: directions,
                        language: snapshot.language, style: style.rawValue)
                }
                if provider == .local {
                    if let release = speechReleaseTask { await release.value }
                    try Task.checkCancellation()
                    await speech.unload(); loadedID = nil
                    try await textRuntime.prepare(id: snapshot.localTextModel, localDirectory: localTextDirectory(snapshot),
                        cacheDirectory: MobilePaths.models.appendingPathComponent("Text")) { _ in }
                    return try await textRuntime.rewrite(source, modelID: snapshot.localTextModel,
                        style: style.rawValue, directions: directions)
                }
                return try await server.rewrite(source, directions: directions, style: style,
                    configuration: .init(endpoint: snapshot.serverEndpoint, model: snapshot.serverModel,
                        apiKey: MobileCredentialStore.read(endpoint: snapshot.serverEndpoint)))
            }
            polishTask = request
            let result = await request.result
            if provider == .local { await textRuntime.unload(); textModelID = nil }
            do {
                let text = try result.get()
                try Task.checkCancellation()
                guard rewritePresented, rewriteProvider == provider, preferences == snapshot,
                      rewriteDirections == customDirections, rewriteGoal == goal else { rewrite.cancel(); return }
                if !rewrite.finish(text, attempt: attempt, currentText: transcript) {
                    rewriteError = "The rewrite could not be used. Your original text is unchanged."
                }
            } catch {
                rewrite.cancel()
                if !(error is CancellationError) && !Task.isCancelled {
                    rewriteError = error.localizedDescription
                }
            }
        }
    }

    func cancelRewrite() {
        if phase == .rewriting { polishTask?.cancel(); work?.cancel() }
        rewrite.cancel()
    }

    func dismissRewrite() {
        cancelRewrite()
        rewritePresented = false
    }

    func keepOriginalRewrite() { dismissRewrite() }

    func acceptRewrite() {
        guard !busy, let text = rewrite.accept(currentText: transcript) else { return }
        applyingRewrite = true
        transcript = text
        applyingRewrite = false
        let result = Transcript(text: text, model: "Idea rewrite")
        if preferences.historyEnabled {
            history.insert(result, at: 0); history = Array(history.prefix(30))
            rewriteHistoryID = result.id
            do { try MobilePaths.archive.save(history); syncTranscript(result) } catch { self.error = error.localizedDescription }
        }
        publishRewrite(result)
        rewritePresented = false
    }

    func undoRewrite() {
        guard !busy, rewrite.canUndo(currentText: transcript) else { return }
        if let id = rewriteHistoryID {
            do { try transcriptSync.remove(id) }
            catch { self.error = "History deletion could not finish. Your rewrite was kept. " + error.localizedDescription; return }
        }
        guard let original = rewrite.undo(currentText: transcript) else { return }
        applyingRewrite = true
        transcript = original
        applyingRewrite = false
        if let id = rewriteHistoryID {
            history.removeAll { $0.id == id }
            do { try MobilePaths.archive.save(history) } catch { self.error = error.localizedDescription }
        }
        rewriteHistoryID = nil
        publishRewrite(Transcript(text: original, model: "Original text"))
    }

    private func publishRewrite(_ result: Transcript) {
        do { try MobilePaths.exchange?.publish(result) }
        catch { self.error = "Text is ready, but keyboard sharing failed. " + error.localizedDescription }
        needsCopy = true
        message = "Text updated. Copy or share it, or use the wisprM keyboard."
        copyWhenActive()
    }

    private func mayPolish(_ captured: MobilePreferences) -> Bool {
        MobilePolishingConsent.allows(captured: captured, live: preferences)
    }
    private func endBackgroundWork() {
        let token = backgroundTask; backgroundTask = .invalid
        if token != .invalid { UIApplication.shared.endBackgroundTask(token) }
    }
    private func localTextDirectory(_ preferences: MobilePreferences) -> URL? {
        guard let path = preferences.localTextFolder else { return nil }
        return ModelReceipt(relativePath: path, bytes: 0).folder
    }

    var textModelStorageKey: String {
        "text:" + (preferences.localTextFolder ?? preferences.localTextModel.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Storage inspection belongs to the visible Models screen, never cold dictation startup.
    func refreshModelStorage() async {
        guard tab == 1, !busy else { return }
        let token = UUID()
        modelStorageRefreshID = token
        measuringModelStorage = true
        modelStorageError = nil
        defer { if modelStorageRefreshID == token { measuringModelStorage = false } }
        let root = MobilePaths.models
        let choices = SpeechChoice.presets + (preferences.customSpeechChoice.map { [$0] } ?? [])
        let folders = receipts.compactMapValues(\.folder)
        let textID = preferences.localTextModel
        let localText = localTextDirectory(preferences)
        let textKey = textModelStorageKey
        let scan = Task.detached(priority: .utility) { () throws -> ([String: ModelStorageUsage], ModelStorageUsage) in
            var measured: [String: ModelStorageUsage] = [:]
            for choice in choices {
                try Task.checkCancellation()
                if let folder = SpeechRuntime.cachedFolder(choice, directory: root, existing: folders[choice.id]) {
                    measured[choice.id] = try ModelStorageUsage.measure(folder)
                }
            }
            if let folder = TextRuntime.cachedFolder(id: textID, localDirectory: localText,
                                                      cacheDirectory: root.appendingPathComponent("Text")) {
                measured[textKey] = try ModelStorageUsage.measure(folder)
            }
            let total = FileManager.default.fileExists(atPath: root.path) ? try ModelStorageUsage.measure(root) : .zero
            return (measured, total)
        }
        do {
            let (measured, total) = try await withTaskCancellationHandler(operation: { try await scan.value },
                                                                         onCancel: { scan.cancel() })
            guard modelStorageRefreshID == token, !Task.isCancelled, tab == 1, !busy else { return }
            modelStorage = measured
            totalModelStorage = total
        } catch {
            guard modelStorageRefreshID == token, !Task.isCancelled, !(error is CancellationError) else { return }
            modelStorage = [:]
            totalModelStorage = nil
            modelStorageError = "Model storage could not be measured. Tap Refresh to try again."
        }
    }
    func copy() {
        guard !transcript.isEmpty else { return }
        TranscriptClipboardPolicy.copy(transcript)
        needsCopy = false; message = "Copied on this iPhone for 10 minutes. Paste your text into another app."
    }
    func copyWhenActive() {
        if let exchange = MobilePaths.exchange, (try? exchange.latest()) == nil { try? exchange.clear() }
        if needsCopy && !isIntegrationRun && UIApplication.shared.applicationState == .active { copy() }
    }
    func suspendLocalPolishing() {
        if phase == .polishing && preferences.polishMode.requiresForeground { polishTask?.cancel() }
        if phase == .rewriting && rewriteProvider.requiresForeground {
            cancelRewrite()
            rewriteError = "Rewriting stopped because wisprM became inactive. Your original text is unchanged."
        }
    }
    func sceneChanged(_ scene: ScenePhase) {
        if scene == .active {
            transcriptSync.syncNow()
            idleReleaseTask?.cancel(); idleReleaseTask = nil
            backgroundIdleExpired = false
            copyWhenActive()
            refreshAppleIntelligenceAvailability()
            // Returning from a paste must not trigger another expensive preload.
            restoreSelectedSpeechModelIfNeeded(trigger: .foregroundReturn)
        } else {
            suspendLocalPolishing()
            guard scene == .background else { return }
            cancelSpeculativeSpeechPreparation()
            idleReleaseTask?.cancel()
            idleReleaseTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(60)) }
                catch { return }
                guard let self, UIApplication.shared.applicationState == .background else { return }
                self.backgroundIdleExpired = true
                self.releaseSpeechIfNeeded()
                self.idleReleaseTask = nil
            }
        }
    }
    func dictateVisibilityChanged() {
        if tab != 0 { cancelSpeculativeSpeechPreparation() }
        else if !MobilePaths.integration { restoreSelectedSpeechModelIfNeeded() }
    }
    private func cancelSpeculativeSpeechPreparation() {
        if speculativeSpeechPreparation && !cachingTextModel { cancel() }
    }
    func handleResourcePressure() {
        guard resourcePressure != .normal else { return }
        requestResourceRelease()
    }
    func handleMemoryWarning() {
        requestResourceRelease()
    }
    private func requestResourceRelease() {
        pressureReleaseRequested = true
        #if DEBUG
        integrationResourcePressureDuringRun = true
        #endif
        cancelSpeculativeSpeechPreparation()
        if phase == .rewriting && InferenceEnergyPolicy.cancelPolishing(mode: rewriteProvider.polishMode, pressure: resourcePressure) {
            cancelRewrite()
            rewriteError = "Rewriting stopped to reduce memory or thermal pressure. Your original text is unchanged."
        }
        if phase == .polishing && InferenceEnergyPolicy.cancelPolishing(mode: preferences.polishMode, pressure: resourcePressure) {
            polishTask?.cancel()
        }
        releaseSpeechIfNeeded()
    }
    private func releaseSpeechIfNeeded() {
        guard !busy, speechReleaseTask == nil,
              pressureReleaseRequested || backgroundIdleExpired else { return }
        loadedID = nil
        speechReleaseTask = Task {
            // Invalidate readiness before awaiting; new preparation waits for this owner.
            await speech.unload()
            speechReleaseTask = nil
            pressureReleaseRequested = false
        }
    }
    func refreshAppleIntelligenceAvailability() {
        appleIntelligenceStatus = AppleIntelligencePolisher.availability(language: preferences.language)
    }
    func cancel() {
        if phase == .rewriting { cancelRewrite(); return }
        preparationProgressID = UUID()
        if phase == .recording { recorder.cancel(); phase = .idle; message = "Recording cancelled."; releaseSpeechIfNeeded(); return }
        guard busy else { return }
        phase = .cancelling; message = "Cancelling. Waiting for the current model operation to finish…"
        polishTask?.cancel(); work?.cancel()
    }
    func importAudio(_ source: URL) {
        guard !busy, ready else { error = "Load a speech model before importing audio."; return }
        phase = .preparing; message = "Importing audio…"
        let snapshot = preferences
        work = Task {
            let destination = MobilePaths.recordings.appendingPathComponent(UUID().uuidString).appendingPathExtension(source.pathExtension)
            let access = source.startAccessingSecurityScopedResource()
            defer { if access { source.stopAccessingSecurityScopedResource() } }
            let copy = Task.detached(priority: .utility) {
                let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size <= 100 * 1024 * 1024 else { throw MobileFailure.message("Imports are limited to 100 MB.") }
                try Task.checkCancellation()
                try FileManager.default.copyItem(at: source, to: destination)
                try Task.checkCancellation()
            }
            do {
                try await withTaskCancellationHandler { try await copy.value } onCancel: { copy.cancel() }
                try Task.checkCancellation()
                process(destination, snapshot: snapshot)
            } catch {
                try? FileManager.default.removeItem(at: destination)
                phase = .idle; work = nil
                if error is CancellationError { message = "Import cancelled." } else { self.error = error.localizedDescription }
            }
        }
    }
    func unload() {
        guard !busy else { return }
        phase = .preparing
        work = Task { await speech.unload(); await textRuntime.unload(); loadedID = nil; textModelID = nil; phase = .idle; work = nil; message = "Models unloaded. Downloaded files remain on this iPhone." }
    }
    func addWhisperRepository(_ repository: String, variant: String) {
        guard !busy else { return }
        let repository = repository.trimmingCharacters(in: .whitespacesAndNewlines)
        let variant = variant.trimmingCharacters(in: .whitespacesAndNewlines)
        guard repository.count <= 256, variant.count <= 128,
              repository.range(of: #"^[\w.-]+/[\w.-]+$"#, options: .regularExpression) != nil,
              variant.range(of: #"^[\w.-]+$"#, options: .regularExpression) != nil else {
            error = "Enter an owner/repository ID and the compatible WhisperKit variant folder name."; return
        }
        let choice = SpeechChoice(id: "custom-" + UUID().uuidString, name: variant, engine: .whisper, repository: repository, variant: variant)
        preferences.customSpeechChoice = choice; preferences.modelID = choice.id
    }
    func importModelFolder(_ source: URL, forText: Bool) {
        guard !busy else { return }
        let engine = preferences.speechChoice.engine
        phase = .preparing; message = "Importing model files…"; error = nil
        work = Task {
            defer { phase = .idle; work = nil }
            await speech.unload(); await textRuntime.unload(); loadedID = nil; textModelID = nil
            let access = source.startAccessingSecurityScopedResource()
            defer { if access { source.stopAccessingSecurityScopedResource() } }
            let relative = "Imported/" + UUID().uuidString
            let folder = MobilePaths.models.appendingPathComponent(relative)
            do { try MobilePaths.prepareModels() }
            catch { self.error = error.localizedDescription; return }
            let copy = Task.detached(priority: .utility) {
                try ModelFolderImport.copy(from: source, to: folder)
                return try ModelReceipt.measure(folder)
            }
            do {
                let bytes = try await withTaskCancellationHandler { try await copy.value } onCancel: { copy.cancel() }
                try Task.checkCancellation()
                if forText {
                    preferences.localTextFolder = relative
                    preferences.localTextModel = "Imported " + source.lastPathComponent
                    preferences.polishMode = .local
                } else {
                    let choice = SpeechChoice(id: "imported-" + UUID().uuidString, name: source.lastPathComponent,
                        engine: engine, repository: "local", variant: source.lastPathComponent)
                    preferences.customSpeechChoice = choice; preferences.modelID = choice.id
                    receipts[choice.id] = ModelReceipt(relativePath: relative, bytes: bytes); saveReceipts()
                }
                message = "Model files imported. Tap Load to validate and use them."
            } catch {
                try? FileManager.default.removeItem(at: folder)
                if error is CancellationError { message = "Model import cancelled." } else { self.error = error.localizedDescription }
            }
        }
    }
    func deleteModel(_ choice: SpeechChoice) {
        guard !busy, let folder = receipts[choice.id]?.folder else { return }
        phase = .preparing
        work = Task {
            defer { phase = .idle; work = nil }
            await speech.unload(); loadedID = nil
            do {
                if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
                receipts.removeValue(forKey: choice.id); saveReceipts(); message = "Downloaded model deleted."
            } catch { self.error = error.localizedDescription }
        }
    }
    func deleteAllModels() {
        guard !busy else { return }
        phase = .preparing
        work = Task {
            defer { phase = .idle; work = nil }
            await speech.unload(); await textRuntime.unload(); loadedID = nil; textModelID = nil
            do {
                if FileManager.default.fileExists(atPath: MobilePaths.models.path) { try FileManager.default.removeItem(at: MobilePaths.models) }
                receipts = [:]; preferences.localTextFolder = nil; preferences.customSpeechChoice = nil
                preferences.modelID = SpeechChoice.presets[0].id
                preferences.localTextModel = "mlx-community/Qwen2.5-0.5B-Instruct-4bit"
                saveReceipts(); message = "Managed model files, including partial downloads, were removed."
            } catch { self.error = error.localizedDescription }
        }
    }
    func clearHistory() {
        do { try transcriptSync.clear(); try MobilePaths.archive.clear(); history = [] }
        catch { self.error = "History deletion could not finish. Please retry. " + error.localizedDescription }
    }
    private func removeLocalHistory() {
        do {
            try transcriptSync.stopSavingHistory { try MobilePaths.archive.clear(); history = [] }
        } catch { self.error = "Local history could not be completely removed. Sync is off. " + error.localizedDescription }
    }
    func setTranscriptSyncEnabled(_ enabled: Bool) {
        if enabled {
            guard transcriptSync.available, !MobilePaths.integration else { return }
            preferences.historyEnabled = true
        }
        transcriptSync.setEnabled(enabled, importing: history.map {
            SyncedTranscript(id: $0.id, date: $0.date, text: $0.text, model: $0.model)
        })
    }
    private func syncTranscript(_ value: Transcript) {
        transcriptSync.add(SyncedTranscript(id: value.id, date: value.date, text: value.text, model: value.model))
    }
    func clearSharedText() {
        do { try MobilePaths.exchange?.clear(); message = "Shared keyboard transcript cleared." } catch { self.error = error.localizedDescription }
    }
    private func saveReceipts() { if let data = try? JSONEncoder().encode(receipts) { defaults.set(data, forKey: "mobile.models.v1") } }

    #if DEBUG
    func prepareRestorationTestIfRequested() {
        let args = ProcessInfo.processInfo.arguments
        guard MobilePaths.integration, args.contains("--integration-restore-check"),
              args.contains("--integration-forget-receipts") else { return }
        receipts = [:]; defaults.removeObject(forKey: "mobile.models.v1")
    }
    func reportRestorationIfRequested() async {
        if ProcessInfo.processInfo.arguments.contains("--integration-lifecycle-check") {
            unload()
            if let current = work { await current.value }
            var before = integrationSpeechPreparationCount
            sceneChanged(.background); sceneChanged(.active)
            if let current = work { await current.value }
            integrationLifecycleDeltas["foregroundPreparationDelta"] = integrationSpeechPreparationCount - before
            before = integrationSpeechPreparationCount
            tab = 2; dictateVisibilityChanged(); restoreSelectedSpeechModelIfNeeded()
            if let current = work { await current.value }
            integrationLifecycleDeltas["historyPreparationDelta"] = integrationSpeechPreparationCount - before
            before = integrationSpeechPreparationCount
            tab = 3; dictateVisibilityChanged(); restoreSelectedSpeechModelIfNeeded()
            if let current = work { await current.value }
            integrationLifecycleDeltas["settingsPreparationDelta"] = integrationSpeechPreparationCount - before
            tab = 0
        }
        guard ProcessInfo.processInfo.arguments.contains("--integration-restore-check") else { return }
        var report: [String: Any] = ["selectedModel": preferences.modelID, "loadedModel": loadedID ?? "",
            "ready": ready, "downloadAllowed": integrationSpeechDownloadAllowed,
            "cachedModel": cachedSpeechFolder != nil, "canDictate": canDictate, "error": error ?? "",
            "lowPowerMode": ProcessInfo.processInfo.isLowPowerModeEnabled,
            "thermalState": ProcessInfo.processInfo.thermalState.rawValue]
        report["speechPreparationCount"] = integrationSpeechPreparationCount
        report["modelStorageScanCount"] = integrationModelStorageScanCount
        report.merge(integrationLifecycleDeltas) { _, new in new }
        let file = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents/integration-restore.json")
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: file, options: .atomic)
        }
    }
    /// Developer integration path uses the same loader, decoder, formatter and result delivery.
    /// Test input must be a generated fixture in this app's Documents directory.
    func runIntegrationIfRequested() async {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "--integration-audio"), index + 1 < args.count else { return }
        let documents = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents", isDirectory: true)
        let input = args[index + 1]
        let file = (input.hasPrefix("/") ? URL(fileURLWithPath: input) : documents.appendingPathComponent(input)).standardizedFileURL
        guard file.path.hasPrefix(NSHomeDirectory() + "/Documents/"), !busy else { return }
        isIntegrationRun = true
        let idleTimerWasDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = idleTimerWasDisabled }
        preferences.polishMode = .off; preferences.historyEnabled = false; preferences.language = "auto"
        if let language = args.firstIndex(of: "--integration-language"), language + 1 < args.count {
            preferences.language = args[language + 1]
        }
        if let polishing = args.firstIndex(of: "--integration-polish-model"), polishing + 1 < args.count {
            preferences.localTextModel = args[polishing + 1]; preferences.localTextFolder = nil; preferences.polishMode = .local
        }
        if args.contains("--integration-apple-intelligence") { preferences.polishMode = .appleIntelligence }
        defer { preferences.polishMode = .off }
        if let engine = args.firstIndex(of: "--integration-model"), engine + 1 < args.count { preferences.modelID = args[engine + 1] }
        if args.contains("--integration-rewrite-check") { preferences.polishMode = .off }
        let started = Date()
        loadSpeech()
        if let current = work { await current.value }
        if ready, let cache = args.firstIndex(of: "--integration-cache-text-model"), cache + 1 < args.count {
            preferences.localTextModel = args[cache + 1]; preferences.localTextFolder = nil
            loadTextModel()
            if let current = work { await current.value }
        }
        integrationResourcePressureDuringRun = integrationResourcePressureDuringRun || resourcePressure != .normal
        if ready {
            process(file, snapshot: preferences)
            if let current = work { await current.value }
        }
        let rewriteReport = args.contains("--integration-rewrite-check") ? await runRewriteIntegration(args) : [:]
        refreshAppleIntelligenceAvailability()
        var result: [String: Any] = ["model": preferences.modelID, "text": transcript,
            "error": error ?? "", "seconds": Date().timeIntervalSince(started), "sharedContainer": MobilePaths.group != nil,
            "loadedModel": loadedID ?? "", "resourcePressureDuringRun": integrationResourcePressureDuringRun,
        "textCacheDownloadCompleted": integrationTextCacheDownloadCompleted,
        "textCacheDownloadRetainedSpeech": integrationTextCacheDownloadRetainedSpeech,
        "textModelLoaded": textModelID != nil,
            "recordingScreenAwakePolicyVerified": recorder.verifyRecordingScreenAwakePolicy(),
        "polishingProvider": preferences.polishMode.rawValue,
            "polishingCompleted": integrationPolishingCompleted, "unpolishedText": integrationUnpolishedText, "canDictate": canDictate,
            "appleIntelligenceAvailable": appleIntelligenceStatus.isAvailable, "appleIntelligenceStatus": appleIntelligenceStatus.message,
            "lowPowerMode": ProcessInfo.processInfo.isLowPowerModeEnabled,
            "thermalState": ProcessInfo.processInfo.thermalState.rawValue]
        result.merge(rewriteReport) { _, new in new }
        let output = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents/integration-result.json")
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) { try? data.write(to: output, options: .atomic) }
    }
    private func runRewriteIntegration(_ args: [String]) async -> [String: Any] {
        let source = transcript
        let historyEnabled = preferences.historyEnabled
        preferences.historyEnabled = true
        let originalHistory = [Transcript(text: source, model: "Generated fixture")]
        history = originalHistory
        try? MobilePaths.archive.save(history)
        defer {
            if !args.contains("--integration-rewrite-preview") { preferences.historyEnabled = historyEnabled }
        }
        let sharedBefore = try? MobilePaths.exchange?.latest()
        openRewrite()
        if let index = args.firstIndex(of: "--integration-rewrite-provider"), index + 1 < args.count,
           args[index + 1] == "local" {
            rewriteProvider = .local
        }
        if let index = args.firstIndex(of: "--integration-rewrite-directions"), index + 1 < args.count {
            rewriteGoal = .custom
            rewriteDirections = args[index + 1]
        }
        if let index = args.firstIndex(of: "--integration-rewrite-goal"), index + 1 < args.count {
            switch args[index + 1] {
            case "main-point-first": rewriteGoal = .mainPointFirst
            case "clear-story": rewriteGoal = .clearStory
            case "professional": rewriteGoal = .professional
            case "custom": rewriteGoal = .custom
            default: rewriteGoal = .defaultClarity
            }
        } else if rewriteDirections.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rewriteGoal = .defaultClarity
        }
        let requestsBeforeCancel = integrationRewriteRequestCount
        generateRewrite()
        cancelRewrite()
        if let current = work { await current.value }
        let cancelBeforeStartPreservedOriginal = transcript == source && rewrite.proposal == nil
            && integrationRewriteRequestCount == requestsBeforeCancel
        let unchangedAttempt = rewrite.begin(source: source)
        _ = rewrite.finish(source, attempt: unchangedAttempt, currentText: source)
        let wasUnchanged = rewrite.proposalIsUnchanged
        let copyBefore = needsCopy
        acceptRewrite()
        let unchangedProposalRejected = wasUnchanged && rewrite.proposalIsUnchanged && rewritePresented
            && transcript == source && needsCopy == copyBefore && history == originalHistory
            && (try? MobilePaths.exchange?.latest()) == sharedBefore
        generateRewrite()
        if let current = work { await current.value }
        let firstProposalAvailable = rewrite.proposal != nil
        let requestsBeforeRetry = integrationRewriteRequestCount
        generateRewrite()
        if let current = work { await current.value }
        let rerunFromPreviewVerified = firstProposalAvailable && integrationRewriteRequestCount == requestsBeforeRetry + 1
            && transcript == source && history == originalHistory
            && (try? MobilePaths.exchange?.latest()) == sharedBefore
        let proposal = rewrite.proposal ?? ""
        let proposalUnchanged = rewrite.proposalIsUnchanged
        let failure = rewriteError ?? ""
        let unchanged = transcript == source
        let historyUnchanged = history == originalHistory && (try? MobilePaths.archive.load()) == originalHistory
        let sharedUnchanged = (try? MobilePaths.exchange?.latest()) == sharedBefore
        if args.contains("--integration-rewrite-preview") {
            return ["rewriteRequested": true, "rewriteProposal": proposal, "rewriteError": failure]
        }
        acceptRewrite()
        let accepted = !proposal.isEmpty && transcript == proposal && rewrite.canUndo(currentText: transcript)
            && (try? MobilePaths.exchange?.latest())?.text == proposal
        undoRewrite()
        let restored = transcript == source && history == originalHistory && !canUndoRewrite
            && (try? MobilePaths.exchange?.latest())?.text == source
        return ["rewriteRequested": true, "rewriteProvider": rewriteProvider.rawValue,
            "rewriteOriginal": source, "rewriteProposal": proposal, "rewriteError": failure,
            "rewriteCompleted": !proposal.isEmpty && !proposalUnchanged,
            "rewriteGoal": rewriteGoal.rawValue, "rewriteProposalUnchanged": proposalUnchanged,
            "rewriteUnchangedProposalRejected": unchangedProposalRejected,
            "rewriteRerunFromPreviewVerified": rerunFromPreviewVerified, "rewritePreviewPreservedOriginal": unchanged,
            "rewritePreviewPreservedHistory": historyUnchanged, "rewritePreviewPreservedShared": sharedUnchanged,
            "rewriteAccepted": accepted, "rewriteUndoRestoredOriginal": restored,
            "rewriteCancelBeforeStartPreservedOriginal": cancelBeforeStartPreservedOriginal,
            "rewriteAutomaticPolishingMode": preferences.polishMode.rawValue]
    }
    #endif
}
