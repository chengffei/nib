import AppKit
import AVFoundation
import Speech

/// Speaking into the chat's box: what is heard appears in it word by word, grey until it is settled. Recognised on this
/// Mac, nothing is sent anywhere (macOS 26; before that the button starts the system's dictation).
@MainActor
final class VoiceInput: ObservableObject {
    enum State { case off, starting, listening, ending }
    enum Problem { case noMicrophone, noLanguage, failed }

    @Published private(set) var state = State.off
    /// How loud it was, a number from 0 to 1 every 50 ms, newest last.
    @Published private(set) var levels: [Float] = []
    @Published var problem: Problem?

    /// What is heard: a guess that the next one replaces, or a piece that stays.
    var onText: ((_ text: String, _ isFinal: Bool) -> Void)?
    private var run: (any VoiceRun)?
    private var turn = 0

    static var isAvailable: Bool {
        if #available(macOS 26, *) { return true }
        return false
    }

    /// The languages set up for the system's dictation, in the user's order; without any, those they read.
    static var languages: [String] {
        let dictation = UserDefaults(suiteName: "com.apple.speech.recognition.AppleSpeechRecognition.prefs")?.stringArray(forKey: "DictationIMPreferredLanguageIdentifiers") ?? []
        return dictation.isEmpty ? Locale.preferredLanguages : dictation
    }

    /// The language spoken: the one chosen, else the first of the user's.
    static var language: String {
        get { UserDefaults.standard.string(forKey: "voiceLanguage") ?? languages.first ?? "en_US" }
        set { UserDefaults.standard.set(newValue, forKey: "voiceLanguage") }
    }

    /// `file`: heard instead of the microphone, for trying it out (NIB_CHAT).
    func start(file: URL? = nil) {
        guard state == .off, #available(macOS 26, *) else { return }
        problem = nil
        levels = []
        state = .starting
        turn += 1
        let turn = turn
        Task { @MainActor in
            if file == nil {
                let allowed = await AVCaptureDevice.requestAccess(for: .audio)
                guard turn == self.turn else { return }
                guard allowed else { state = .off; problem = .noMicrophone; return }
            }
            let run = SpeechRun()
            do {
                try await run.start(language: Self.language, file: file) { [weak self] event in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.take(event, turn) } }
                }
                guard turn == self.turn else { await run.finish(); return }
                self.run = run
                state = .listening
            } catch {
                NibApp.log("voice: \(error)")
                await run.finish()
                guard turn == self.turn else { return }
                state = .off
                problem = error is SpeechRun.NoLanguage ? .noLanguage : .failed
            }
        }
    }

    /// Stops listening; returns once the last words are settled.
    func finish() async {
        switch state {
        case .off, .ending: return
        case .starting: turn += 1; state = .off
        case .listening:
            state = .ending
            await run?.finish()
            // The last piece was put on the main queue before this.
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            turn += 1
            run = nil
            state = .off
        }
    }

    private func take(_ event: VoiceEvent, _ turn: Int) {
        guard turn == self.turn else { return }
        switch event {
        case .level(let level):
            levels.append(level)
            if levels.count > 400 { levels.removeFirst(100) }
        case .text(let text, let isFinal): onText?(text, isFinal)
        case .stopped: Task { await finish() }
        }
    }
}

enum VoiceEvent: Sendable { case level(Float), text(String, isFinal: Bool), stopped }

private protocol VoiceRun: Sendable { func finish() async }

/// One stretch of listening: microphone → SpeechAnalyzer → text.
@available(macOS 26, *)
private final class SpeechRun: VoiceRun, @unchecked Sendable {
    struct NoLanguage: Error {}
    private struct NoAudio: Error {}

    private let engine = AVAudioEngine()
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var results: Task<Void, Never>?
    private var feeding: Task<Void, Never>?
    private var change: NSObjectProtocol?

    /// Names it would otherwise hear as common words.
    private static let words = ["Claude", "Claude Code", "Nib", "Markdown", "commit", "push", "merge", "branch", "PR", "PRD", "API", "Jira", "GitHub", "Opus", "Sonnet", "Haiku", "Fable"]

    func start(language: String, file: URL?, deliver: @escaping @Sendable (VoiceEvent) -> Void) async throws {
        guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: language)) else { throw NoLanguage() }
        let transcriber = DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [.punctuation], reportingOptions: [.volatileResults], attributeOptions: [])
        // The language comes with macOS or is fetched once, by macOS.
        if await !DictationTranscriber.installedLocales.contains(where: { $0.identifier == locale.identifier }) {
            try await AssetInventory.assetInstallationRequest(supporting: [transcriber])?.downloadAndInstall()
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else { throw NoLanguage() }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let context = AnalysisContext()
        context.contextualStrings[.general] = Self.words
        try await analyzer.setContext(context)
        let (stream, input) = AsyncStream.makeStream(of: AnalyzerInput.self)
        self.analyzer = analyzer
        self.input = input
        results = Task {
            do { for try await result in transcriber.results { deliver(.text(String(result.text.characters), isFinal: result.isFinal)) } }
            catch { deliver(.stopped) }
        }
        try await analyzer.start(inputSequence: stream)

        if let file {
            let audio = try AVAudioFile(forReading: file), feed = try Feed(from: audio.processingFormat, to: format, input: input, deliver: deliver)
            feeding = Task {
                let size = AVAudioFrameCount(audio.processingFormat.sampleRate / 20)
                while !Task.isCancelled, let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: size),
                      (try? audio.read(into: buffer, frameCount: size)) != nil, buffer.frameLength > 0 {
                    feed.take(buffer)
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
            return
        }
        let node = engine.inputNode, source = node.outputFormat(forBus: 0)
        guard source.sampleRate > 0, source.channelCount > 0 else { throw NoAudio() }
        let feed = try Feed(from: source, to: format, input: input, deliver: deliver)
        node.installTap(onBus: 0, bufferSize: AVAudioFrameCount(source.sampleRate / 20), format: source) { @Sendable buffer, _ in feed.take(buffer) }
        engine.prepare()
        try engine.start()
        // Another microphone was plugged in or this one went: the engine has stopped.
        change = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in deliver(.stopped) }
    }

    func finish() async {
        if let change { NotificationCenter.default.removeObserver(change) }
        change = nil
        feeding?.cancel()
        if engine.isRunning { engine.stop(); engine.inputNode.removeTap(onBus: 0) }
        input?.finish()
        do { try await analyzer?.finalizeAndFinishThroughEndOfInput() } catch { await analyzer?.cancelAndFinishNow() }
        await results?.value
    }
}

/// Turns the microphone's buffers into what the analyzer takes. Called on one audio thread.
@available(macOS 26, *)
private final class Feed: @unchecked Sendable {
    private let converter: AVAudioConverter, format: AVAudioFormat
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private let deliver: @Sendable (VoiceEvent) -> Void
    private var sum: Float = 0, count = 0
    private struct NoConverter: Error {}

    init(from source: AVAudioFormat, to format: AVAudioFormat, input: AsyncStream<AnalyzerInput>.Continuation, deliver: @escaping @Sendable (VoiceEvent) -> Void) throws {
        guard let converter = AVAudioConverter(from: source, to: format) else { throw NoConverter() }
        converter.primeMethod = .none
        (self.converter, self.format, self.input, self.deliver) = (converter, format, input, deliver)
    }

    func take(_ buffer: AVAudioPCMBuffer) {
        measure(buffer)
        let ratio = format.sampleRate / buffer.format.sampleRate
        guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16) else { return }
        nonisolated(unsafe) var next: AVAudioPCMBuffer? = buffer
        let status = converter.convert(to: converted, error: nil) { _, state in
            state.pointee = next == nil ? .noDataNow : .haveData
            defer { next = nil }
            return next
        }
        if status != .error, converted.frameLength > 0 { input.yield(AnalyzerInput(buffer: converted)) }
    }

    /// A level for each 50 ms, however long the buffers are.
    private func measure(_ buffer: AVAudioPCMBuffer) {
        guard let samples = buffer.floatChannelData?[0] else { return }
        let window = Int(buffer.format.sampleRate / 20)
        for index in 0..<Int(buffer.frameLength) {
            let sample = samples[index * buffer.stride]
            sum += sample * sample
            count += 1
            guard count >= window else { continue }
            let decibels = 10 * log10(max(sum / Float(count), 1e-9))
            deliver(.level(min(1, max(0, (decibels + 50) / 35))))
            sum = 0
            count = 0
        }
    }
}
