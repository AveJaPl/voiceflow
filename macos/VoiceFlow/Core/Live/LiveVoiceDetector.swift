import Foundation

/// Detektor mowy dla trybu na żywo: dzieli ciągły strumień 16 kHz na
/// wypowiedzi. Czysta struktura bez audio i bez wątków, żeby dało się ją
/// sprawdzić na syntetycznych próbkach.
///
/// Próg jest adaptacyjny: poziom szumu pokoju liczony średnią kroczącą z
/// fragmentów bez mowy, mowa to energia kilka razy wyższa. Stały próg z
/// nasłuchu terminali (0,006) nie wystarcza, bo w pokoju z muzyką energia
/// nigdy nie spada poniżej niego i wypowiedź nie miałaby końca.
struct LiveVoiceDetector {
    enum Event: Equatable {
        case none
        /// Mowa zaczęła się na dobre (po `onsetSamples`) — do przerwania głosu agenta.
        case speechStarted
        /// Wypowiedź z ciszą na końcu, z kawałkiem audio sprzed początku mowy.
        case utterance([Float])
        /// Mowa była za krótka na polecenie (kaszel, stuknięcie).
        case discarded
    }

    static let sampleRate = 16_000
    /// Tyle mowy z rzędu, zanim uznamy, że ktoś mówi (200 ms).
    static let onsetSamples = 3_200
    /// W trakcie odpowiedzi agenta: dłużej (350 ms), żeby echo głośnika nie przerywało.
    static let echoOnsetSamples = 5_600
    /// Tyle ciszy kończy wypowiedź (700 ms).
    static let endSilenceSamples = 11_200
    /// Bezpiecznik: wypowiedź idzie do transkrypcji najpóźniej po 30 s.
    static let maxUtteranceSamples = 30 * 16_000
    /// Krócej niż 0,35 s mowy to nie polecenie.
    static let minSpeechSamples = 5_600
    /// Audio sprzed startu mowy (300 ms) — bez niego ginie pierwsza sylaba.
    static let preRollSamples = 4_800

    /// Najniższy próg mowy (cichy pokój, mikrofon MacBooka: szum ~0,004 RMS).
    var baseThreshold: Float = 0.008
    /// Agent mówi przez głośnik: próg rośnie, żeby jego głos nie był „mową”.
    var echoGuard = false

    private(set) var noiseFloor: Float = 0.003
    private(set) var inSpeech = false
    private var preRoll: [Float] = []
    private var segment: [Float] = []
    private var speechRun = 0
    private var silentRun = 0
    private var speechSamples = 0

    var threshold: Float {
        echoGuard ? max(0.045, noiseFloor * 10) : max(baseThreshold, noiseFloor * 3.5)
    }

    mutating func reset() {
        preRoll.removeAll(keepingCapacity: true)
        segment.removeAll(keepingCapacity: true)
        inSpeech = false
        speechRun = 0
        silentRun = 0
        speechSamples = 0
    }

    mutating func feed(_ chunk: [Float]) -> Event {
        guard !chunk.isEmpty else { return .none }
        let energy = Self.rms(chunk)
        let limit = threshold
        if !inSpeech {
            preRoll.append(contentsOf: chunk)
            if preRoll.count > Self.preRollSamples + chunk.count { preRoll.removeFirst(preRoll.count - Self.preRollSamples - chunk.count) }
            if energy >= limit {
                speechRun += chunk.count
            } else {
                speechRun = 0
                // Szum pokoju uczymy się tylko wtedy, gdy agent milczy — inaczej
                // jego głos z głośnika podniósłby próg na stałe.
                if !echoGuard { noiseFloor = max(0.001, noiseFloor * 0.97 + energy * 0.03) }
            }
            let onset = echoGuard ? Self.echoOnsetSamples : Self.onsetSamples
            guard speechRun >= onset else { return .none }
            inSpeech = true
            segment = preRoll
            preRoll.removeAll(keepingCapacity: true)
            speechSamples = speechRun
            silentRun = 0
            return .speechStarted
        }
        segment.append(contentsOf: chunk)
        // Histereza: w środku zdania cichsze sylaby nie kończą wypowiedzi.
        if energy >= limit * 0.6 {
            silentRun = 0
            speechSamples += chunk.count
        } else {
            silentRun += chunk.count
        }
        guard silentRun >= Self.endSilenceSamples || segment.count >= Self.maxUtteranceSamples else { return .none }
        let audio = segment
        let spoken = speechSamples
        reset()
        return spoken >= Self.minSpeechSamples ? .utterance(audio) : .discarded
    }

    static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for sample in samples { sum += sample * sample }
        return (sum / Float(samples.count)).squareRoot()
    }
}
