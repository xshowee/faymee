import AVFoundation
import Foundation
import Testing
@testable import FaymeeCore

/// 写一段 16 kHz 单声道 WAV：每段要么是 220 Hz 正弦（有声），要么全零（无声）
private func makeWAV(_ segments: [(seconds: Double, amplitude: Float)]) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("faymee-mm-asr-test-\(UUID().uuidString).wav")
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    let file = try AVAudioFile(forWriting: url, settings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
    ], commonFormat: .pcmFormatFloat32, interleaved: false)
    defer { file.close() }
    var t = 0
    for segment in segments {
        var remaining = Int(segment.seconds * 16_000)
        while remaining > 0 {
            let count = min(remaining, 1 << 15)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
            buffer.frameLength = AVAudioFrameCount(count)
            let data = buffer.floatChannelData![0]
            for i in 0..<count {
                data[i] = segment.amplitude * Float(sin(2 * Double.pi * 220 * Double(t + i) / 16_000))
            }
            try file.write(from: buffer)
            t += count
            remaining -= count
        }
    }
    return url
}

private let endpoint = "https://gateway.example.com/v1/services/aigc/multimodal-generation/generation"

private func makeConfig(baseURL: String = "https://gateway.example.com/v1", model: String = "qwen-audio-3.0-asr-flash",
                        apiKey: String = "sk-test") -> OnlineEndpointConfig {
    OnlineEndpointConfig(baseURL: baseURL, model: model, apiKey: apiKey,
                         requiresHTTPS: false, requiresAPIKey: false, providerID: "openai-compatible")
}

/// 仿照接口真实形状：output 外面再包一层 output，words 是整段的全部词
private func reply(_ words: [(text: String, punctuation: String, begin: Int, end: Int)],
                   nested: Bool = true) -> [String: Any] {
    let sentence: [String: Any] = [
        "sentence_id": 3, "sentence_end": true,
        "begin_time": words.first?.begin ?? 0, "end_time": words.last?.end ?? 0,
        "text": words.map { $0.text + $0.punctuation }.joined(),
        "words": words.map { ["text": $0.text, "punctuation": $0.punctuation,
                              "begin_time": $0.begin, "end_time": $0.end, "fixed": true] },
    ]
    return nested ? ["output": ["output": ["sentence": sentence]]] : ["output": ["sentence": sentence]]
}

private let noWords: [String: Any] = ["code": "CLIENT_ERROR", "message": "ASR_RESPONSE_HAVE_NO_WORDS"]

@Suite struct DashScopeMultimodalTranscriberTests {
    @Test func 服务商百炼原生接口用这个适配器_地址填到根地址时补全路径() throws {
        let engine = OnlineTranscriptionEngine.makeTranscriber(
            provider: .dashScopeNative, config: makeConfig(), transport: FakeHTTPTransport()
        )
        #expect(engine is DashScopeMultimodalTranscriber)
        #expect(!(OnlineTranscriptionEngine.makeTranscriber(
            provider: .custom, config: makeConfig(), transport: FakeHTTPTransport()
        ) is DashScopeMultimodalTranscriber))

        for base in ["https://gateway.example.com/v1", "https://gateway.example.com/v1/", endpoint, endpoint + "/"] {
            #expect(try DashScopeMultimodalTranscriber.endpointURL(for: makeConfig(baseURL: base)).absoluteString
                == endpoint)
        }
    }

    @Test func 逐词时间断句_标点跟在词后_停顿处断开_保留中英文空格() {
        let sentences = DashScopeWords.sentences(from: [
            .init(text: "我们", punctuation: "", begin: 1000, end: 1200),
            .init(text: "下周", punctuation: "", begin: 1200, end: 1500),
            .init(text: "用", punctuation: "", begin: 1500, end: 1600),
            .init(text: " ", punctuation: "", begin: 1600, end: 1600),
            .init(text: "Claude", punctuation: "", begin: 1600, end: 1900),
            .init(text: " Code", punctuation: "", begin: 1900, end: 2200),
            .init(text: " ", punctuation: "", begin: 2200, end: 2200),
            .init(text: "开会", punctuation: "。", begin: 2200, end: 2600),
            // 句中没有标点，但隔了 1 秒静音
            .init(text: "好的", punctuation: "", begin: 3600, end: 3900),
            .init(text: "没问题", punctuation: "", begin: 5000, end: 5400),
        ])
        #expect(sentences == [
            TranscribedSentence(start: 1.0, end: 2.6, text: "我们下周用 Claude Code 开会。"),
            TranscribedSentence(start: 3.6, end: 3.9, text: "好的"),
            TranscribedSentence(start: 5.0, end: 5.4, text: "没问题"),
        ])
    }

    @Test func 短录音一次请求_请求体与超时_词时间直接成句() async throws {
        let transport = FakeHTTPTransport()
        try transport.enqueue(json: reply([
            ("大家", "", 200, 500), ("好", "。", 500, 800),
            ("今天", "", 1300, 1600), ("讨论", "", 1600, 1900), ("方案", "。", 1900, 2300),
        ]))
        let audio = try makeWAV([(3, 0.3)])
        defer { try? FileManager.default.removeItem(at: audio) }

        var progresses: [Double] = []
        let sentences = try await DashScopeMultimodalTranscriber(config: makeConfig(), transport: transport)
            .transcribe(audio: audio, hotwords: ["张三"]) { progresses.append($0) }

        #expect(sentences == [
            TranscribedSentence(start: 0.2, end: 0.8, text: "大家好。"),
            TranscribedSentence(start: 1.3, end: 2.3, text: "今天讨论方案。"),
        ])
        #expect(progresses.last == 1)
        #expect(zip(progresses, progresses.dropFirst()).allSatisfy { $0 <= $1 })

        let recorded = try #require(transport.recordedRequests.first)
        #expect(recorded.request.url.absoluteString == endpoint)
        #expect(recorded.request.timeout >= 600)
        #expect(recorded.header("Authorization") == "Bearer sk-test")
        let body = try #require(recorded.bodyJSONObject())
        #expect(body["model"] as? String == "qwen-audio-3.0-asr-flash")
        #expect((body["parameters"] as? [String: Any])?["format"] as? String == "m4a")
        let messages = try #require((body["input"] as? [String: Any])?["messages"] as? [[String: Any]])
        #expect(messages.count == 2)
        #expect(messages[0]["role"] as? String == "system")
        #expect((messages[0]["content"] as? [[String: Any]])?.first?["text"] as? String == "张三")
        let audioPart = try #require((messages[1]["content"] as? [[String: Any]])?.first?["input_audio"]
            as? [String: Any])
        #expect((audioPart["data"] as? String)?.hasPrefix("data:audio/mp4;base64,") == true)
    }

    @Test func 长录音并发识别_后发先回也按段的先后拼接并平移时间() async throws {
        // 有声 200 秒 → 静音 2 秒 → 有声 100 秒：切成约 201 秒和 101 秒两段。
        // 第一段（请求体大）故意晚回，验证结果仍按段先后拼
        let transport = FakeHTTPTransport { request in
            guard case let .data(data) = request.body else { throw OnlineAPIError.emptyResponse }
            if data.count > 600_000 {
                try await Task.sleep(for: .milliseconds(300))
                return try .json(reply([("第一段", "。", 1000, 2000)], nested: false))
            }
            return try .json(reply([("第二段", "。", 1000, 2000)]))
        }
        let audio = try makeWAV([(200, 0.3), (2, 0), (100, 0.3)])
        defer { try? FileManager.default.removeItem(at: audio) }

        let sentences = try await DashScopeMultimodalTranscriber(config: makeConfig(), transport: transport)
            .transcribe(audio: audio, hotwords: []) { _ in }

        #expect(transport.recordedRequests.count == 2)
        #expect(sentences.map(\.text) == ["第一段。", "第二段。"])
        #expect(sentences[0].start == 1 && sentences[0].end == 2)
        #expect(sentences[1].start > 201 && sentences[1].start < 203.1)
        #expect(abs(sentences[1].end - sentences[1].start - 1) < 0.01)
    }

    @Test func 一段没识别到字时当作空_不报错() async throws {
        let transport = FakeHTTPTransport()
        try transport.enqueue(json: noWords, status: 400)
        let audio = try makeWAV([(2, 0.3)])
        defer { try? FileManager.default.removeItem(at: audio) }
        let sentences = try await DashScopeMultimodalTranscriber(config: makeConfig(), transport: transport)
            .transcribe(audio: audio, hotwords: []) { _ in }
        #expect(sentences.isEmpty)
        #expect(transport.recordedRequests.count == 1)
    }

    @Test func 不带原因的400_有别的段正常时当作空_全是这样才报错() async throws {
        let mixed = FakeHTTPTransport { request in
            guard case let .data(data) = request.body else { throw OnlineAPIError.emptyResponse }
            return data.count > 600_000
                ? try .json([:], status: 400)
                : try .json(reply([("第二段", "。", 1000, 2000)]))
        }
        let long = try makeWAV([(200, 0.3), (2, 0), (100, 0.3)])
        defer { try? FileManager.default.removeItem(at: long) }
        let sentences = try await DashScopeMultimodalTranscriber(config: makeConfig(), transport: mixed)
            .transcribe(audio: long, hotwords: []) { _ in }
        #expect(mixed.recordedRequests.count == 2)
        #expect(sentences.map(\.text) == ["第二段。"])

        let rejected = FakeHTTPTransport()
        try rejected.enqueue(json: [:], status: 400)
        let short = try makeWAV([(2, 0.3)])
        defer { try? FileManager.default.removeItem(at: short) }
        await #expect(throws: OnlineAPIError.self) {
            _ = try await DashScopeMultimodalTranscriber(config: makeConfig(), transport: rejected)
                .transcribe(audio: short, hotwords: []) { _ in }
        }
    }

    @Test func 连接测试发合成人声_合成不了退回提示音_不带原因的400报错() async throws {
        func sentAudio(_ transport: FakeHTTPTransport) throws -> String? {
            let body = try #require(transport.recordedRequests.first?.bodyJSONObject())
            let messages = (body["input"] as? [String: Any])?["messages"] as? [[String: Any]]
            let part = (messages?.first?["content"] as? [[String: Any]])?.first?["input_audio"] as? [String: Any]
            return part?["data"] as? String
        }
        let speech = Data("speech".utf8)
        for (synthesized, expected) in [(speech, speech), (nil, ProbeAudio.wavData())] as [(Data?, Data)] {
            let transport = FakeHTTPTransport()
            try transport.enqueue(json: reply([("开会", "。", 0, 500)]))
            try await DashScopeMultimodalTranscriber.testConnection(
                config: makeConfig(), transport: transport, speech: { synthesized })
            #expect(try sentAudio(transport) == "data:audio/wav;base64,\(expected.base64EncodedString())")
        }

        let rejected = FakeHTTPTransport()
        try rejected.enqueue(json: [:], status: 400)
        await #expect(throws: OnlineAPIError.self) {
            try await DashScopeMultimodalTranscriber.testConnection(
                config: makeConfig(), transport: rejected, speech: { speech })
        }
    }

    @Test func 人声WAV文件头与样本() {
        let data = SpeechProbeAudio.wav(samples: [1, -1], sampleRate: 22_050)
        #expect(data.count == 48)
        #expect(data.prefix(4) == Data("RIFF".utf8))
        #expect(data[24..<28] == Data([0x22, 0x56, 0, 0]))
        #expect(data.suffix(4) == Data([1, 0, 0xFF, 0xFF]))
    }

    /// 真实网络：设了 FAYMEE_ONLINE_CONTRACT=1 和网关地址、Key 才跑
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FAYMEE_ONLINE_CONTRACT"] == "1"
        && ProcessInfo.processInfo.environment["FAYMEE_NATIVE_BASE_URL"]?.isEmpty == false
        && ProcessInfo.processInfo.environment["FAYMEE_NATIVE_API_KEY"]?.isEmpty == false))
    func 真实网关_合成人声连接测试() async throws {
        let env = ProcessInfo.processInfo.environment
        #expect(await SpeechProbeAudio.wavData() != nil)
        try await DashScopeMultimodalTranscriber.testConnection(
            config: makeConfig(baseURL: env["FAYMEE_NATIVE_BASE_URL"]!, apiKey: env["FAYMEE_NATIVE_API_KEY"]!),
            transport: URLSessionHTTPTransport())
    }

    @Test func 其他错误和缺逐词时间的响应都抛错() async throws {
        let audio = try makeWAV([(2, 0.3)])
        defer { try? FileManager.default.removeItem(at: audio) }

        let rejected = FakeHTTPTransport()
        try rejected.enqueue(json: ["code": "AUDIO_DURATION_TOO_LONG", "message": "too long"], status: 400)
        await #expect(throws: OnlineAPIError.self) {
            _ = try await DashScopeMultimodalTranscriber(config: makeConfig(), transport: rejected)
                .transcribe(audio: audio, hotwords: []) { _ in }
        }

        let shapeless = FakeHTTPTransport()
        try shapeless.enqueue(json: ["output": ["text": "只有文字"]])
        await #expect(throws: OnlineAPIError.self) {
            _ = try await DashScopeMultimodalTranscriber(config: makeConfig(), transport: shapeless)
                .transcribe(audio: audio, hotwords: []) { _ in }
        }
    }

    @Test func 连接测试_探测音没识别到字也算通_鉴权失败报错() async throws {
        let ok = FakeHTTPTransport()
        try ok.enqueue(json: noWords, status: 400)
        try await DashScopeMultimodalTranscriber.testConnection(config: makeConfig(), transport: ok)
        let body = try #require(ok.recordedRequests.first?.bodyJSONObject())
        #expect((body["parameters"] as? [String: Any])?["format"] as? String == "wav")

        let denied = FakeHTTPTransport()
        try denied.enqueue(json: ["error": ["message": "invalid token"]], status: 401)
        await #expect(throws: OnlineAPIError.self) {
            try await DashScopeMultimodalTranscriber.testConnection(config: makeConfig(), transport: denied)
        }
    }
}
