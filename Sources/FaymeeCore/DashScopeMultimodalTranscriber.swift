import Foundation

/// 服务商「百炼原生接口（自定义地址）」下短音频识别模型的适配器：请求 `{接口地址}/services/aigc/multimodal-generation/generation`
/// （地址已写到这一层时原样用），如 qwen-audio-3.0-asr-flash：音频以 `input_audio` 放进 `input.messages`，
/// `parameters.format` 必填。只在兼容这套协议的网关上实测过
///
/// - 回逐词时间（毫秒）：非流式响应的 `output.sentence.words` 是整段音频的全部词（`sentence` 只是最后一个
///   事件的外壳，`begin_time` 是第一个词的开始），直接按词时间断句，不需要本机参考转写对齐
/// - 一次只收 < 300 秒音频，识别约为实时长度的 1/4～1/2：整场录音按 `ChunkedAudioUpload` 切段，3 段同时上传
/// - 一段里没识别到字时接口回 HTTP 400 `ASR_RESPONSE_HAVE_NO_WORDS`，当作这段没有句子。
///   有的网关（onerouter）丢掉了错误详情，只回 HTTP 400 `{}`，和参数错误分不开：有别的段正常返回时
///   当作这段没有句子，所有段都这样才报错
/// - 热词拼成上下文文本放进 system 消息（接口收下了，效果未评估）
public final class DashScopeMultimodalTranscriber: Transcriber, @unchecked Sendable {
    private let config: OnlineEndpointConfig
    private let transport: any HTTPTransport

    public init(config: OnlineEndpointConfig, transport: any HTTPTransport) {
        self.config = config
        self.transport = transport
    }

    static let endpointPath = "/services/aigc/multimodal-generation/generation"
    /// 同时上传的段数。实测 3 段 240 秒同时发，65 秒全部返回（单发约 50–65 秒）
    static let concurrency = 3
    /// 整段识别完才回响应，240 秒音频要一分多钟，超时放宽
    static let requestTimeout: TimeInterval = 600
    private static let noWordsCode = "ASR_RESPONSE_HAVE_NO_WORDS"

    /// 接口地址填到 `/v1` 这类根地址时补上多模态生成接口的路径，已写全时原样用
    static func endpointURL(for config: OnlineEndpointConfig) throws -> URL {
        var base = config.trimmedBaseURL
        while base.hasSuffix("/") { base.removeLast() }
        let complete = base.lowercased().hasSuffix(endpointPath)
        return try OnlineTextSupport.endpointURL(baseURL: base, appendingPath: complete ? "" : endpointPath)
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
        let context = ChatAudioTranscriber.contextText(from: hotwords)
        let config = config, transport = transport
        let tally = ReplyTally()
        let sentences = try await ChunkedAudioUpload.transcribe(
            audio: audio, concurrency: Self.concurrency, progress: progress
        ) { chunk in
            let reply = try await Self.recognize(
                audioData: try Data(contentsOf: chunk.url), format: "m4a", mimeType: "audio/mp4",
                endpoint: endpoint, context: context, config: config, transport: transport
            )
            tally.record(reply)
            guard case let .words(words) = reply else { return [] }
            return DashScopeWords.sentences(from: words)
        }
        if tally.onlyUnexplained {
            throw OnlineAPIError.badRequest(400, "服务端没有说明原因，可能是录音里没有人声，也可能是接口不兼容")
        }
        return sentences
    }

    /// 用一小段合成人声走一次真实请求；合成不了时退回没有人声的提示音。
    /// 接口明确回「没识别到字」也说明地址、密钥和模型都通
    public static func testConnection(config: OnlineEndpointConfig, transport: any HTTPTransport) async throws {
        try await testConnection(config: config, transport: transport, speech: SpeechProbeAudio.wavData)
    }

    static func testConnection(config: OnlineEndpointConfig, transport: any HTTPTransport,
                               speech: () async -> Data?) async throws {
        try Task.checkCancellation()
        try config.validateReady()
        let endpoint = try endpointURL(for: config)
        let audio = await speech() ?? ProbeAudio.wavData()
        let reply = try await recognize(
            audioData: audio, format: "wav", mimeType: "audio/wav",
            endpoint: endpoint, context: nil, config: config, transport: transport
        )
        if case .unexplainedRejection = reply {
            throw OnlineAPIError.badRequest(400, "服务端没有说明原因，请检查模型和接口是否兼容")
        }
    }

    // MARK: - 请求

    /// 一段音频的识别结果
    private enum Reply {
        case words([DashScopeWords.Word])
        /// 接口明确说没识别到字
        case noWords
        /// HTTP 400 `{}`：没识别到字或参数错误，分不出来
        case unexplainedRejection
    }

    /// 记下各段的结果，用来判断是不是所有段都被不明原因地拒绝
    private final class ReplyTally: @unchecked Sendable {
        private let lock = NSLock()
        private var understood = 0
        private var unexplained = 0

        func record(_ reply: Reply) {
            lock.withLock {
                if case .unexplainedRejection = reply { unexplained += 1 } else { understood += 1 }
            }
        }

        var onlyUnexplained: Bool { lock.withLock { unexplained > 0 && understood == 0 } }
    }

    /// 识别一段音频
    private static func recognize(
        audioData: Data,
        format: String,
        mimeType: String,
        endpoint: URL,
        context: String?,
        config: OnlineEndpointConfig,
        transport: any HTTPTransport
    ) async throws -> Reply {
        try Task.checkCancellation()
        var messages: [[String: Any]] = []
        if let context {
            messages.append(["role": "system", "content": [["text": context]]])
        }
        let dataURL = "data:\(mimeType);base64,\(audioData.base64EncodedString())"
        messages.append(["role": "user", "content": [["input_audio": ["data": dataURL]]]])
        let body: [String: Any] = [
            "model": config.trimmedModel,
            "input": ["messages": messages],
            "parameters": ["format": format],
        ]
        var headers = ["Content-Type": "application/json"]
        let key = config.trimmedAPIKey
        if !key.isEmpty { headers["Authorization"] = "Bearer \(key)" }

        let response = try await transport.send(HTTPRequest(
            method: "POST", url: endpoint, headers: headers,
            body: .data(try OnlineTextSupport.encodeJSONObject(body)),
            timeout: requestTimeout
        ))
        if response.status == 400 {
            let text = String(decoding: response.data, as: UTF8.self)
            if text.contains(noWordsCode) { return .noWords }
            if text.filter({ !$0.isWhitespace }) == "{}" { return .unexplainedRejection }
        }
        try response.checkSuccess()
        let json = try OnlineTextSupport.decodeJSONObject(from: response.data)
        let output = json["output"] as? [String: Any]
        // 网关会把百炼的 output 再包一层：output.sentence 与 output.output.sentence 两处都有
        let sentence = (output?["sentence"] ?? (output?["output"] as? [String: Any])?["sentence"]) as? [String: Any]
        guard let rawWords = sentence?["words"] as? [[String: Any]] else {
            if let detail = OnlineAPIError.extractServerMessage(from: json) {
                throw OnlineAPIError.remoteTaskFailed(detail)
            }
            throw OnlineAPIError.invalidResponse("识别结果缺少逐词时间（output.sentence.words）")
        }
        return .words(DashScopeWords.parse(rawWords))
    }
}

/// 百炼识别结果里的逐词时间（多模态短音频识别的 `output.sentence.words`、文件转写结果的 `sentences[].words`）
enum DashScopeWords {
    /// 一个词：文字（英文词带前导空格）、紧跟的标点、毫秒起止
    struct Word: Equatable {
        var text: String
        var punctuation: String
        var begin: Int
        var end: Int
    }

    /// `words` 数组 → 词；缺起止时间的词丢掉
    static func parse(_ raw: [[String: Any]]) -> [Word] {
        raw.compactMap { item in
            guard let begin = (item["begin_time"] as? NSNumber)?.intValue,
                  let end = (item["end_time"] as? NSNumber)?.intValue
            else { return nil }
            return Word(text: item["text"] as? String ?? "", punctuation: item["punctuation"] as? String ?? "",
                        begin: begin, end: end)
        }
    }

    /// 逐词时间 → 句子：词和标点拆成带时间的 token（标点放在词尾、长度为 0），按句末标点和词间静音断句。
    /// 只有空格的词并进下一个词的开头，保留中英文之间的空格
    static func sentences(from words: [Word]) -> [TranscribedSentence] {
        var tokens: [TimedToken] = []
        var pendingSpace = ""
        for word in words {
            let start = Double(word.begin) / 1000, end = Double(max(word.begin, word.end)) / 1000
            if word.text.trimmingCharacters(in: .whitespaces).isEmpty {
                pendingSpace = word.text.isEmpty ? pendingSpace : " "
            } else {
                let text = word.text.hasPrefix(" ") ? word.text : pendingSpace + word.text
                tokens.append(TimedToken(text: text, start: start, end: end))
                pendingSpace = ""
            }
            if !word.punctuation.isEmpty {
                tokens.append(TimedToken(text: word.punctuation, start: end, end: end))
            }
        }
        // 词的起止是真实的，词间空档就是停顿；不从「长词」推断停顿
        return SentenceSplitter.split(tokens, inferPauses: false)
    }
}
