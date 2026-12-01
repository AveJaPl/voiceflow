import AVFoundation
import XCTest
@testable import VoiceFlow

/// Pomiar NA ŻYWO całego toru Flow (chmura + wygładzanie) przez prawdziwy kod
/// aplikacji. Pomijany domyślnie: wymaga kluczy i sieci, kosztuje grosze.
///
/// Uruchomienie (klucze przez środowisko, nie z repo):
///   TEST_RUNNER_VOICEFLOW_LIVE=1 TEST_RUNNER_VOICEFLOW_LIVE_WAV=/ścieżka/nagranie.wav \
///   TEST_RUNNER_OPENAI_API_KEY=… TEST_RUNNER_ANTHROPIC_API_KEY=… \
///   xcodebuild … test -only-testing:VoiceFlowTests/LiveFlowTests
final class LiveFlowTests: XCTestCase {
    func testCloudEngineOnRealRecording() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["VOICEFLOW_LIVE"] == "1", let path = env["VOICEFLOW_LIVE_WAV"] else {
            throw XCTSkip("pomiar na żywo wyłączony (VOICEFLOW_LIVE=1, VOICEFLOW_LIVE_WAV)")
        }
        let speed = Double(env["VOICEFLOW_LIVE_SPEED"] ?? "1") ?? 1
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        guard let (samples, rate) = TranscriptionWire.samples(fromWAV: data) else { return XCTFail("zły WAV") }
        let mono = TranscriptionWire.resampleLinear(samples, from: rate, to: 16_000)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

        let engine = CloudSpeechEngine()
        try await engine.prewarm()
        engine.beginUtterance()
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
        print("LIVE RAW: \(engine.lastRawText)")
        print("LIVE OUT: \(text ?? "<nil>")")
        XCTAssertNotNil(text)
    }
}
