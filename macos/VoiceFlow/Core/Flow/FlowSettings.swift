import Foundation

/// Ustawienia trybu „Flow” (chmurowa transkrypcja + wygładzanie) i asystenta.
/// Osobny plik zamiast dopisywania do `SettingsKeys`, żeby Core nie zależał od
/// UI. Wartości domyślne zależą od tego, czy są klucze: bez kluczy aplikacja
/// zachowuje się dokładnie jak przed tą zmianą (whisper lokalnie, bez LLM).
enum FlowSettings {
    enum Key {
        static let polishEnabled = "voiceflow.flow.polishEnabled"
        static let polishModel = "voiceflow.flow.polishModel"
        static let microphoneMode = "voiceflow.flow.microphoneMode"
        static let pressEnterCommand = "voiceflow.flow.pressEnterCommand"
        static let assistantEnabled = "voiceflow.assistant.enabled"
        static let assistantModel = "voiceflow.assistant.model"
        static let assistantHotkeyKeyCode = "voiceflow.assistant.hotkeyKeyCode"
        static let assistantSpeaks = "voiceflow.assistant.speaks"
        static let assistantVoiceProvider = "voiceflow.assistant.voiceProvider"
        static let elevenLabsVoiceID = "voiceflow.assistant.elevenLabsVoiceID"
        static let codexModel = "voiceflow.assistant.codexModel"
        static let codexEffort = "voiceflow.assistant.codexEffort"
        static let jevEnabled = "voiceflow.assistant.jevEnabled"
        static let liveFastModel = "voiceflow.live.fastModel"
        static let liveDeepModel = "voiceflow.live.deepModel"
    }

    static var defaults: UserDefaults { .standard }

    private static func bool(_ key: String, default value: Bool) -> Bool {
        defaults.object(forKey: key) == nil ? value : defaults.bool(forKey: key)
    }

    private static func string(_ key: String, default value: String) -> String {
        let stored = defaults.string(forKey: key)?.trimmingCharacters(in: .whitespaces) ?? ""
        return stored.isEmpty ? value : stored
    }

    // MARK: - Dyktowanie

    /// Wygładzanie Claude'em (fillery, interpunkcja, autopoprawki). Domyślnie
    /// włączone, gdy jest klucz Anthropic.
    static var polishEnabled: Bool {
        bool(Key.polishEnabled, default: true) && APIKeys.shared.hasKey(.anthropic)
    }

    /// Sonnet 5.5 domyślnie: na dyktowaniach Wojtka wycinał „generalnie/tak jakby”
    /// i poprawiał przesłyszenia lepiej niż Haiku (2,3 s vs 1,4 s mediany na
    /// całym tekście; kawałki wygładzane w tle chowają tę różnicę).
    static var polishModel: String {
        ProcessInfo.processInfo.environment["VOICEFLOW_POLISH_MODEL"] ?? string(Key.polishModel, default: "claude-sonnet-5-5")
    }

    /// „Enter” / „wyślij” na końcu dyktowania naciska Return po wklejeniu.
    static var pressEnterCommand: Bool { bool(Key.pressEnterCommand, default: true) }

    static var microphoneMode: MicrophoneMode {
        defaults.string(forKey: Key.microphoneMode).flatMap(MicrophoneMode.init(rawValue:)) ?? .builtInWhenBluetooth
    }

    /// Języki dla `gpt-transcribe`. Polski zawsze z angielskim: Wojtek wtrąca
    /// angielskie nazwy (deploy, commit, prompt), a model z listą dwóch języków
    /// zapisuje je poprawnie zamiast spolszczać.
    static func transcriptionLanguages(_ defaults: UserDefaults = .standard) -> [String] {
        switch defaults.string(forKey: SettingsKeys.language) {
        case "english": ["en"]
        default: ["pl", "en"]
        }
    }

    // MARK: - Asystent

    static var assistantEnabled: Bool { bool(Key.assistantEnabled, default: true) }
    static var assistantModel: String { string(Key.assistantModel, default: "claude-haiku-5-5") }
    /// Agent na żywo: model do rozmowy i klikania (każda sekunda słychać).
    static var liveFastModel: String { string(Key.liveFastModel, default: "claude-haiku-5-5") }
    /// Agent na żywo: model, któremu szybki przekazuje trudne pytania (`think_deeper`).
    static var liveDeepModel: String { string(Key.liveDeepModel, default: "claude-opus-5-5") }
    /// `VOICEFLOW_ASSISTANT_SILENT=1` — pomiar asystenta z testów bez dźwięku
    /// i bez zapisu do historii użytkownika.
    static var isSilentTestRun: Bool { ProcessInfo.processInfo.environment["VOICEFLOW_ASSISTANT_SILENT"] == "1" }
    static var assistantSpeaks: Bool { !isSilentTestRun && bool(Key.assistantSpeaks, default: true) }
    /// 0 = brak osobnego skrótu (asystent tylko po frazie „voice command” albo z menu).
    static var assistantHotkeyKeyCode: Int { defaults.integer(forKey: Key.assistantHotkeyKeyCode) }
    static var codexModel: String { string(Key.codexModel, default: "gpt-6.1-sol") }
    static var codexEffort: String { string(Key.codexEffort, default: "low") }
    static var jevEnabled: Bool { bool(Key.jevEnabled, default: true) && APIKeys.shared.hasKey(.typeSafe) }
    static var voiceProviderRaw: String { string(Key.assistantVoiceProvider, default: "elevenLabs") }
    static var elevenLabsVoiceID: String { defaults.string(forKey: Key.elevenLabsVoiceID) ?? "" }
}

/// Skąd brać dźwięk.
enum MicrophoneMode: String, CaseIterable, Identifiable {
    /// Systemowe domyślne wejście, jak dotąd.
    case system
    /// Gdy domyślnym wejściem są słuchawki Bluetooth, nagrywaj wbudowanym
    /// mikrofonem Maca. Słuchawki Bluetooth nagrywają w trybie rozmów (24 kHz
    /// lub mniej, z mocną kompresją), a samo otwarcie ich mikrofonu przełącza
    /// też odsłuch w ten tryb, więc muzyka gra gorzej przez całe dyktowanie.
    case builtInWhenBluetooth
    /// Zawsze wbudowany mikrofon.
    case builtIn

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: "Systemowe wejście"
        case .builtInWhenBluetooth: "Wbudowany, gdy słuchawki są na Bluetooth (zalecane)"
        case .builtIn: "Zawsze wbudowany"
        }
    }
}
