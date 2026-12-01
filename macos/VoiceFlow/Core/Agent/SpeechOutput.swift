import AVFoundation
import Foundation

enum SpeechVoiceProvider: String, CaseIterable { case elevenLabs, openAI, system }

@MainActor final class SpeechOutput: NSObject, AVSpeechSynthesizerDelegate {
    /// „Melania PL” z biblioteki ElevenLabs — natywny polski głos (angielskie
    /// głosy premade czytają polski z akcentem). Na koncie bez tego głosu API
    /// zwróci błąd, a łańcuch przejdzie na OpenAI/system.
    static let defaultElevenLabsVoiceID = "ITNQJp1lNjWbRXyrydj4"
    /// Krótkie stałe frazy („Już sprawdzam.”) syntezujemy raz i odtwarzamy z
    /// pamięci — potwierdzenie ma zabrzmieć od razu, bez rundy do API.
    private var phraseCache: [String: Data] = [:]
    private static let cacheableLength = 40
    private let elevenLabsKey: () -> String?
    private let openAIKey: () -> String?
    private let voiceID: () -> String
    private let preferred: () -> SpeechVoiceProvider
    var onSpeakingChanged: ((Bool) -> Void)?
    private(set) var isSpeaking = false {
        didSet { if oldValue != isSpeaking { onSpeakingChanged?(isSpeaking) } }
    }
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let synthesizer = AVSpeechSynthesizer()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    private var attached = false
    private var generation = 0
    private var buffer = ""
    private var sentences: [String] = []
    private var pump: Task<Void, Never>?
    private var producers: [UUID: Task<Void, Never>] = [:]
    private struct AudioJob {
        let id: UUID
        let text: String
        let stream: AsyncThrowingStream<Data, Error>
    }
    private var nextJob: AudioJob?
    private var playbackWaiter: CheckedContinuation<Void, Never>?
    private var speechWaiter: CheckedContinuation<Void, Never>?
    private var currentUtterance: AVSpeechUtterance?
    private var pendingBuffers = 0

    init(elevenLabsKey: @escaping () -> String?, openAIKey: @escaping () -> String?,
         elevenLabsVoiceID: @escaping () -> String, preferred: @escaping () -> SpeechVoiceProvider) {
        self.elevenLabsKey = elevenLabsKey
        self.openAIKey = openAIKey
        self.voiceID = elevenLabsVoiceID
        self.preferred = preferred
        super.init()
        synthesizer.delegate = self
    }

    func enqueue(_ textFragment: String) {
        buffer += textFragment
        let split = Self.splitSentences(buffer: buffer)
        buffer = split.rest
        sentences += split.complete
        startPump()
    }

    func finishInput() {
        let tail = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        buffer = ""
        if !tail.isEmpty { sentences.append(tail) }
        startPump()
    }

    func speak(_ fullText: String) { enqueue(fullText); finishInput() }

    func stop() {
        generation += 1
        pump?.cancel()
        pump = nil
        for producer in producers.values { producer.cancel() }
        producers.removeAll()
        nextJob = nil
        sentences.removeAll()
        buffer = ""
        player.stop()
        engine.stop()
        currentUtterance = nil
        synthesizer.stopSpeaking(at: .immediate)
        pendingBuffers = 0
        playbackWaiter?.resume(); playbackWaiter = nil
        speechWaiter?.resume(); speechWaiter = nil
        isSpeaking = false
    }

    private func startPump() {
        guard pump == nil, !sentences.isEmpty else { prefetch(); return }
        let token = generation
        isSpeaking = true
        pump = Task { [weak self] in
            guard let self else { return }
            while token == generation, !Task.isCancelled {
                prefetch()
                guard let job = nextJob else { break }
                nextJob = nil
                prefetch() // Tylko jedno zdanie do przodu, gdy bieżące już gra.
                do {
                    var receivedPCM = false
                    for try await data in job.stream {
                        guard token == generation, !Task.isCancelled else { return }
                        try schedule(data, token: token)
                        receivedPCM = true
                    }
                    if receivedPCM { await waitForPlayback() }
                    else if token == generation { await speakSystem(job.text) }
                } catch {
                    guard token == generation, !Task.isCancelled else { return }
                    producers[job.id]?.cancel()
                    DebugLog.write("Speech", "Audio failed; system fallback (chars=\(job.text.count))")
                    await waitForPlayback()
                    if token == generation { await speakSystem(job.text) }
                }
                producers.removeValue(forKey: job.id)?.cancel()
            }
            guard token == generation else { return }
            pump = nil
            isSpeaking = false
            player.stop()
            engine.stop()
        }
    }

    private func prefetch() {
        guard pump != nil, nextJob == nil, !sentences.isEmpty else { return }
        let text = sentences.removeFirst()
        let id = UUID()
        let token = generation
        let cacheKey = "\(preferred().rawValue)|\(voiceID())|\(text)"
        let cached = text.count <= Self.cacheableLength ? phraseCache[cacheKey] : nil
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            if let cached {
                continuation.yield(cached)
                continuation.finish()
                return
            }
            producers[id] = Task { [weak self] in
                guard let self else { continuation.finish(); return }
                let order: [SpeechVoiceProvider]
                switch preferred() {
                case .elevenLabs: order = [.elevenLabs, .openAI, .system]
                case .openAI: order = [.openAI, .elevenLabs, .system]
                case .system: order = [.system]
                }
                var emittedAny = false
                for provider in order {
                    guard token == generation, !Task.isCancelled else {
                        continuation.finish(throwing: CancellationError()); return
                    }
                    if provider == .system {
                        if emittedAny { continuation.finish(throwing: URLError(.networkConnectionLost)) }
                        else { continuation.finish() }
                        return
                    }
                    let key = provider == .elevenLabs ? elevenLabsKey() : openAIKey()
                    guard let key, !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                    do {
                        let request = provider == .elevenLabs
                            ? Self.elevenLabsRequest(text: text, key: key, voiceID: voiceID())
                            : Self.openAIRequest(text: text, key: key)
                        let (bytes, response) = try await URLSession.shared.bytes(for: request)
                        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                            throw URLError(.badServerResponse)
                        }
                        var chunk = Data()
                        var emitted = false
                        var whole = text.count <= Self.cacheableLength ? Data() : nil
                        do {
                            for try await byte in bytes {
                                try Task.checkCancellation()
                                guard token == generation else { throw CancellationError() }
                                chunk.append(byte)
                                whole?.append(byte)
                                if chunk.count >= 4_800 {
                                    continuation.yield(chunk); chunk.removeAll(keepingCapacity: true); emitted = true; emittedAny = true
                                }
                            }
                            guard chunk.count % 2 == 0 else { throw URLError(.cannotDecodeContentData) }
                            if !chunk.isEmpty { continuation.yield(chunk); emitted = true; emittedAny = true }
                            guard emitted else { throw URLError(.zeroByteResource) }
                            if let whole, whole.count % 2 == 0 { phraseCache[cacheKey] = whole }
                            continuation.finish(); return
                        } catch {
                            // Po awarii częściowego strumienia następny dostawca zaczyna zdanie od początku.
                            throw error
                        }
                    } catch {
                        if Task.isCancelled { continuation.finish(throwing: CancellationError()); return }
                        DebugLog.write("Speech", "\(provider.rawValue) failed (chars=\(text.count))")
                    }
                }
                continuation.finish()
            }
        }
        nextJob = AudioJob(id: id, text: text, stream: stream)
    }

    private func schedule(_ data: Data, token: Int) throws {
        let samples = Self.pcmFloats(data)
        guard !samples.isEmpty, token == generation else { return }
        if !attached {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            attached = true
        }
        if !engine.isRunning { try engine.start() }
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = pcm.floatChannelData?[0] else { throw URLError(.cannotDecodeContentData) }
        pcm.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        pendingBuffers += 1
        player.scheduleBuffer(pcm, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, token == self.generation else { return }
                self.pendingBuffers -= 1
                if self.pendingBuffers == 0 { self.playbackWaiter?.resume(); self.playbackWaiter = nil }
            }
        }
        if !player.isPlaying { player.play() }
    }

    private func waitForPlayback() async {
        guard pendingBuffers > 0 else { return }
        await withCheckedContinuation { playbackWaiter = $0 }
    }

    private func speakSystem(_ text: String) async {
        guard !Task.isCancelled else { return }
        let utterance = AVSpeechUtterance(string: text)
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == "pl-PL" }
        utterance.voice = voices.max(by: { $0.quality.rawValue < $1.quality.rawValue }) ?? AVSpeechSynthesisVoice(language: "pl-PL")
        await withCheckedContinuation { continuation in
            speechWaiter = continuation
            currentUtterance = utterance
            synthesizer.speak(utterance)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self, self.currentUtterance === utterance else { return }
            self.currentUtterance = nil
            self.speechWaiter?.resume(); self.speechWaiter = nil
        }
    }

    nonisolated static func elevenLabsRequest(text: String, key: String, voiceID: String) -> URLRequest {
        var components = URLComponents(string: "https://api.elevenlabs.io")!
        components.path = "/v1/text-to-speech/\(voiceID)/stream"
        components.queryItems = [URLQueryItem(name: "output_format", value: "pcm_24000")]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["text": text, "model_id": "eleven_flash_v2_5", "language_code": "pl"])
        return request
    }

    nonisolated static func openAIRequest(text: String, key: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/audio/speech")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["model": "gpt-4o-mini-tts", "voice": "coral", "input": text, "response_format": "pcm", "instructions": "Mów naturalnie po polsku, spokojnie i zwięźle."])
        return request
    }

    nonisolated static func pcmFloats(_ data: Data) -> [Float] {
        let bytes = [UInt8](data)
        return stride(from: 0, to: bytes.count - bytes.count % 2, by: 2).map {
            Float(Int16(bitPattern: UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8)) / 32768
        }
    }

    nonisolated static func splitSentences(buffer: String) -> (complete: [String], rest: String) {
        let chars = Array(buffer)
        let abbreviations = ["np.", "tzn.", "itd.", "itp.", "ok.", "godz.", "ul.", "m.in.", "tj."]
        var complete: [String] = []
        var start = 0
        var i = 0
        while i < chars.count {
            let c = chars[i]
            guard ".!?…\n".contains(c) else { i += 1; continue }
            if c == "." {
                // Końcowa kropka może być początkiem liczby w następnym fragmencie.
                if i > 0, chars[i - 1].isNumber, (i + 1 == chars.count || chars[i + 1].isNumber) { i += 1; continue }
                let prefix = String(chars[start...i]).lowercased()
                if abbreviations.contains(where: { abbreviation in
                    guard prefix.hasSuffix(abbreviation) else { return false }
                    let before = prefix.dropLast(abbreviation.count).last
                    return before == nil || !(before!.isLetter || before!.isNumber)
                }) { i += 1; continue }
                if i > 0, chars[i - 1].lowercased() == "m",
                   (i == 1 || !chars[i - 2].isLetter),
                   (i + 1 == chars.count || chars[i + 1].lowercased() == "i") { i += 1; continue }
            }
            var end = i + 1
            while end < chars.count, ".!?…\n".contains(chars[end]) { end += 1 }
            let sentence = String(chars[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            // Krótkie zdanie zostaje w buforze aż do następnego lub finishInput().
            if sentence.count >= 25 || chars[i..<end].contains("\n") {
                if !sentence.isEmpty { complete.append(sentence) }
                start = end
            }
            i = end
        }
        return (complete, String(chars[start...].drop(while: { $0.isWhitespace })))
    }
}
