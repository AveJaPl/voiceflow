import AVFoundation
import Foundation

/// Ciągły nasłuch dla agenta na żywo: własny `AudioCapture` (ten sam wybór
/// mikrofonu co dyktowanie, więc przy AirPods słucha wbudowany mikrofon, a głos
/// agenta idzie do słuchawek), przeliczenie do 16 kHz mono i `LiveVoiceDetector`.
///
/// Zdarzenia wychodzą na głównym wątku. Dyktowanie skrótem wycisza nasłuch
/// (`setMuted`), żeby to samo audio nie trafiło do agenta dwa razy.
final class LiveListener {
    var onSpeechStarted: (@MainActor () -> Void)?
    var onUtterance: (@MainActor ([Float]) -> Void)?
    var onDiscarded: (@MainActor () -> Void)?
    /// Poziom mikrofonu 0…1 (~15 razy na sekundę) do wskaźnika na karcie.
    var onLevel: (@MainActor (Float) -> Void)?

    private let capture = AudioCapture()
    private let queue = DispatchQueue(label: "pl.programo.voiceflow.live", qos: .userInitiated)
    private let resampler = MonoResampler()
    // Stan poniżej czytany i zmieniany wyłącznie na `queue`.
    private var detector = LiveVoiceDetector()
    private var muted = false
    private var feeding = false
    private var levelSamples = 0
    private var levelPeak: Float = 0

    private(set) var isRunning = false

    func start() throws {
        guard !isRunning else { return }
        capture.onBuffer = { [weak self] buffer, _ in
            guard let self, let mono = self.resampler.convert(buffer) else { return }
            self.queue.async { self.feed(mono) }
        }
        try capture.start()
        isRunning = true
        queue.sync {
            detector.reset()
            feeding = true
        }
        DebugLog.write("Live", "nasłuch włączony")
    }

    func stop() {
        guard isRunning else { return }
        capture.stop()
        capture.onBuffer = nil
        isRunning = false
        queue.sync {
            feeding = false
            detector.reset()
        }
        DebugLog.write("Live", "nasłuch wyłączony")
    }

    func setMuted(_ value: Bool) {
        queue.async { [weak self] in
            guard let self, muted != value else { return }
            muted = value
            detector.reset()
        }
    }

    /// Agent mówi przez głośnik — detektor podnosi próg (ochrona przed echem).
    func setAgentSpeaking(_ speaking: Bool) {
        queue.async { [weak self] in self?.detector.echoGuard = speaking }
    }

    private func feed(_ samples: [Float]) {
        guard feeding, !muted else { return }
        // Wskaźnik: szczyt RMS z ~66 ms, przeskalowany tak, że zwykła mowa to ~0,6–0,9.
        levelPeak = max(levelPeak, LiveVoiceDetector.rms(samples))
        levelSamples += samples.count
        if levelSamples >= 1_056 {
            let level = min(1, (levelPeak * 9).squareRoot())
            levelSamples = 0
            levelPeak = 0
            Task { @MainActor [weak self] in self?.onLevel?(level) }
        }
        switch detector.feed(samples) {
        case .none:
            break
        case .speechStarted:
            Task { @MainActor [weak self] in self?.onSpeechStarted?() }
        case .utterance(let audio):
            Task { @MainActor [weak self] in self?.onUtterance?(audio) }
        case .discarded:
            Task { @MainActor [weak self] in self?.onDiscarded?() }
        }
    }
}

/// Przelicza bufor z mikrofonu (dowolna częstotliwość, kanały) na 16 kHz mono
/// Float32. Wołane z wątku dostarczania audio, jeden wątek naraz.
final class MonoResampler {
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?
    private var source: AVAudioFormat?
    private let lock = NSLock()

    func convert(_ buffer: AVAudioPCMBuffer) -> [Float]? {
        lock.lock()
        defer { lock.unlock() }
        if converter == nil || source != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: target)
            source = buffer.format
        }
        guard let converter else { return nil }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate) + 16
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
        var provided = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, outStatus in
            if provided { outStatus.pointee = .noDataNow; return nil }
            provided = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, error == nil, let channel = out.floatChannelData else { return nil }
        return Array(UnsafeBufferPointer(start: channel[0], count: Int(out.frameLength)))
    }
}
