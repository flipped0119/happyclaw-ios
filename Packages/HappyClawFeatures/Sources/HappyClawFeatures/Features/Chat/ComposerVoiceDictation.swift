import Foundation
import Observation
import HappyClawCore
import HappyClawKit

#if os(iOS)
import AVFoundation
import Speech
#elseif os(macOS)
import AVFoundation
#endif

/// Multi-engine speech-to-text dictation controller with strict Swift 6 concurrency isolation:
/// - All real-time audio tap and speech callback closures are built in `nonisolated` helpers
///   so audio render threads never trap on `@MainActor` isolation checks.
/// - Explicit `.requestingPermission` state prevents re-entrant double-starts.
/// - Monotonic `sessionGeneration` + tracked `activeTranscriptionTask` guarantees cancelled or
///   stale transcriptions never overwrite the composer after switching sessions.
@MainActor
@Observable
final class ComposerVoiceDictation {
    enum State: Equatable {
        case idle
        case requestingPermission
        case recording
        case transcribing
    }

    static let defaultErrorAutoDismissDuration: Duration = .seconds(4)

    var state: State = .idle
    var isRecording: Bool { state == .recording }
    var isTranscribing: Bool { state == .transcribing }
    var isBusyOrActive: Bool { state != .idle }
    var errorMessage: String?
    var audioLevel: Float = 0
    var elapsedSeconds: Int = 0
    var activeEngineBadge: String = ""

    @ObservationIgnored private let errorAutoDismissDuration: Duration
    @ObservationIgnored private let errorDismissSleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var errorDismissTask: Task<Void, Never>?
    @ObservationIgnored private var errorGeneration: UInt64 = 0
    @ObservationIgnored private var lastDictatedText: String?

    init(
        errorAutoDismissDuration: Duration = ComposerVoiceDictation.defaultErrorAutoDismissDuration,
        errorDismissSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.errorAutoDismissDuration = errorAutoDismissDuration
        self.errorDismissSleep = errorDismissSleep
    }

    func presentError(_ message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            dismissError()
            return
        }
        errorGeneration &+= 1
        let token = errorGeneration
        errorDismissTask?.cancel()
        errorMessage = trimmed
        let duration = errorAutoDismissDuration
        let sleep = errorDismissSleep
        errorDismissTask = Task { @MainActor [weak self] in
            do {
                try await sleep(duration)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.errorGeneration == token else { return }
            self.errorMessage = nil
            self.errorDismissTask = nil
        }
    }

    func dismissError() {
        errorGeneration &+= 1
        errorDismissTask?.cancel()
        errorDismissTask = nil
        errorMessage = nil
        lastDictatedText = nil
    }

    func emitDictatedText(_ text: String, via handler: (@MainActor (String) -> Void)?) {
        lastDictatedText = text
        handler?(text)
    }

    /// Dismisses an active dictation error only on genuine user edits, ignoring the programmatic
    /// `onChange(of: composerText)` tick triggered when dictation emits a partial transcript right
    /// before failing.
    func handleComposerTextChanged(from oldValue: String, to newValue: String) {
        guard oldValue != newValue else { return }
        if let dictated = lastDictatedText, newValue == dictated {
            lastDictatedText = nil
            return
        }
        lastDictatedText = nil
        if errorMessage != nil {
            dismissError()
        }
    }

    func failAndCancel(_ message: String) {
        cancel(clearError: false)
        presentError(message)
    }

    #if os(iOS) || os(macOS)
    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private let sampleBuffer = ThreadSafeSampleBuffer()
    @ObservationIgnored private var timerTask: Task<Void, Never>?
    @ObservationIgnored private var activeTranscriptionTask: Task<Void, Never>?
    @ObservationIgnored private var doubaoChunkTask: Task<Void, Never>?
    @ObservationIgnored private var doubaoClient: DoubaoStreamingASRClient?
    @ObservationIgnored private var activeEngineMode: HCVoiceEngine = .serverAuto
    @ObservationIgnored private var baseDraftPrefix: String = ""
    @ObservationIgnored private var latestDoubaoTranscript: String = ""
    @ObservationIgnored private weak var activeStore: AppStore?
    @ObservationIgnored private var onTextUpdateHandler: (@MainActor (String) -> Void)?
    @ObservationIgnored private(set) var sessionGeneration: UInt64 = 0
    @ObservationIgnored private var identityGeneration = UUID()
    @ObservationIgnored private var sessionKey: String?

    func finishTranscription(generation: UInt64) {
        // Cleanup belongs to the voice request, regardless of Task cancellation.
        guard sessionGeneration == generation else { return }
        state = .idle
        elapsedSeconds = 0
    }

    private func isCurrentSession(_ generation: UInt64) -> Bool {
        sessionGeneration == generation && activeStore?.isCurrentGeneration(identityGeneration) == true
            && activeStore?.activeSessionKey == sessionKey
    }
    #endif

    /// Guards `AVAudioInputNode.installTap` against invalid hardware formats (e.g. Bluetooth HFP
    /// route switching or no-mic simulators where `sampleRate == 0` or `channelCount == 0`),
    /// which otherwise raise an uncaught Objective-C `NSInvalidArgumentException`.
    nonisolated static func isValidInputFormat(sampleRate: Double, channelCount: UInt32) -> Bool {
        sampleRate > 0 && sampleRate.isFinite && channelCount > 0
    }

    #if os(iOS)
    @ObservationIgnored private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var recognitionTask: SFSpeechRecognitionTask?
    #endif

    func toggle(
        store: AppStore,
        currentText: String,
        onTextUpdate: @escaping @MainActor (String) -> Void
    ) {
        switch state {
        case .requestingPermission:
            // Ignore re-entrant taps while awaiting system permission prompt.
            return
        case .recording:
            let gen = sessionGeneration
            activeTranscriptionTask?.cancel()
            activeTranscriptionTask = Task { @MainActor [weak self] in
                await self?.finishRecordingAndTranscribe(expectedGeneration: gen)
            }
        case .transcribing:
            cancel()
        case .idle:
            let gen = nextGeneration()
            state = .requestingPermission
            activeTranscriptionTask?.cancel()
            activeTranscriptionTask = Task { @MainActor [weak self] in
                await self?.start(
                    expectedGeneration: gen,
                    store: store,
                    currentText: currentText,
                    onTextUpdate: onTextUpdate
                )
            }
        }
    }

    func cancel(clearError: Bool = true) {
        if clearError {
            dismissError()
        }
        #if os(iOS) || os(macOS)
        _ = nextGeneration()
        activeTranscriptionTask?.cancel()
        activeTranscriptionTask = nil
        timerTask?.cancel()
        timerTask = nil
        doubaoChunkTask?.cancel()
        doubaoChunkTask = nil

        teardownAudioEngineOnly()
        #if os(iOS)
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        #endif
        deactivateAudioSession()

        if let client = doubaoClient {
            doubaoClient = nil
            Task { await client.cancelImmediately() }
        }
        sampleBuffer.clear()
        audioLevel = 0
        elapsedSeconds = 0
        state = .idle
        activeEngineBadge = ""
        onTextUpdateHandler = nil
        activeStore = nil
        #endif
    }

    private func nextGeneration() -> UInt64 {
        #if os(iOS) || os(macOS)
        sessionGeneration &+= 1
        return sessionGeneration
        #else
        return 0
        #endif
    }

    private func start(
        expectedGeneration: UInt64,
        store: AppStore,
        currentText: String,
        onTextUpdate: @escaping @MainActor (String) -> Void
    ) async {
        #if os(iOS) || os(macOS)
        dismissError()
        activeStore = store
        identityGeneration = store.loginGeneration
        sessionKey = store.activeSessionKey
        onTextUpdateHandler = onTextUpdate

        guard await Self.requestMicrophonePermissionNonisolated() else {
            if isCurrentSession(expectedGeneration) {
                state = .idle
                presentError("请在系统设置中允许 HappyClaw 访问麦克风。")
            }
            return
        }
        guard isCurrentSession(expectedGeneration), !Task.isCancelled else { return }

        let resolvedMode = await resolveEffectiveEngine(store: store)
        guard isCurrentSession(expectedGeneration), !Task.isCancelled else { return }

        activeEngineMode = resolvedMode
        activeEngineBadge = badgeLabel(for: resolvedMode, store: store)
        baseDraftPrefix = currentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? ""
            : "\(currentText) "
        latestDoubaoTranscript = ""

        switch resolvedMode {
        case .appleSystem:
            #if os(iOS)
            await startAppleSystemDictation(expectedGeneration: expectedGeneration, onTextUpdate: onTextUpdate)
            #else
            state = .idle
            presentError("macOS 端请选择服务端、OpenAI 兼容、豆包 2.0 或端侧离线模型进行语音识别。")
            #endif

        case .doubaoSAUC:
            await startDoubaoStreaming(expectedGeneration: expectedGeneration, store: store, onTextUpdate: onTextUpdate)

        case .serverAuto, .openAICompatible, .onDeviceOffline:
            await startPCM16Recording(expectedGeneration: expectedGeneration)
        }
        #endif
    }

    private func resolveEffectiveEngine(store: AppStore) async -> HCVoiceEngine {
        let preferred = store.voicePreferences.engine
        if preferred != .serverAuto {
            return preferred
        }
        if !store.isDemoMode {
            if !store.serverAudioTranscribeStatus.configured {
                await store.refreshServerAudioTranscribeStatus()
            }
            if store.serverAudioTranscribeStatus.configured {
                return .serverAuto
            }
        }
        let offlineModel = store.voicePreferences.onDeviceModel
        if OnDeviceASRRecognizer.isRuntimeAvailable,
           await OnDeviceASRModelStore.shared.isInstalled(modelId: offlineModel.id, requiredFiles: offlineModel.requiredFiles) {
            return .onDeviceOffline
        }
        return .appleSystem
    }

    private func badgeLabel(for mode: HCVoiceEngine, store: AppStore) -> String {
        switch mode {
        case .serverAuto:
            let model = store.serverAudioTranscribeStatus.model ?? "Qwen3-ASR"
            return "服务端 · \(model)"
        case .openAICompatible:
            let tail = store.voicePreferences.openAIModel.split(separator: "/").last.map(String.init) ?? "ASR"
            return tail
        case .doubaoSAUC:
            return "豆包 2.0 流式"
        case .onDeviceOffline:
            switch store.voicePreferences.onDeviceModel {
            case .senseVoiceSmallInt8: return "端侧 SenseVoice"
            case .paraformerZhSmallInt8: return "端侧 Paraformer"
            }
        case .appleSystem:
            return "系统听写"
        }
    }

    #if os(iOS) || os(macOS)
    private func startPCM16Recording(expectedGeneration: UInt64) async {
        sampleBuffer.clear()
        do {
            // Strict ordering: teardown old engine -> activate audio session -> install tap -> start engine.
            teardownAudioEngineOnly()
            try configureAudioSessionForRecording()
            let engine = AVAudioEngine()
            audioEngine = engine
            let bufferRef = sampleBuffer
            try Self.installResampledTapNonisolated(
                on: engine,
                buffer: bufferRef
            ) { [weak self] level in
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrentSession(expectedGeneration) else { return }
                    self.audioLevel = level
                }
            }
            engine.prepare()
            try engine.start()
            state = .recording
            startElapsedTimer(expectedGeneration: expectedGeneration)
        } catch {
            failAndCancel("启动录音失败：\(error.localizedDescription)")
        }
    }

    private func startDoubaoStreaming(
        expectedGeneration: UInt64,
        store: AppStore,
        onTextUpdate: @escaping @MainActor (String) -> Void
    ) async {
        let prefs = store.voicePreferences
        let accessKey = store.doubaoASRAccessKey
        guard let url = URL(string: prefs.doubaoEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              !prefs.doubaoAppKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !accessKey.isEmpty else {
            state = .idle
            presentError(DoubaoASRError.missingCredentials.errorDescription ?? "请先配置豆包语音 App Key 与 Access Key。")
            return
        }

        let client = DoubaoStreamingASRClient(
            endpointURL: url,
            appKey: prefs.doubaoAppKey.trimmingCharacters(in: .whitespacesAndNewlines),
            accessKey: accessKey,
            resourceId: prefs.doubaoResourceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "volc.seedasr.sauc.duration"
                : prefs.doubaoResourceId.trimmingCharacters(in: .whitespacesAndNewlines),
            language: prefs.language == "en" ? "en-US" : "zh-CN"
        )
        doubaoClient = client
        sampleBuffer.clear()

        do {
            try await client.connect(
                onPartialText: { [weak self] text in
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.isCurrentSession(expectedGeneration),
                              self.state == .recording else { return }
                        self.latestDoubaoTranscript = text
                        self.emitDictatedText(self.baseDraftPrefix + text, via: onTextUpdate)
                    }
                },
                onError: { [weak self] errMsg in
                    Task { @MainActor [weak self] in
                        guard let self, self.isCurrentSession(expectedGeneration) else { return }
                        self.failAndCancel(errMsg)
                    }
                }
            )
            guard isCurrentSession(expectedGeneration), !Task.isCancelled else {
                await client.cancelImmediately()
                return
            }

            teardownAudioEngineOnly()
            try configureAudioSessionForRecording()
            let engine = AVAudioEngine()
            audioEngine = engine
            let bufferRef = sampleBuffer
            try Self.installResampledTapNonisolated(
                on: engine,
                buffer: bufferRef
            ) { [weak self] level in
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrentSession(expectedGeneration) else { return }
                    self.audioLevel = level
                }
            }
            engine.prepare()
            try engine.start()

            state = .recording
            startElapsedTimer(expectedGeneration: expectedGeneration)

            // Run PCM16 encoding & WebSocket uploads off the MainActor to keep typing/scrolling fluid.
            doubaoChunkTask = Task.detached(priority: .userInitiated) { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(200))
                    guard let self else { break }
                    let activeClient = await MainActor.run {
                        self.isCurrentSession(expectedGeneration) ? self.doubaoClient : nil
                    }
                    guard let activeClient else { break }
                    let chunk = bufferRef.drain()
                    if !chunk.isEmpty {
                        do {
                            let pcm = PCM16WAVEncoder.encodePCM16(samples: chunk)
                            try await activeClient.sendPCM16Chunk(pcm)
                        } catch {
                            await MainActor.run {
                                guard self.isCurrentSession(expectedGeneration) else { return }
                                self.failAndCancel(error.localizedDescription)
                            }
                            break
                        }
                    }
                }
            }
        } catch {
            if isCurrentSession(expectedGeneration) {
                failAndCancel("连接豆包 2.0 失败：\(error.localizedDescription)")
            }
        }
    }

    private func finishRecordingAndTranscribe(expectedGeneration: UInt64) async {
        guard state == .recording, isCurrentSession(expectedGeneration) else { return }
        teardownAudioEngineOnly()
        deactivateAudioSession()
        timerTask?.cancel()
        timerTask = nil
        audioLevel = 0

        switch activeEngineMode {
        case .appleSystem:
            #if os(iOS)
            recognitionRequest?.endAudio()
            recognitionRequest = nil
            recognitionTask?.finish()
            recognitionTask = nil
            #endif
            state = .idle
            return

        case .doubaoSAUC:
            state = .transcribing
            doubaoChunkTask?.cancel()
            doubaoChunkTask = nil
            defer { finishTranscription(generation: expectedGeneration) }
            if let client = doubaoClient {
                doubaoClient = nil
                do {
                    let remaining = sampleBuffer.drain()
                    if !remaining.isEmpty {
                        try await client.sendPCM16Chunk(PCM16WAVEncoder.encodePCM16(samples: remaining))
                    }
                    let finalText = try await client.finishAndClose(timeoutSeconds: 3.0)
                    guard isCurrentSession(expectedGeneration), !Task.isCancelled else { return }
                    let resolved = finalText.isEmpty ? latestDoubaoTranscript : finalText
                    if !resolved.isEmpty {
                        emitDictatedText(baseDraftPrefix + resolved, via: onTextUpdateHandler)
                    }
                } catch {
                    guard isCurrentSession(expectedGeneration), !Task.isCancelled else { return }
                    presentError(error.localizedDescription)
                }
            }
            return

        case .serverAuto, .openAICompatible, .onDeviceOffline:
            let samples = sampleBuffer.drain()
            guard samples.count >= 1600 else {
                state = .idle
                return
            }
            state = .transcribing
            defer { finishTranscription(generation: expectedGeneration) }
            guard let store = activeStore else { return }
            let prefs = store.voicePreferences
            let lang = prefs.language == "auto" ? nil : prefs.language
            let prompt = prefs.promptHotwords.trimmingCharacters(in: .whitespacesAndNewlines)

            do {
                let transcript: String
                switch activeEngineMode {
                case .serverAuto:
                    let wav = PCM16WAVEncoder.encodeWAV(samples: samples, sampleRate: 16_000)
                    let res = try await store.transcribeAudioOnServer(
                        wavData: wav,
                        language: lang,
                        prompt: prompt.isEmpty ? nil : prompt
                    )
                    transcript = res.text

                case .openAICompatible:
                    guard let endpoint = URL(string: prefs.openAIEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                        throw HappyClawAPIError.invalidBaseURL
                    }
                    let wav = PCM16WAVEncoder.encodeWAV(samples: samples, sampleRate: 16_000)
                    let res = try await HappyClawAPIClient.transcribeViaOpenAICompatible(
                        endpointURL: endpoint,
                        apiKey: store.openAIASRApiKey,
                        model: prefs.openAIModel,
                        wavData: wav,
                        language: lang,
                        prompt: prompt.isEmpty ? nil : prompt
                    )
                    transcript = res.text

                case .onDeviceOffline:
                    let model = prefs.onDeviceModel
                    let arch: OnDeviceASRRecognizer.Architecture = (model == .senseVoiceSmallInt8) ? .senseVoice : .paraformer
                    transcript = try await OnDeviceASRRecognizer.shared.transcribe(
                        samples16k: samples,
                        modelId: model.id,
                        requiredFiles: model.requiredFiles,
                        architecture: arch,
                        language: prefs.language
                    )

                default:
                    transcript = ""
                }

                guard isCurrentSession(expectedGeneration), !Task.isCancelled else { return }
                let cleaned = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    emitDictatedText(baseDraftPrefix + cleaned, via: onTextUpdateHandler)
                } else {
                    presentError("未识别到清晰语音，请重试。")
                }
            } catch {
                guard isCurrentSession(expectedGeneration), !Task.isCancelled else { return }
                presentError(error.localizedDescription)
            }
        }
    }

    private func configureAudioSessionForRecording() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: .duckOthers)
        try session.setActive(true, options: .notifyOthersOnDeactivation)
        #endif
    }

    private func teardownAudioEngineOnly() {
        if let engine = audioEngine {
            if engine.isRunning {
                engine.stop()
            }
            engine.inputNode.removeTap(onBus: 0)
            audioEngine = nil
        }
    }

    private func deactivateAudioSession() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    private func startElapsedTimer(expectedGeneration: UInt64) {
        elapsedSeconds = 0
        timerTask?.cancel()
        timerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled,
                      let self,
                      self.isCurrentSession(expectedGeneration),
                      self.state == .recording else { break }
                self.elapsedSeconds += 1
            }
        }
    }

    // MARK: - Nonisolated Audio Thread Helpers (Swift 6 Strict Concurrency Safe)

    private nonisolated static func requestMicrophonePermissionNonisolated() async -> Bool {
        #if os(iOS)
        return await AVAudioApplication.requestRecordPermission()
        #elseif os(macOS)
        return await withCheckedContinuation { cont in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                cont.resume(returning: granted)
            }
        }
        #endif
    }

    /// Installed outside `@MainActor` so the real-time CoreAudio render thread never asserts
    /// main-actor isolation under Swift 6 runtime checks.
    private nonisolated static func installResampledTapNonisolated(
        on engine: AVAudioEngine,
        buffer: ThreadSafeSampleBuffer,
        onLevel: @escaping @Sendable (Float) -> Void
    ) throws {
        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard Self.isValidInputFormat(sampleRate: hwFormat.sampleRate, channelCount: hwFormat.channelCount) else {
            throw NSError(domain: "HappyClawVoice", code: -1, userInfo: [NSLocalizedDescriptionKey: "当前麦克风输入格式暂不可用，请重试。"])
        }
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: hwFormat, to: targetFormat) else {
            throw NSError(domain: "HappyClawVoice", code: -2, userInfo: [NSLocalizedDescriptionKey: "无法创建 16kHz 重采样器"])
        }

        inputNode.installTap(onBus: 0, bufferSize: 2048, format: hwFormat) { pcmBuffer, _ in
            let ratio = 16_000.0 / hwFormat.sampleRate
            let outCapacity = AVAudioFrameCount(max(256, ceil(Double(pcmBuffer.frameLength) * ratio) + 64))
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { return }

            var error: NSError?
            var consumed = false
            converter.convert(to: outBuffer, error: &error) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return pcmBuffer
            }
            guard error == nil, outBuffer.frameLength > 0, let channelData = outBuffer.floatChannelData?[0] else { return }
            let count = Int(outBuffer.frameLength)
            var samples = [Float](repeating: 0, count: count)
            var sumSq: Float = 0
            for i in 0 ..< count {
                let v = channelData[i]
                samples[i] = v
                sumSq += v * v
            }
            buffer.append(samples)
            let rms = sqrt(sumSq / Float(max(1, count)))
            let db = 20 * log10(max(rms, 0.0001))
            let normalized = max(0, min(1, (db + 50) / 45))
            onLevel(normalized)
        }
    }
    #endif

    #if os(iOS)
    private nonisolated static func requestSpeechAuthorizationNonisolated() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status)
            }
        }
    }

    private nonisolated static func installAppleSpeechTapNonisolated(
        on engine: AVAudioEngine,
        request: SFSpeechAudioBufferRecognitionRequest,
        onLevel: @escaping @Sendable (Float) -> Void
    ) throws {
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard Self.isValidInputFormat(sampleRate: format.sampleRate, channelCount: format.channelCount) else {
            throw NSError(domain: "HappyClawVoice", code: -1, userInfo: [NSLocalizedDescriptionKey: "当前麦克风输入格式暂不可用，请重试。"])
        }
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
            if let ch = buffer.floatChannelData?[0], buffer.frameLength > 0 {
                let count = Int(buffer.frameLength)
                var sumSq: Float = 0
                for i in 0 ..< count { sumSq += ch[i] * ch[i] }
                let rms = sqrt(sumSq / Float(max(1, count)))
                let db = 20 * log10(max(rms, 0.0001))
                onLevel(max(0, min(1, (db + 50) / 45)))
            }
        }
    }

    private nonisolated static func startSpeechRecognitionTaskNonisolated(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechAudioBufferRecognitionRequest,
        onResult: @escaping @Sendable (String?, Bool, Bool) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            if let result {
                onResult(result.bestTranscription.formattedString, result.isFinal, false)
            } else if error != nil {
                onResult(nil, true, true)
            }
        }
    }

    private func startAppleSystemDictation(
        expectedGeneration: UInt64,
        onTextUpdate: @escaping @MainActor (String) -> Void
    ) async {
        let speechAuth = await Self.requestSpeechAuthorizationNonisolated()
        guard isCurrentSession(expectedGeneration), !Task.isCancelled else { return }
        guard speechAuth == .authorized else {
            state = .idle
            presentError("请在系统设置中开启语音识别权限。")
            return
        }
        let language = activeStore?.voicePreferences.language ?? "auto"
        let locale = language == "auto" ? Locale.current : Locale(identifier: language)
        let recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer()
        guard let recognizer, recognizer.isAvailable else {
            state = .idle
            presentError("当前系统听写服务暂不可用。")
            return
        }

        do {
            teardownAudioEngineOnly()
            try configureAudioSessionForRecording()
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            self.recognitionRequest = request

            let engine = AVAudioEngine()
            audioEngine = engine
            try Self.installAppleSpeechTapNonisolated(on: engine, request: request) { [weak self] level in
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrentSession(expectedGeneration) else { return }
                    self.audioLevel = level
                }
            }
            engine.prepare()
            try engine.start()
            state = .recording
            startElapsedTimer(expectedGeneration: expectedGeneration)

            recognitionTask = Self.startSpeechRecognitionTaskNonisolated(
                recognizer: recognizer,
                request: request
            ) { [weak self] transcript, isFinal, failed in
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrentSession(expectedGeneration) else { return }
                    if let transcript, !transcript.isEmpty {
                        self.emitDictatedText(self.baseDraftPrefix + transcript, via: onTextUpdate)
                    }
                    if failed {
                        self.failAndCancel("系统听写失败，请重试。")
                    } else if isFinal {
                        self.cancel()
                    }
                }
            }
        } catch {
            failAndCancel("启动系统听写失败：\(error.localizedDescription)")
        }
    }
    #endif
}

private final class ThreadSafeSampleBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []

    func append(_ newSamples: [Float]) {
        lock.withLock {
            if samples.count < 16_000 * 300 {
                samples.append(contentsOf: newSamples)
            }
        }
    }

    func drain() -> [Float] {
        lock.withLock {
            let copy = samples
            samples.removeAll(keepingCapacity: false)
            return copy
        }
    }

    func clear() {
        lock.withLock {
            samples.removeAll(keepingCapacity: false)
        }
    }
}
