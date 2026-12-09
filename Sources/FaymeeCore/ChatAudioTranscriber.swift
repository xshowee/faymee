import AVFoundation
import Foundation

/// 走 `/chat/completions` 的语音转写适配器（Qwen3-ASR 短音频这类：音频以 `input_audio` 放进用户消息，
/// 回复正文就是识别文字）。
///
/// - 这类接口一次只收几分钟音频（qwen3-asr-flash 实测 < 300 秒，网关还可能限请求体 8 MiB），
///   所以整场录音按静音切成 ≤ 4 分钟的段，每段转成 16 kHz 单声道 AAC 再 base64 上传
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
        progress(0)

        let flag = CancelFlag()
        let samples = try await withTaskCancellationHandler {
            try SherpaOnnxDiarizer.decode(audio, flag: flag) { progress($0 * Self.decodeShare) }
        } onCancel: {
            flag.cancel()
        }
        let pieces = Self.chunks(sampleCount: samples.count, samples: samples)
        guard !pieces.isEmpty else { return [] }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("faymee-chat-asr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let endpoint = try Self.endpointURL(for: config)
        let context = Self.contextText(from: hotwords)
        let rate = Double(SpeechSegmentation.sampleRate)
        let span = (1 - Self.decodeShare) / Double(pieces.count)
        var combined: [TranscribedSentence] = []
        var cursor: TimeInterval = 0

        for (index, piece) in pieces.enumerated() {
            try Task.checkCancellation()
            let base = Self.decodeShare + span * Double(index)
            defer { progress(base + span) }
            // 整段近乎无声时模型会编出「You.」之类，直接跳过
            guard Self.peak(samples[piece]) >= Self.silencePeak else { continue }

            let chunkURL = tempDir.appendingPathComponent(String(format: "chunk-%03d.m4a", index))
            defer { try? FileManager.default.removeItem(at: chunkURL) }
            try Self.writeAAC(samples[piece], to: chunkURL)
            progress(base + span * 0.1)

            let text = try await Self.recognize(
                audioData: try Data(contentsOf: chunkURL), mimeType: "audio/mp4",
                endpoint: endpoint, context: context, config: config, transport: transport
            )
            progress(base + span * 0.6)
            guard !text.isEmpty else { continue }

            let sentences = try await TranscriptTimelineAlignment.align(
                onlineText: text,
                audioURL: chunkURL,
                hotwords: hotwords,
                referenceTranscriber: referenceTranscriber
            )
            let offset = Double(piece.lowerBound) / rate
            for s in sentences {
                let start = max(cursor, s.start + offset)
                let end = max(start, s.end + offset)
                combined.append(TranscribedSentence(start: start, end: end, text: s.text))
                cursor = end
            }
        }
        return combined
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

    // MARK: - 切段

    /// 解码占总进度的份额
    private static let decodeShare = 0.05
    /// 每段最长 240 秒：离 300 秒的模型上限留足余量，AAC 32 kbps 约 1 MB，base64 后也远低于 8 MiB
    static let maxChunkSeconds: TimeInterval = 240
    /// 切点在一段开头之后 180–240 秒之间找最安静处
    static let searchFromSeconds: TimeInterval = 180
    /// 尾巴短于 5 秒就并进上一段（并完 ≤ 245 秒，仍在上限内）
    static let minTailSeconds: TimeInterval = 5
    /// 整段峰值低于它当作无声（约 -60 dBFS）
    static let silencePeak: Float = 0.001

    /// 整场录音切成送进接口的段（16 kHz 样本下标）。切点挑窗口内能量最低的 0.1 秒中点，避免切在字中间
    static func chunks(sampleCount: Int, samples: [Float]) -> [Range<Int>] {
        guard sampleCount > 0 else { return [] }
        let rate = Double(SpeechSegmentation.sampleRate)
        let maxLength = Int(maxChunkSeconds * rate)
        let searchFrom = Int(searchFromSeconds * rate)
        var pieces: [Range<Int>] = []
        var start = 0
        while sampleCount - start > maxLength {
            let cut = SpeechSegmentation.quietestPoint(
                in: (start + searchFrom)..<(start + maxLength), samples: samples
            )
            pieces.append(start..<cut)
            start = cut
        }
        if let last = pieces.last, Double(sampleCount - start) < minTailSeconds * rate {
            pieces[pieces.count - 1] = last.lowerBound..<sampleCount
        } else {
            pieces.append(start..<sampleCount)
        }
        return pieces
    }

    private static func peak(_ samples: ArraySlice<Float>) -> Float {
        samples.reduce(0) { max($0, abs($1)) }
    }

    /// 写成 16 kHz 单声道 32 kbps AAC（m4a）
    private static func writeAAC(_ samples: ArraySlice<Float>, to url: URL) throws {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: Double(SpeechSegmentation.sampleRate),
                                         channels: 1, interleaved: false)
        else { throw OnlineAPIError.invalidConfiguration("无法初始化音频切段编码器") }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: SpeechSegmentation.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        defer { file.close() }
        let blockSize = 1 << 15
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(blockSize))
        else { throw OnlineAPIError.invalidConfiguration("无法初始化音频切段编码器") }
        var index = samples.startIndex
        while index < samples.endIndex {
            let count = min(blockSize, samples.endIndex - index)
            let channel = buffer.floatChannelData![0]
            for i in 0..<count { channel[i] = samples[index + i] }
            buffer.frameLength = AVAudioFrameCount(count)
            try file.write(from: buffer)
            index += count
        }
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
