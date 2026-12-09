import Foundation

/// 走 `/chat/completions` 的语音转写适配器（Qwen3-ASR 短音频这类：音频以 `input_audio` 放进用户消息，
/// 回复正文就是识别文字）。
///
/// - 一次只收几分钟音频：整场录音按 `ChunkedAudioUpload` 切段，每段 AAC 以 base64 上传，逐段依次识别
///   （参考转写在本机跑，不并发）
/// - 只回文字不回时间戳：每段的文字交给 `TranscriptTimelineAlignment` 用本机参考转写对齐出句子时间，再平移到整场
/// - 热词按百炼 qwen3-asr 的做法拼成上下文文本，放进 system 消息
/// - 数字规整（`asr_options.enable_itn`）打开，和本机整段模型一致
public final class ChatAudioTranscriber: Transcriber, @unchecked Sendable {
    private let config: OnlineEndpointConfig
    private let transport: any HTTPTransport
    private let referenceTranscriber: (any Transcriber)?

    public init(config: OnlineEndpointConfig, transport: any HTTPTransport,
                referenceTranscriber: (any Transcriber)? = nil) {
        self.config = config
        self.transport = transport
        self.referenceTranscriber = referenceTranscriber
    }

    /// 自定义（OpenAI 兼容）配置该不该走 chat 接口：接口地址直接写到 `/chat/completions` 才走，
    /// 只写到 `/v1` 的照旧走 `/audio/transcriptions`（自部署的 Qwen3-ASR 也可能挂在那里）
    public static func handles(_ config: OnlineEndpointConfig) -> Bool {
        endpointIsChat(config.trimmedBaseURL)
    }

    public func prepare(progress: @escaping (Double) -> Void) async throws {
        try Task.checkCancellation()
        try config.validateReady()
        progress(1)
    }

    public func transcribe(audio: URL, hotwords: [String],
                           progress: @escaping (Double) -> Void) async throws -> [TranscribedSentence] {
        try Task.checkCancellation()
        try config.validateReady()
        let endpoint = try Self.endpointURL(for: config)
        let context = Self.contextText(from: hotwords)
        let config = config, transport = transport, reference = referenceTranscriber
        return try await ChunkedAudioUpload.transcribe(audio: audio, concurrency: 1, progress: progress) { chunk in
            let text = try await Self.recognize(
                audioData: try Data(contentsOf: chunk.url), mimeType: "audio/mp4",
                endpoint: endpoint, context: context, config: config, transport: transport
            )
            guard !text.isEmpty else { return [] }
            return try await TranscriptTimelineAlignment.align(
                onlineText: text, audioURL: chunk.url, hotwords: hotwords, referenceTranscriber: reference
            )
        }
    }

    /// 用 1 秒合成探测音频走一次真实请求，确认地址、密钥和模型都能用
    public static func testConnection(config: OnlineEndpointConfig, transport: any HTTPTransport) async throws {
        try Task.checkCancellation()
        try config.validateReady()
        _ = try await recognize(
            audioData: ProbeAudio.wavData(), mimeType: "audio/wav",
            endpoint: try endpointURL(for: config), context: nil, config: config, transport: transport
        )
    }

    // MARK: - 请求

    private static func endpointIsChat(_ baseURL: String) -> Bool {
        var trimmed = baseURL
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed.lowercased().hasSuffix("/chat/completions")
    }

    static func endpointURL(for config: OnlineEndpointConfig) throws -> URL {
        try OnlineTextSupport.endpointURL(baseURL: config.trimmedBaseURL, appendingPath: "")
    }

    /// 热词拼成上下文文本（同百炼 qwen3-asr 文件转写）
    static func contextText(from hotwords: [String]) -> String? {
        let terms = Hotwords.normalize(hotwords)
        return terms.isEmpty ? nil : terms.joined(separator: ", ")
    }

    private static func recognize(
        audioData: Data,
        mimeType: String,
        endpoint: URL,
        context: String?,
        config: OnlineEndpointConfig,
        transport: any HTTPTransport
    ) async throws -> String {
        try Task.checkCancellation()
        var messages: [[String: Any]] = []
        if let context {
            messages.append(["role": "system", "content": [["type": "text", "text": context]]])
        }
        let dataURL = "data:\(mimeType);base64,\(audioData.base64EncodedString())"
        messages.append([
            "role": "user",
            "content": [["type": "input_audio", "input_audio": ["data": dataURL]]],
        ])
        let body: [String: Any] = [
            "model": config.trimmedModel,
            "messages": messages,
            "stream": false,
            "asr_options": ["enable_itn": true],
        ]
        var headers = ["Content-Type": "application/json"]
        let key = config.trimmedAPIKey
        if !key.isEmpty { headers["Authorization"] = "Bearer \(key)" }

        let response = try await transport.send(HTTPRequest(
            method: "POST", url: endpoint, headers: headers,
            body: .data(try OnlineTextSupport.encodeJSONObject(body))
        ))
        try response.checkSuccess()
        let json = try OnlineTextSupport.decodeJSONObject(from: response.data)
        guard let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any]
        else {
            if let detail = OnlineAPIError.extractServerMessage(from: json) {
                throw OnlineAPIError.remoteTaskFailed(detail)
            }
            throw OnlineAPIError.invalidResponse("转写响应缺少 choices[0].message")
        }
        return messageText(message["content"]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 回复正文：字符串，或 `[{type: text, text: …}]` 片段数组
    private static func messageText(_ content: Any?) -> String {
        if let text = content as? String { return text }
        if let parts = content as? [[String: Any]] {
            return parts.compactMap { $0["text"] as? String }.joined()
        }
        return ""
    }
}
