import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Dedicated Voice Input & On-Demand Offline ASR Model manager:
/// - Server-side ASR proxy (e.g., self-hosted Qwen3-ASR 1.7B)
/// - OpenAI-compatible ASR endpoints (SiliconFlow SenseVoice, Groq Whisper, OpenAI, custom)
/// - ByteDance Doubao Streaming ASR 2.0 (SAUC WebSocket v3)
/// - On-demand downloadable open-source offline `sherpa-onnx` models (0 MB in initial IPA)
/// - Live recording test bar with audio level meter
struct VoiceInputSettingsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette

    @State private var openAIKeyDraft: String = ""
    @State private var doubaoAccessKeyDraft: String = ""
    @State private var keySavedNotice: String?
    @FocusState private var focusedSecretField: SecretField?
    @State private var installedModels: Set<HCOnDeviceASRModel> = []

    private enum SecretField: Hashable {
        case openAIKey
        case doubaoAccessKey
    }
    @State private var installedBytesByModel: [HCOnDeviceASRModel: Int64] = [:]
    @State private var downloadingModel: HCOnDeviceASRModel?
    @State private var downloadProgress: Double = 0
    @State private var downloadError: String?
    @State private var testDictation = ComposerVoiceDictation()
    @State private var testTranscript: String = ""

    var body: some View {
        @Bindable var bindableStore = store

        Form {
            // 1. Engine Selector
            Section {
                ForEach(HCVoiceEngine.allCases) { engine in
                    let selected = store.voicePreferences.engine == engine
                    Button {
                        HCHaptics.selection()
                        store.voicePreferences.engine = engine
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: engine.systemImage)
                                .hcScaledFont(size: 16, weight: .semibold)
                                .foregroundStyle(selected ? palette.accent : palette.textSecondary)
                                .frame(width: 28, height: 28)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(selected ? palette.accentSoft : palette.surface)
                                )

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(engine.displayName)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(palette.textPrimary)
                                    if engine == .serverAuto && store.serverAudioTranscribeStatus.configured {
                                        HCStatusBadge(store.serverAudioTranscribeStatus.model ?? "已就绪", tone: .success)
                                    } else if engine == .onDeviceOffline && !installedModels.isEmpty {
                                        HCStatusBadge("已下载", tone: .accent)
                                    }
                                }
                                Text(engine.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(palette.textSecondary)
                            }
                            Spacer()
                            if selected {
                                Image(systemName: "checkmark")
                                    .fontWeight(.semibold)
                                    .foregroundStyle(palette.accent)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            } header: {
                Text("语音识别引擎")
            } footer: {
                if store.voicePreferences.engine == .serverAuto {
                    if store.serverAudioTranscribeStatus.configured {
                        Text("当前已自动检测到服务端转写引擎（\(store.serverAudioTranscribeStatus.model ?? "qwen3")），聊天点击麦克风即可免配置使用。")
                    } else {
                        Text("当前服务端未开启 HAPPYCLAW_ASR_URL，将自动优先使用已下载的端侧离线模型，若未下载则回退 Apple 系统听写。")
                    }
                }
            }

            // 2. OpenAI-Compatible Custom ASR Configuration
            if store.voicePreferences.engine == .openAICompatible {
                Section {
                    Menu {
                        ForEach(HCOpenAIASRPreset.allCases) { preset in
                            Button(preset.title) {
                                HCHaptics.selection()
                                store.voicePreferences.openAIEndpointURL = preset.endpointURL
                                store.voicePreferences.openAIModel = preset.model
                            }
                        }
                    } label: {
                        Label("快速套用常用服务商预设", systemImage: "wand.and.stars")
                            .foregroundStyle(palette.accent)
                    }

                    TextField("转写端点 URL", text: $bindableStore.voicePreferences.openAIEndpointURL)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()

                    TextField("模型名称（如 FunAudioLLM/SenseVoiceSmall）", text: $bindableStore.voicePreferences.openAIModel)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()

                    SecureField("API Key（安全存储于系统钥匙串）", text: $openAIKeyDraft)
                        .focused($focusedSecretField, equals: .openAIKey)
                        .submitLabel(.done)
                        .onSubmit {
                            store.openAIASRApiKey = openAIKeyDraft
                            keySavedNotice = "OpenAI 兼容 API Key 已安全存入系统钥匙串"
                        }
                        .onChange(of: focusedSecretField) { oldVal, newVal in
                            if oldVal == .openAIKey && newVal != .openAIKey {
                                store.openAIASRApiKey = openAIKeyDraft
                                keySavedNotice = "OpenAI 兼容 API Key 已安全存入系统钥匙串"
                            }
                        }
                    if let keySavedNotice, store.voicePreferences.engine == .openAICompatible {
                        Label(keySavedNotice, systemImage: "checkmark.shield.fill")
                            .font(.caption)
                            .foregroundStyle(palette.success)
                    }
                } header: {
                    Text("OpenAI 兼容转写配置")
                } footer: {
                    Text("兼容所有 `/v1/audio/transcriptions` 接口，API Key 仅保存在本机 Keychain，不会同步到 iCloud 或服务端。")
                }
            }

            // 3. ByteDance Doubao Streaming ASR 2.0 (SAUC)
            if store.voicePreferences.engine == .doubaoSAUC {
                Section {
                    TextField("WebSocket 地址", text: $bindableStore.voicePreferences.doubaoEndpointURL)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()

                    TextField("App Key（X-Api-App-Key）", text: $bindableStore.voicePreferences.doubaoAppKey)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()

                    SecureField("Access Key（X-Api-Access-Key，存钥匙串）", text: $doubaoAccessKeyDraft)
                        .focused($focusedSecretField, equals: .doubaoAccessKey)
                        .submitLabel(.done)
                        .onSubmit {
                            store.doubaoASRAccessKey = doubaoAccessKeyDraft
                            keySavedNotice = "豆包 Access Key 已安全存入系统钥匙串"
                        }
                        .onChange(of: focusedSecretField) { oldVal, newVal in
                            if oldVal == .doubaoAccessKey && newVal != .doubaoAccessKey {
                                store.doubaoASRAccessKey = doubaoAccessKeyDraft
                                keySavedNotice = "豆包 Access Key 已安全存入系统钥匙串"
                            }
                        }
                    if let keySavedNotice, store.voicePreferences.engine == .doubaoSAUC {
                        Label(keySavedNotice, systemImage: "checkmark.shield.fill")
                            .font(.caption)
                            .foregroundStyle(palette.success)
                    }

                    TextField("Resource ID（默认 volc.seedasr.sauc.duration）", text: $bindableStore.voicePreferences.doubaoResourceId)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                } header: {
                    Text("火山引擎豆包流式识别 2.0（SAUC）")
                } footer: {
                    Text("实时 16kHz PCM 分片流式上行、边说边出字并自动加标点。凭证请在火山引擎「豆包语音」控制台获取。")
                }
            }

            // 4. On-Demand Downloadable On-Device Open-Source Models (Always accessible)
            Section {
                if !OnDeviceASRRecognizer.isRuntimeAvailable {
                    Label("当前构建未链接 SherpaOnnx 离线推理框架，端侧模型已禁用。", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(palette.warning)
                }

                Toggle("国内镜像加速下载（hf-mirror.com）", isOn: $bindableStore.voicePreferences.useHuggingFaceMirror)
                    .onChange(of: store.voicePreferences.useHuggingFaceMirror) { _, _ in
                        HCHaptics.selection()
                    }
                    .disabled(!OnDeviceASRRecognizer.isRuntimeAvailable)

                ForEach(HCOnDeviceASRModel.allCases) { model in
                    let isInstalled = installedModels.contains(model)
                    let isDownloading = downloadingModel == model
                    let isSelectedModel = store.voicePreferences.onDeviceModel == model
                    let sizeMB = installedBytesByModel[model].map { max(1, Int($0 / (1024 * 1024))) }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .top, spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(model.displayName)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(palette.textPrimary)
                                    if isInstalled {
                                        HCStatusBadge(sizeMB.map { "\($0) MB" } ?? "已就绪", tone: .success)
                                    }
                                }
                                Text(model.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(palette.textSecondary)
                            }
                            Spacer(minLength: 8)

                            if isDownloading {
                                Text("\(Int(downloadProgress * 100))%")
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(palette.accent)
                            } else if isInstalled {
                                Menu {
                                    Button {
                                        HCHaptics.selection()
                                        store.voicePreferences.onDeviceModel = model
                                        store.voicePreferences.engine = .onDeviceOffline
                                    } label: {
                                        Label("设为当前端侧模型", systemImage: "checkmark.circle")
                                    }
                                    Button(role: .destructive) {
                                        Task { await deleteOfflineModel(model) }
                                    } label: {
                                        Label("删除释放空间", systemImage: "trash")
                                    }
                                } label: {
                                    Image(systemName: isSelectedModel ? "checkmark.circle.fill" : "ellipsis.circle")
                                        .font(.title3)
                                        .foregroundStyle(isSelectedModel ? palette.accent : palette.textSecondary)
                                }
                            } else {
                                Button {
                                    HCHaptics.medium()
                                    Task { await downloadOfflineModel(model) }
                                } label: {
                                    Label("下载", systemImage: "arrow.down.circle.fill")
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(Capsule().fill(palette.accentSoft))
                                        .foregroundStyle(palette.accent)
                                }
                                .buttonStyle(.plain)
                                .disabled(downloadingModel != nil || !OnDeviceASRRecognizer.isRuntimeAvailable)
                            }
                        }

                        if isDownloading {
                            ProgressView(value: downloadProgress)
                                .tint(palette.accent)
                        }
                    }
                    .padding(.vertical, 3)
                }

                if let downloadError {
                    Label(downloadError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(palette.danger)
                }
            } header: {
                Text("端侧离线开源模型（按需下载 · 零初始包体）")
            } footer: {
                Text("基于开源 sherpa-onnx (Apache 2.0) 本地推理，模型仅在点击下载后存入本机应用数据目录，支持完全断网识别并可随时删除。")
            }

            // 5. Recognition Language & Hotwords
            Section("识别语言与热词") {
                Picker("优先语言", selection: $bindableStore.voicePreferences.language) {
                    Text("简体中文").tag("zh")
                    Text("自动识别（中/英/日/韩/粤）").tag("auto")
                    Text("English").tag("en")
                }
                TextField("自定义热词提示（如：HappyClaw、SwiftUI、Kubernetes）", text: $bindableStore.voicePreferences.promptHotwords)
            }

            // 6. Live Voice Test Bench
            Section("实时试音测试") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        Button {
                            HCHaptics.medium()
                            if testDictation.state == .idle {
                                testTranscript = ""
                            }
                            testDictation.toggle(store: store, currentText: testTranscript) { next in
                                testTranscript = next
                            }
                        } label: {
                            HStack(spacing: 6) {
                                if testDictation.isTranscribing {
                                    ProgressView().controlSize(.small).tint(.white)
                                } else {
                                    Image(systemName: testDictation.isRecording ? "stop.fill" : "mic.fill")
                                }
                                Text(
                                    testDictation.isRecording
                                        ? "停止并识别 (\(testDictation.elapsedSeconds)s)"
                                        : (testDictation.isTranscribing ? "正在转写…" : "点击开始试音")
                                )
                                .font(.subheadline.weight(.semibold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(Capsule().fill(testDictation.isRecording ? palette.danger : palette.accent))
                        }
                        .buttonStyle(.plain)

                        if testDictation.isRecording {
                            HCLiveAudioWaveform(level: testDictation.audioLevel, color: palette.danger)
                            Spacer()
                            Text(testDictation.activeEngineBadge)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(palette.textSecondary)
                        }
                    }

                    if !testTranscript.isEmpty {
                        Text(testTranscript)
                            .font(palette.proseFont(size: 15))
                            .foregroundStyle(palette.textPrimary)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(palette.surface))
                    }

                    if let err = testDictation.errorMessage {
                        Button {
                            HCHaptics.light()
                            testDictation.dismissError()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                Text(err)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 4)
                                Image(systemName: "xmark")
                                    .font(.caption2.weight(.semibold))
                                    .opacity(0.7)
                            }
                            .font(.caption)
                            .foregroundStyle(palette.danger)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("听写错误：\(err)，轻点关闭")
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .hcGroupedFormStyle()
        .navigationTitle("语音输入与离线模型")
        .task {
            openAIKeyDraft = store.openAIASRApiKey
            doubaoAccessKeyDraft = store.doubaoASRAccessKey
            await store.refreshServerAudioTranscribeStatus()
            await reloadInstalledOfflineModels()
        }
        .onDisappear {
            store.openAIASRApiKey = openAIKeyDraft
            store.doubaoASRAccessKey = doubaoAccessKeyDraft
            testDictation.cancel()
        }
    }

    private func reloadInstalledOfflineModels() async {
        var found: Set<HCOnDeviceASRModel> = []
        var sizes: [HCOnDeviceASRModel: Int64] = [:]
        for model in HCOnDeviceASRModel.allCases {
            if await OnDeviceASRModelStore.shared.isInstalled(modelId: model.id, requiredFiles: model.requiredFiles) {
                found.insert(model)
                sizes[model] = await OnDeviceASRModelStore.shared.installedBytes(for: model.id)
            }
        }
        installedModels = found
        installedBytesByModel = sizes
    }

    private func downloadOfflineModel(_ model: HCOnDeviceASRModel) async {
        downloadError = nil
        downloadingModel = model
        downloadProgress = 0
        defer {
            downloadingModel = nil
        }

        let useMirror = store.voicePreferences.useHuggingFaceMirror
        let files: [OnDeviceASRDownloadFile] = model.fileSpecs.compactMap { spec in
            guard let url = model.downloadURL(for: spec.name, useMirror: useMirror) else { return nil }
            return OnDeviceASRDownloadFile(
                name: spec.name,
                url: url,
                expectedBytes: spec.expectedBytes,
                expectedSHA256: spec.sha256Hex
            )
        }
        guard files.count == model.fileSpecs.count else {
            downloadError = "模型下载地址构建失败。"
            return
        }

        do {
            try await OnDeviceASRModelStore.shared.downloadModel(modelId: model.id, files: files) { progress in
                Task { @MainActor in
                    self.downloadProgress = progress
                }
            }
            await reloadInstalledOfflineModels()
            store.voicePreferences.onDeviceModel = model
            HCHaptics.success()
            store.showToast("离线模型「\(model.displayName)」已通过 SHA-256 校验并就绪")
        } catch {
            downloadError = error.localizedDescription
            HCHaptics.warning()
        }
    }

    private func deleteOfflineModel(_ model: HCOnDeviceASRModel) async {
        do {
            await OnDeviceASRRecognizer.shared.unload()
            try await OnDeviceASRModelStore.shared.deleteModel(modelId: model.id)
            await reloadInstalledOfflineModels()
            HCHaptics.light()
            store.showToast("已删除离线模型释放存储空间")
        } catch {
            downloadError = error.localizedDescription
        }
    }
}

/// Compact 5-bar animated microphone waveform driven by real-time audio RMS level.
struct HCLiveAudioWaveform: View {
    let level: Float
    let color: Color

    private let weights: [CGFloat] = [0.45, 0.85, 1.0, 0.78, 0.5]

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0 ..< weights.count, id: \.self) { idx in
                let h = max(4, min(20, 4 + CGFloat(level) * 16 * weights[idx]))
                Capsule()
                    .fill(color)
                    .frame(width: 3, height: h)
            }
        }
        .frame(height: 20)
        .animation(.easeOut(duration: 0.08), value: level)
    }
}
