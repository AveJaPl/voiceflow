import AVFoundation
import XCTest
@testable import VoiceFlow

/// The fixture regression runs on-device. Set VOICEFLOW_LIVE=1 and VOICEFLOW_LIVE_WAV
/// for a local benchmark against another WAV. Cloud requests require a separate opt-in.
final class LiveFlowTests: XCTestCase {
    func testLocalFlowKeepsSpeechAfterTenMinutesOfSilence() async throws {
        let defaults = WhisperSpeechEngineTests.testDefaults()
        defaults.set(false, forKey: SettingsKeys.livePreview)
        let unexpectedCloudKey: () -> String? = {
            XCTFail("Local dictation attempted to use cloud credentials")
            return nil
        }
        let engine = CloudSpeechEngine(defaults: defaults, transcriber: OpenAITranscriber(apiKey: unexpectedCloudKey),
            polisher: TextPolisher(client: AnthropicClient(apiKey: unexpectedCloudKey)), localOnly: true)
        try await engine.prewarm()

        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/dyktowanie-pl.wav")
        let file = try AVAudioFile(forReading: url)
        let speech = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                    frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: speech)
        let rate = AVAudioFrameCount(file.processingFormat.sampleRate)
        let silence = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: rate))
        silence.frameLength = rate
        silence.floatChannelData![0].initialize(repeating: 0, count: Int(rate))

        engine.beginUtterance()
        engine.feed(speech)
        for _ in 0..<604 { engine.feed(silence) }
        engine.feed(speech)
        let final = await engine.endUtterance()
        let phrase = "dzień dobry chciałbym dzisiaj porozmawiać o planach na przyszły tydzień"
        XCTAssertEqual(HallucinationFilter.normalize(final ?? ""), HallucinationFilter.normalize(phrase + " " + phrase))
    }

    func testSelectedEngineOnRealRecording() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["VOICEFLOW_LIVE"] == "1", let path = env["VOICEFLOW_LIVE_WAV"] else {
            throw XCTSkip("pomiar na żywo wyłączony (VOICEFLOW_LIVE=1, VOICEFLOW_LIVE_WAV)")
        }
        let speed = Double(env["VOICEFLOW_LIVE_SPEED"] ?? "1") ?? 1
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        guard let (samples, rate) = TranscriptionWire.samples(fromWAV: data) else { return XCTFail("zły WAV") }
        let mono = TranscriptionWire.resampleLinear(samples, from: rate, to: 16_000)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

        let local = env["VOICEFLOW_LIVE_CLOUD"] != "1"
        let suite = "voiceflow.measure." + UUID().uuidString
        let settings = UserDefaults(suiteName: suite)!
        defer { settings.removePersistentDomain(forName: suite) }
        if local {
            settings.set(WhisperModelChoice.largeV3TurboQ5.rawValue, forKey: SettingsKeys.whisperModel)
            settings.set(true, forKey: SettingsKeys.livePreview)
            settings.set(UserDefaults.standard.stringArray(forKey: SettingsKeys.customVocabulary) ?? [],
                         forKey: SettingsKeys.customVocabulary)
        }
        let engine = CloudSpeechEngine(defaults: local ? settings : .standard, localOnly: local)
        try await engine.prewarm()
        engine.beginUtterance()
        let firstUpdate = Task { () -> Date? in
            for await update in engine.updates {
                if case .volatile(let text) = update, !text.trimmingCharacters(in: .whitespaces).isEmpty { return Date() }
            }
            return nil
        }
        defer { firstUpdate.cancel() }
        let step = 1_600 // 100 ms
        var index = 0
        let feedStarted = Date()
        while index < mono.count {
            let count = min(step, mono.count - index)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
            buffer.frameLength = AVAudioFrameCount(count)
            mono[index..<(index + count)].withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: count) }
            engine.feed(buffer)
            index += count
            try await Task.sleep(nanoseconds: UInt64(0.1 / speed * 1_000_000_000))
        }
        let released = Date()
        let text = await engine.endUtterance()
        let afterRelease = Date().timeIntervalSince(released)
        print("LIVE audio=\(String(format: "%.1f", Double(mono.count) / 16_000)) s, karmienie=\(String(format: "%.1f", released.timeIntervalSince(feedStarted))) s, PO PUSZCZENIU=\(String(format: "%.2f", afterRelease)) s, wygładzone=\(engine.lastWasPolished)")
        firstUpdate.cancel()
        if let first = await firstUpdate.value {
            print("LIVE first preview after \(first.timeIntervalSince(feedStarted)) s")
        } else if local && speed == 1 && mono.count > 16_000 * 4 {
            XCTFail("No live preview on voiced recording")
        }
        if local {
            XCTAssertFalse((text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if let expected = env["VOICEFLOW_EXPECTED"] {
                XCTAssertEqual(HallucinationFilter.normalize(text ?? ""), HallucinationFilter.normalize(expected))
            }
            if let referencePath = env["VOICEFLOW_REFERENCE_FILE"] {
                let reference = try String(contentsOfFile: referencePath, encoding: .utf8)
                let words = HallucinationFilter.normalize(reference).split(separator: " ")
                let output = HallucinationFilter.normalize(text ?? "").split(separator: " ")
                var distances = Array(0...output.count)
                for (i, word) in words.enumerated() {
                    var previous = distances[0]
                    distances[0] = i + 1
                    for (j, actual) in output.enumerated() {
                        let old = distances[j + 1]
                        distances[j + 1] = min(old + 1, distances[j] + 1, previous + (word == actual ? 0 : 1))
                        previous = old
                    }
                }
                print("LIVE reference words=\(words.count), edits=\(distances.last!), first and last three words match=\(words.prefix(3) == output.prefix(3))/\(words.suffix(3) == output.suffix(3))")
            }
            print("LIVE words=\((text ?? "").split(separator: " ").count)")
            return
        }
        print("LIVE RAW: \(engine.lastRawText)")
        print("LIVE OUT: \(text ?? "<nil>")")
        XCTAssertNotNil(text)
    }
}
