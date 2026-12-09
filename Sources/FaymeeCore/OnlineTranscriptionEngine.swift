import Foundation

/// 在线会后转写引擎工厂与连接测试入口
public enum OnlineTranscriptionEngine {
    public static func makeTranscriber(
        provider: OnlineTranscriptionProvider,
        config: OnlineEndpointConfig,
        transport: any HTTPTransport,
        referenceTranscriber: (any Transcriber)? = nil
    ) -> any Transcriber {
        switch provider {
        case .dashScope:
            DashScopeTranscriber(config: config, transport: transport)
        case .dashScopeNative:
            switch nativeAPI(for: config) {
            case .fileTranscription:
                DashScopeTranscriber(config: config, transport: transport, delivery: .inlineChunks)
            case .shortAudio:
                DashScopeMultimodalTranscriber(config: config, transport: transport)
            }
        case .custom where ChatAudioTranscriber.handles(config):
            ChatAudioTranscriber(
                config: config,
                transport: transport,
                referenceTranscriber: referenceTranscriber
            )
        case .openAI, .groq, .custom:
            OpenAITranscriber(
                config: config,
                transport: transport,
                referenceTranscriber: referenceTranscriber
            )
        }
    }

    /// 按设置建会后转写引擎。`waitReason` 为 nil 表示就绪；否则排队的完整转写在等它
    /// （在线：等补齐配置；本机：由 `local` 给出，如所选模型还没下载完）
    @MainActor
    public static func makeEngine(
        settings: OnlineModelSettings,
        transport: any HTTPTransport,
        local: () -> (transcriber: any Transcriber, name: String, waitReason: TranscriptionWaitReason?),
        reference: () -> (any Transcriber)?
    ) -> (transcriber: any Transcriber, name: String, waitReason: TranscriptionWaitReason?) {
        switch settings.transcriptionMode {
        case .local:
            return local()
        case .online:
            let config = settings.activeTranscriptionConfig
            let transcriber = makeTranscriber(
                provider: settings.transcriptionProvider,
                config: config,
                transport: transport,
                referenceTranscriber: reference()
            )
            return (transcriber, config.sourceIdentifier, config.isReady ? nil : .onlineConfig)
        }
    }

    public static func testConnection(
        provider: OnlineTranscriptionProvider,
        config: OnlineEndpointConfig,
        transport: any HTTPTransport,
        dashScopePollInterval: Duration = .seconds(1)
    ) async throws {
        switch provider {
        case .dashScope:
            try await DashScopeTranscriber.testConnection(
                config: config,
                transport: transport,
                pollInterval: dashScopePollInterval
            )
        case .dashScopeNative:
            switch nativeAPI(for: config) {
            case .fileTranscription:
                try await DashScopeTranscriber.testConnection(
                    config: config, transport: transport, pollInterval: dashScopePollInterval,
                    delivery: .inlineChunks
                )
            case .shortAudio:
                try await DashScopeMultimodalTranscriber.testConnection(config: config, transport: transport)
            }
        case .custom where ChatAudioTranscriber.handles(config):
            try await ChatAudioTranscriber.testConnection(config: config, transport: transport)
        case .openAI, .groq, .custom:
            try await OpenAITranscriber.testConnection(
                config: config,
                transport: transport
            )
        }
    }
}

extension OnlineTranscriptionEngine {
    /// 「百炼原生接口（自定义地址）」下一个模型走哪个接口
    enum NativeAPI: Equatable {
        /// 异步文件转写（`services/audio/asr/transcription` + `tasks/{id}`）
        case fileTranscription
        /// 多模态生成接口上的短音频识别
        case shortAudio
    }

    /// 目前只在网关上实测过 fun-asr 走文件转写；paraformer、*-filetrans 等没试过，先不分过去
    static func nativeAPI(for config: OnlineEndpointConfig) -> NativeAPI {
        config.trimmedModel.lowercased().hasPrefix("fun-asr") ? .fileTranscription : .shortAudio
    }
}

/// 在线语音转写共用的音频文件 MIME 类型推断
enum AudioMIMEType {
    static func forURL(_ url: URL) -> String {
        forExtension(url.pathExtension)
    }

    static func forExtension(_ ext: String) -> String {
        switch ext.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "wav": "audio/wav"
        case "m4a", "mp4": "audio/mp4"
        case "mp3", "mpeg", "mpga": "audio/mpeg"
        case "flac": "audio/flac"
        case "ogg": "audio/ogg"
        case "opus": "audio/opus"
        case "aac": "audio/aac"
        case "webm": "audio/webm"
        default: "application/octet-stream"
        }
    }
}
