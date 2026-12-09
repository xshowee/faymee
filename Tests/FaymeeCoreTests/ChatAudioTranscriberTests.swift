import AVFoundation
import Foundation
import Testing
@testable import FaymeeCore

/// 写一段 16 kHz 单声道 WAV：每段要么是 220 Hz 正弦（有声），要么全零（无声）
private func makeWAV(_ segments: [(seconds: Double, amplitude: Float)]) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("faymee-chat-asr-test-\(UUID().uuidString).wav")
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

private func makeConfig(
    baseURL: String = "https://gateway.example.com/v1/chat/completions",
    model: String = "qwen3-asr-flash",
    apiKey: String = "sk-test"
) -> OnlineEndpointConfig {
    OnlineEndpointConfig(baseURL: baseURL, model: model, apiKey: apiKey,
                         requiresHTTPS: false, requiresAPIKey: false, providerID: "openai-compatible")
}

private func reply(_ text: String) -> [String: Any] {
    ["choices": [["index": 0, "message": ["role": "assistant", "content": text], "finish_reason": "stop"]]]
}

private final class FakeReference: Transcriber, @unchecked Sendable {
    private(set) var audios: [URL] = []
    func prepare(progress: @escaping (Double) -> Void) async throws { progress(1) }
    func transcribe(audio: URL, hotwords: [String],
                    progress: @escaping (Double) -> Void) async throws -> [TranscribedSentence] {
        audios.append(audio)
        // 每段都在段内 1–3 秒说了四个字
        return [TranscribedSentence(start: 1, end: 3, text: "甲乙丙丁")]
    }
}

@Suite struct ChatAudioTranscriberTests {
    @Test func 有参考转写时每段各对齐一次_时间平移到整场() async throws {
        let transport = FakeHTTPTransport()
        try transport.enqueue(json: reply("甲乙丙丁。"))
        try transport.enqueue(json: reply("甲乙丙丁。"))
        let audio = try makeWAV([(200, 0.3), (2, 0), (100, 0.3)])
        defer { try? FileManager.default.removeItem(at: audio) }
        let reference = FakeReference()

        let sentences = try await ChatAudioTranscriber(
            config: makeConfig(), transport: transport, referenceTranscriber: reference
        ).transcribe(audio: audio, hotwords: []) { _ in }

        #expect(reference.audios.count == 2)
        #expect(Set(reference.audios).count == 2)
        #expect(reference.audios.allSatisfy { $0.pathExtension == "m4a" })
        #expect(sentences.count == 2)
        #expect(abs(sentences[0].start - 1) < 0.01 && abs(sentences[0].end - 3) < 0.01)
        // 第二段从 200–202 秒的静音里切开，参考时间 1–3 秒平移到 201–205 之间
        #expect(sentences[1].start > 200.9 && sentences[1].start < 203.1)
        #expect(sentences[1].end - sentences[1].start > 1.9 && sentences[1].end - sentences[1].start < 2.1)
    }

    @Test func 自定义配置只在地址写到chat_completions时走chat接口() {
        #expect(ChatAudioTranscriber.handles(makeConfig()))
        #expect(ChatAudioTranscriber.handles(makeConfig(baseURL: "https://x.example.com/v1/chat/completions/")))
        #expect(!ChatAudioTranscriber.handles(makeConfig(baseURL: "https://x.example.com/v1", model: "qwen3-asr-flash")))
    }

    @Test func 接口地址原样使用_去掉末尾斜杠() throws {
        #expect(try ChatAudioTranscriber.endpointURL(for: makeConfig(baseURL: "https://x.example.com/v1/chat/completions/"))
            .absoluteString == "https://x.example.com/v1/chat/completions")
    }

    @Test func 路由_自定义且命中时用chat适配器() {
        let engine = OnlineTranscriptionEngine.makeTranscriber(
            provider: .custom, config: makeConfig(), transport: FakeHTTPTransport()
        )
        #expect(engine is ChatAudioTranscriber)
        let whisper = OnlineTranscriptionEngine.makeTranscriber(
            provider: .custom, config: makeConfig(baseURL: "https://x.example.com/v1", model: "whisper-1"),
            transport: FakeHTTPTransport()
        )
        #expect(whisper is OpenAITranscriber)
    }

    @Test func 短录音一次请求_音频热词和数字规整都进请求体() async throws {
        let transport = FakeHTTPTransport()
        try transport.enqueue(json: reply("大家好。今天讨论方案。"))
        let audio = try makeWAV([(1, 0.3), (0.8, 0), (1.5, 0.3)])
        defer { try? FileManager.default.removeItem(at: audio) }

        var progresses: [Double] = []
        let sentences = try await ChatAudioTranscriber(config: makeConfig(), transport: transport)
            .transcribe(audio: audio, hotwords: ["张三", "方案"]) { progresses.append($0) }

        #expect(sentences.map(\.text).joined() == "大家好。今天讨论方案。")
        #expect(sentences.allSatisfy { $0.start <= $0.end && $0.end <= 3.4 })
        #expect(progresses.last == 1)
        #expect(zip(progresses, progresses.dropFirst()).allSatisfy { $0 <= $1 })

        let recorded = try #require(transport.recordedRequests.first)
        #expect(transport.recordedRequests.count == 1)
        #expect(recorded.request.url.absoluteString == "https://gateway.example.com/v1/chat/completions")
        #expect(recorded.header("Authorization") == "Bearer sk-test")
        let body = try #require(recorded.bodyJSONObject())
        #expect(body["model"] as? String == "qwen3-asr-flash")
        #expect((body["asr_options"] as? [String: Any])?["enable_itn"] as? Bool == true)
        let messages = try #require(body["messages"] as? [[String: Any]])
        #expect(messages.count == 2)
        let system = try #require((messages[0]["content"] as? [[String: Any]])?.first)
        #expect(system["text"] as? String == "张三, 方案")
        let part = try #require((messages[1]["content"] as? [[String: Any]])?.first)
        let data = try #require((part["input_audio"] as? [String: Any])?["data"] as? String)
        #expect(data.hasPrefix("data:audio/mp4;base64,"))
    }

    @Test func 长录音在静音处切段_每段时间平移到整场() async throws {
        let transport = FakeHTTPTransport()
        try transport.enqueue(json: reply("第一段。"))
        try transport.enqueue(json: reply("第二段。"))
        // 有声 200 秒 → 静音 2 秒 → 有声 100 秒：应在 200–202 秒的静音里切开
        let audio = try makeWAV([(200, 0.3), (2, 0), (100, 0.3)])
        defer { try? FileManager.default.removeItem(at: audio) }

        let sentences = try await ChatAudioTranscriber(config: makeConfig(), transport: transport)
            .transcribe(audio: audio, hotwords: []) { _ in }

        #expect(transport.recordedRequests.count == 2)
        #expect(transport.recordedRequests.first?.bodyJSONObject().map { ($0["messages"] as? [Any])?.count } == 1)
        #expect(sentences.map(\.text) == ["第一段。", "第二段。"])
        #expect(sentences[0].end <= 202)
        #expect(sentences[1].start >= 200)
        #expect(sentences[1].end <= 302.5)
    }

    @Test func 切段_每段不超过上限且短尾巴并进上一段() {
        let rate = 16_000
        let samples = [Float](repeating: 0.1, count: 482 * rate)
        let pieces = ChunkedAudioUpload.chunks(sampleCount: samples.count, samples: samples)
        // 能量处处相同 → 每次切在窗口最早处（180 秒附近）：180 + 180 + 122
        #expect(pieces.count == 3)
        #expect(pieces.allSatisfy { $0.count <= 245 * rate })
        #expect(pieces.first?.lowerBound == 0 && pieces.last?.upperBound == samples.count)
        #expect(zip(pieces, pieces.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound })

        // 243 秒、最安静处在 239.8 秒：切下来的尾巴约 3 秒，并回去成一整段
        var tail = [Float](repeating: 0.1, count: 243 * rate)
        for i in (239 * rate + rate * 8 / 10)..<(239 * rate + rate * 9 / 10) { tail[i] = 0 }
        let merged = ChunkedAudioUpload.chunks(sampleCount: tail.count, samples: tail)
        #expect(merged == [0..<tail.count])
    }

    @Test func 切点落在真正的停顿里_不落在词间短空隙() {
        let rate = 16_000
        // 300 秒有声；200 秒处有 0.15 秒的词间空隙，230 秒处有 0.6 秒的停顿（都是全零）
        var samples = [Float](repeating: 0.1, count: 300 * rate)
        for i in (200 * rate)..<(200 * rate + rate * 15 / 100) { samples[i] = 0 }
        for i in (230 * rate)..<(230 * rate + rate * 6 / 10) { samples[i] = 0 }
        let pieces = ChunkedAudioUpload.chunks(sampleCount: samples.count, samples: samples)
        let cut = Double(pieces[0].upperBound) / Double(rate)
        #expect(cut > 230 && cut < 230.6)
    }

    @Test func 无声段不发请求() async throws {
        let transport = FakeHTTPTransport()
        let audio = try makeWAV([(3, 0)])
        defer { try? FileManager.default.removeItem(at: audio) }
        let sentences = try await ChatAudioTranscriber(config: makeConfig(), transport: transport)
            .transcribe(audio: audio, hotwords: []) { _ in }
        #expect(sentences.isEmpty)
        #expect(transport.recordedRequests.isEmpty)
    }

    @Test func 接口报错时抛出带服务端说明的错误() async throws {
        let transport = FakeHTTPTransport()
        try transport.enqueue(json: ["error": ["code": 413, "message": "请求体超过大小上限"]], status: 413)
        let audio = try makeWAV([(2, 0.3)])
        defer { try? FileManager.default.removeItem(at: audio) }
        await #expect(throws: OnlineAPIError.self) {
            _ = try await ChatAudioTranscriber(config: makeConfig(), transport: transport)
                .transcribe(audio: audio, hotwords: []) { _ in }
        }
    }

    @Test func 连接测试发探测音频且要求有choices() async throws {
        let ok = FakeHTTPTransport()
        try ok.enqueue(json: reply("嗯。"))
        try await ChatAudioTranscriber.testConnection(config: makeConfig(), transport: ok)
        let data = try #require(
            ((ok.recordedRequests.first?.bodyJSONObject()?["messages"] as? [[String: Any]])?.last?["content"]
                as? [[String: Any]])?.first?["input_audio"] as? [String: Any]
        )["data"] as? String
        #expect(data?.hasPrefix("data:audio/wav;base64,") == true)

        let bad = FakeHTTPTransport()
        try bad.enqueue(json: ["unexpected": true])
        await #expect(throws: OnlineAPIError.self) {
            try await ChatAudioTranscriber.testConnection(config: makeConfig(), transport: bad)
        }
    }
}
