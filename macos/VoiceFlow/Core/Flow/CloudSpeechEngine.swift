import AVFoundation
import Accelerate
import AppKit

/// Rolling dictation with replaceable local previews and ordered final chunks.
final class CloudSpeechEngine: SpeechEngine {
    private let queue = DispatchQueue(label: "pl.programo.voiceflow.cloud-asr", qos: .userInteractive)
    private let defaults: UserDefaults
    private let transcriber: OpenAITranscriber
    private let polisher: TextPolisher
    /// Lokalny whisper na wypadek braku sieci/klucza. Ładuje model leniwie,
    /// przy pierwszej awarii, i sam go zwalnia po bezczynności.
    let fallback: WhisperSpeechEngine
    private let previewEngine: WhisperSpeechEngine

    private var continuation: AsyncStream<TranscriptUpdate>.Continuation?
    let updates: AsyncStream<TranscriptUpdate>

    private let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?
    private var converterSourceFormat: AVAudioFormat?

    // Stan wypowiedzi — WYŁĄCZNIE na `queue`.
    private var isFeeding = false
    private var samples: [Float] = []
    private var generation = 0
    private var processedSamples = 0
    private let localOnly: Bool
    private var logCategory: String { localOnly ? "LocalASR" : "CloudASR" }
    private var previewEnabled = true
    private var previewBusy = false
    private var previewAt = 0
    private var nextPreviewChunk = 0
    private var finalizedPreviews: [Int: String] = [:]
    private var previewPrefix = ""
    private var previewTail = ""
    /// Surowa transkrypcja kolejnych kawałków (liczone równolegle w tle).
    private var chunkTasks: [Task<String, Never>] = []
    /// Wygładzone grupy kawałków zamkniętych na dłuższej pauzie.
    private var groupTasks: [Task<Group, Never>] = []
    /// Od którego kawałka zaczyna się grupa, której jeszcze nikt nie wygładza.
    private var groupStartChunk = 0
    private var groupStartSample = 0
    private var contextPrompt = ""
    private var appName = ""
    /// Wypowiedź idzie do asystenta — wygładzanie tylko by ją opóźniło.
    private var skipPolish = false

    /// Grupa kawałków: surowy tekst i to, co trafi do aplikacji.
    struct Group {
        var raw: String
        var text: String
        /// Wygładzona przez LLM albo czysta na tyle, że nie musiała.
        var polished: Bool
    }

    /// Surowy tekst ostatniej wypowiedzi — do historii („co naprawdę padło”).
    /// Czytany przez `SessionController` po `endUtterance`.
    private(set) var lastRawText = ""
    /// Czy CAŁY wynik przeszedł przez wygładzanie. `SessionController` nie
    /// wygładza wtedy drugi raz.
    private(set) var lastWasPolished = false

    static let sampleRate = 16_000
    /// Kawałek do transkrypcji wysyłamy po tylu sekundach — krótkie kawałki
    /// liczą się równolegle i po puszczeniu klawisza zostaje mały ogon.
    static let chunkMinSeconds = 8
    /// Cięcia szukamy w ostatnich sekundach przed bieżącym końcem.
    static let cutSearchSeconds = 4
    /// Cisza: RMS najcichszego okna poniżej tego progu.
    static let pauseRMS: Float = 0.012
    static let hardChunkSeconds = 20
    /// Wygładzamy dopiero grupy, które zamyka DŁUGA pauza (600 ms, koniec
    /// myśli). Wygładzanie krótkich kawałków osobno psuło zdania na granicach
    /// („żeby. Żeby”, „maila. że” — zmierzone 1.12.2026), a wtrącenia i
    /// powtórzenia przez granicę zostawały.
    static let groupMinSeconds = 30
    static let longPauseWindow = 9_600

    init(defaults: UserDefaults = .standard, transcriber: OpenAITranscriber = OpenAITranscriber(),
         polisher: TextPolisher = TextPolisher(), localOnly: Bool) {
        self.localOnly = localOnly
        self.defaults = defaults
        self.transcriber = transcriber
        self.polisher = polisher
        self.fallback = WhisperSpeechEngine(language: "pl", defaults: defaults)
        if WhisperModelChoice.current(defaults) != .base,
           FileManager.default.fileExists(atPath: WhisperModelProvisioner.modelURL(for: .base).path) {
            self.previewEngine = WhisperSpeechEngine(language: "pl", defaults: defaults, fixedModel: .base)
        } else {
            self.previewEngine = fallback
        }
        var cont: AsyncStream<TranscriptUpdate>.Continuation!
        self.updates = AsyncStream { c in cont = c }
        self.continuation = cont
    }

    func prewarm() async throws {
        // Nic do ładowania. Bez klucza nie rzucamy: pierwsze dyktowanie pójdzie
        // lokalnie, a log powie dlaczego.
        if localOnly {
            try await fallback.prewarm()
            if previewEngine !== fallback, defaults.object(forKey: SettingsKeys.livePreview) as? Bool ?? true {
                try? await previewEngine.prewarm()
            }
            return
        }
        if !APIKeys.shared.hasKey(.openAI) {
            DebugLog.write(logCategory, "brak klucza OpenAI — dyktowanie pójdzie lokalnym whisperem")
        }
    }

    /// Wołane przez `SessionController` zaraz po `beginUtterance()`.
    func setSkipPolishForCurrentUtterance(_ skip: Bool) {
        queue.async { [weak self] in self?.skipPolish = skip }
    }

    func beginUtterance() {
        // Kontekst dla modelu: w jakiej aplikacji piszemy. Czytane na głównym
        // wątku (stąd woła SessionController), zanim cokolwiek trafi na kolejkę.
        let appName = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
        let prompt = appName.isEmpty ? "Dyktowanie." : "Dyktowanie w aplikacji \(appName)."
        queue.async { [weak self] in
            guard let self else { return }
            generation &+= 1
            samples.removeAll(keepingCapacity: true)
            processedSamples = 0
            previewBusy = false
            previewAt = 0
            nextPreviewChunk = 0
            previewPrefix = ""
            previewTail = ""
            finalizedPreviews.removeAll()
            previewEnabled = defaults.object(forKey: SettingsKeys.livePreview) as? Bool ?? true
            chunkTasks.removeAll()
            groupTasks.removeAll()
            groupStartChunk = 0
            groupStartSample = 0
            contextPrompt = prompt
            self.appName = appName
            skipPolish = false
            isFeeding = true
        }
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        queue.async { [weak self] in
            guard let self, isFeeding, let mono = resample(buffer) else { return }
            samples.append(contentsOf: mono)
            cutChunkIfReady()
            schedulePreview()
        }
    }

    func endUtterance() async -> String? {
        let (groups, openChunks, previousChunk, tail, myGeneration):
            ([Task<Group, Never>], [Task<String, Never>], Task<String, Never>?, [Float], Int) = queue.sync {
            isFeeding = false
            let tail = samples
            samples = []
            let open = Array(chunkTasks[min(groupStartChunk, chunkTasks.count)...])
            let previous = groupStartChunk > 0 ? chunkTasks[groupStartChunk - 1] : nil
            return (groupTasks, open, previous, tail, generation)
        }
        let started = Date()
        // Ogon liczy się równolegle z czekaniem na kawałki z tła.
        let tailTask: Task<String, Never>? = Self.hasSpeech(tail)
            ? Task { [weak self] in await self?.transcribePiece(tail) ?? "" } : nil
        var raws: [String] = []
        for task in openChunks { raws.append(await task.value) }
        if let tailTask { raws.append(await tailTask.value) }
        let context = await previousChunk?.value ?? ""
        let last = await polishGroup(raws, preceding: context)
        var results: [Group] = []
        for task in groups { results.append(await task.value) }
        results.append(last)

        guard queue.sync(execute: { generation == myGeneration }) else { return nil }
        let nonEmpty = results.filter { !$0.raw.isEmpty }
        lastRawText = nonEmpty.map(\.raw).joined(separator: " ")
        lastWasPolished = !nonEmpty.isEmpty && nonEmpty.allSatisfy(\.polished)
        let text = Self.join(nonEmpty.map(\.text))
        DebugLog.write(logCategory, String(format: "domknięte po puszczeniu: %.2f s (grup z tła: %d, kawałków w ostatniej: %d, ogon %.1f s, wygładzone: %@)",
                                          Date().timeIntervalSince(started), groups.count, raws.count,
                                          Double(tail.count) / Double(Self.sampleRate), lastWasPolished ? "tak" : "nie"))
        return text.isEmpty ? nil : text
    }

    /// Grupy sklejamy spacją, chyba że wygładzanie zakończyło poprzednią
    /// akapitem albo listą — wtedy nową linią.
    static func join(_ parts: [String]) -> String {
        var result = ""
        for part in parts where !part.isEmpty {
            if result.isEmpty { result = part; continue }
            result += (result.hasSuffix("\n") || part.hasPrefix("- ")) ? "\n" + part : " " + part
        }
        return result
    }

    func cancelUtterance() {
        queue.async { [weak self] in
            guard let self else { return }
            isFeeding = false
            generation &+= 1
            samples.removeAll(keepingCapacity: true)
            chunkTasks.forEach { $0.cancel() }
            groupTasks.forEach { $0.cancel() }
            chunkTasks.removeAll()
            groupTasks.removeAll()
            groupStartChunk = 0
            groupStartSample = 0
            processedSamples = 0
            previewBusy = false
            previewAt = 0
            nextPreviewChunk = 0
            previewPrefix = ""
            previewTail = ""
            finalizedPreviews.removeAll()
            previewEnabled = defaults.object(forKey: SettingsKeys.livePreview) as? Bool ?? true
        }
    }

    // MARK: - Kawałki i grupy (WYŁĄCZNIE na `queue`)

    private func cutChunkIfReady() {
        let pending = samples.count
        let minimum = localOnly ? 16 : Self.chunkMinSeconds
        guard pending >= minimum * Self.sampleRate else { return }
        let searchStart = max(0, samples.count - Self.cutSearchSeconds * Self.sampleRate)
        // Najpierw szukamy długiej pauzy (koniec myśli), potem krótkiej.
        let long = Self.quietestPoint(in: samples, from: searchStart, to: samples.count, window: Self.longPauseWindow)
        let short = Self.quietestPoint(in: samples, from: searchStart, to: samples.count)
        let isLongPause = long.rms < Self.pauseRMS
        let forced = pending >= Self.hardChunkSeconds * Self.sampleRate
        guard isLongPause || short.rms < Self.pauseRMS || forced else { return }
        let cut = isLongPause ? long.index : short.index
        let piece = Array(samples[..<cut])
        samples.removeFirst(cut)
        processedSamples += cut
        previewAt = processedSamples
        previewTail = ""
        if Self.hasSpeech(piece) {
            let index = chunkTasks.count
            let session = generation
            chunkTasks.append(Task<String, Never> { [weak self] in
                guard let self else { return "" }
                let text = await transcribePiece(piece)
                queue.async {
                    guard self.isFeeding, self.previewEnabled, self.generation == session else { return }
                    self.finalizedPreviews[index] = text
                    while let next = self.finalizedPreviews.removeValue(forKey: self.nextPreviewChunk) {
                        self.previewPrefix = Self.join([self.previewPrefix, next])
                        self.nextPreviewChunk += 1
                    }
                    self.publishPreview()
                }
                return text
            })
            DebugLog.write(logCategory, String(format: "kawałek %.1f s w kolejce (pauza %@)",
                                              Double(piece.count) / Double(Self.sampleRate),
                                              isLongPause ? "długa" : forced ? "wymuszona" : "krótka"))
        }
        let groupSeconds = (processedSamples - groupStartSample) / Self.sampleRate
        guard isLongPause || groupSeconds >= 60, groupSeconds >= Self.groupMinSeconds, groupStartChunk < chunkTasks.count else { return }
        let members = Array(chunkTasks[groupStartChunk...])
        let previous = groupStartChunk > 0 ? chunkTasks[groupStartChunk - 1] : nil
        groupStartChunk = chunkTasks.count
        groupStartSample = processedSamples
        groupTasks.append(Task<Group, Never> { [weak self] in
            var raws: [String] = []
            for task in members { raws.append(await task.value) }
            let context = await previous?.value ?? ""
            return await self?.polishGroup(raws, preceding: context) ?? Group(raw: "", text: "", polished: false)
        })
        DebugLog.write(logCategory, "grupa \(members.count) kawałków (\(groupSeconds) s) zamknięta w tle")
    }

    private func localText(_ audio: [Float], using engine: WhisperSpeechEngine, preview: Bool = false) async -> String {
        let terms = defaults.stringArray(forKey: SettingsKeys.customVocabulary) ?? []
        let language = FlowSettings.transcriptionLanguages(defaults).first ?? "pl"
        let text = await engine.transcribeExternal(samples: audio, prompt: terms.joined(separator: ", "), language: language, filterSilence: preview)
        return TranscriptCleanup.removeSoundTags(text)
    }

    private func publishPreview() {
        // Keep the last complete preview on screen until all earlier sections
        // are ready. A fast partial from the next section must not erase them.
        guard nextPreviewChunk == chunkTasks.count else { return }
        let text = [previewPrefix, previewTail].filter { !$0.isEmpty }.joined(separator: " ")
        if !text.isEmpty { continuation?.yield(.volatile(text)) }
    }

    private func schedulePreview() {
        let position = processedSamples + samples.count
        guard previewEnabled, !previewBusy, position - previewAt >= Self.sampleRate else { return }
        previewAt = position
        let audio = samples
        guard Self.hasSpeech(audio) else { return }
        previewBusy = true
        let session = generation
        let segment = processedSamples
        Task {
            let text = await localText(audio, using: previewEngine, preview: true)
            queue.async {
                guard self.generation == session else { return }
                self.previewBusy = false
                guard self.isFeeding, self.processedSamples == segment, !text.isEmpty else { return }
                self.previewTail = text
                self.publishPreview()
            }
        }
    }

    /// Jedno wygładzenie całej grupy — tak samo dla grup z tła i dla reszty po
    /// puszczeniu klawisza.
    private func polishGroup(_ raws: [String], preceding: String) async -> Group {
        let pieces = raws.filter { !$0.isEmpty }
        let raw = pieces.joined(separator: " ")
        guard !raw.isEmpty else { return Group(raw: "", text: "", polished: true) }
        let (app, skip) = queue.sync { (appName, skipPolish) }
        guard !localOnly, !skip, FlowSettings.polishEnabled else {
            return Group(raw: raw, text: TranscriptCleanup.basic(raw), polished: skip || localOnly)
        }
        // Jeden czysty kawałek z ASR nie potrzebuje LLM — oszczędza ~0,7 s.
        // Kilka kawałków zawsze: granice cięcia stawiają fałszywe kropki.
        guard pieces.count > 1 || TextPolisher.needsPolish(raw) else {
            return Group(raw: raw, text: TranscriptCleanup.basic(raw), polished: true)
        }
        let vocabulary = (defaults.stringArray(forKey: SettingsKeys.customVocabulary) ?? []) + Self.builtInKeywords
        let polished = await polisher.polish(raw, context: .init(appName: app, vocabulary: vocabulary,
                                                                precedingText: String(preceding.suffix(300))))
        return Group(raw: raw, text: polished ?? TranscriptCleanup.basic(raw), polished: polished != nil)
    }

    /// Chmura, a przy błędzie lokalny whisper z tego samego audio.
    private func transcribePiece(_ piece: [Float]) async -> String {
        if localOnly { return await localText(piece, using: fallback) }
        let vocabulary = defaults.stringArray(forKey: SettingsKeys.customVocabulary) ?? []
        let keywords = vocabulary + Self.builtInKeywords
        let fullPrompt = queue.sync { contextPrompt }
        let seconds = Double(piece.count) / Double(Self.sampleRate)
        let started = Date()
        do {
            let text = try await transcriber.transcribe(
                samples: piece, languages: FlowSettings.transcriptionLanguages(defaults),
                keywords: keywords, prompt: fullPrompt, timeout: 6 + seconds * 0.4
            )
            DebugLog.write(logCategory, String(format: "gpt-transcribe: %.1f s audio → %.2f s", seconds, Date().timeIntervalSince(started)))
            return text
        } catch {
            // Escape anuluje zadania kawałków — wtedy NIE liczymy lokalnie.
            if Task.isCancelled || (error as? URLError)?.code == .cancelled || error is CancellationError { return "" }
            DebugLog.write(logCategory, "chmura nie odpowiedziała (\(error.localizedDescription)) — liczę lokalnie")
            let language = defaults.string(forKey: SettingsKeys.language) == "english" ? "en" : "pl"
            let local = await fallback.transcribeExternal(samples: piece, prompt: vocabulary.joined(separator: ", "), language: language)
            return TranscriptCleanup.isJunk(local) ? "" : local
        }
    }

    /// Terminy, które padają u Wojtka codziennie i których żaden model nie zna
    /// z pisowni. Słownik użytkownika dochodzi przed nimi.
    static let builtInKeywords = ["voice command", "Claude", "Claude Code", "Codex", "T3 Code", "VoiceFlow", "Coolify", "Supabase", "CRM", "Opus", "Fable", "Sonnet", "Haiku"]

    // MARK: - Pomocnicze (czyste, testowane)

    /// Środek najcichszego okna (domyślnie 200 ms) i jego RMS.
    static func quietestPoint(in samples: [Float], from start: Int, to end: Int, window: Int = 3_200) -> (index: Int, rms: Float) {
        let hop = 800
        guard start >= 0, end - start > window else { return (end, 0) }
        return samples.withUnsafeBufferPointer { buffer in
            var bestIndex = start
            var bestEnergy = Float.greatestFiniteMagnitude
            for index in stride(from: start, through: end - window, by: hop) {
                var sum: Float = 0
                vDSP_svesq(buffer.baseAddress! + index, 1, &sum, vDSP_Length(window))
                if sum < bestEnergy { bestEnergy = sum; bestIndex = index }
                if sum == 0 { break }
            }
            return (bestIndex + window / 2, (bestEnergy / Float(window)).squareRoot())
        }
    }

    /// Czy w nagraniu w ogóle jest głos — 0,1 s ponad progiem. Chroni przed
    /// wysyłaniem ciszy (stuknięcie klawisza) i halucynacjami na pustym audio.
    static func hasSpeech(_ samples: [Float], threshold: Float = 0.006) -> Bool {
        guard samples.count >= sampleRate / 10 else { return false }
        let window = 800
        var loudWindows = 0
        var index = 0
        while index + window <= samples.count {
            var sum: Float = 0
            for i in index..<(index + window) { sum += samples[i] * samples[i] }
            if (sum / Float(window)).squareRoot() > threshold { loudWindows += 1 }
            if loudWindows >= 2 { return true }
            index += window
        }
        return false
    }

    private func resample(_ buffer: AVAudioPCMBuffer) -> [Float]? {
        if converter == nil || converterSourceFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: targetFormat)
            converterSourceFormat = buffer.format
        }
        guard let converter else { return nil }
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return nil }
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
