import Foundation

/// Dostawcy, do których VoiceFlow może mieć klucz API. Wszystkie opcjonalne:
/// bez klucza dyktowanie działa lokalnie (whisper.cpp), a asystent mówi wprost,
/// czego mu brakuje.
enum APIProvider: String, CaseIterable, Identifiable {
    case openAI
    case anthropic
    case elevenLabs
    case typeSafe

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .openAI: "OpenAI"
        case .anthropic: "Anthropic (Claude)"
        case .elevenLabs: "ElevenLabs"
        case .typeSafe: "TypeSafe (Jev)"
        }
    }

    /// Do czego klucz jest potrzebny — pokazywane w Ustawieniach pod polem.
    var purpose: String {
        switch self {
        case .openAI: "Transkrypcja w chmurze (gpt-transcribe) i zapasowy głos asystenta."
        case .anthropic: "Wygładzanie tekstu (Sonnet 5.5) i mózg asystenta (Claude)."
        case .elevenLabs: "Głos asystenta."
        case .typeSafe: "Szybki router intencji asystenta (Jev)."
        }
    }

    /// Zmienna środowiskowa — wygodna przy uruchomieniu z terminala i w testach.
    /// Aplikacja z Findera jej nie widzi, więc zwykłą drogą jest Keychain.
    var environmentVariable: String {
        switch self {
        case .openAI: "OPENAI_API_KEY"
        case .anthropic: "ANTHROPIC_API_KEY"
        case .elevenLabs: "ELEVENLABS_API_KEY"
        case .typeSafe: "TYPESAFE_API_KEY"
        }
    }

    fileprivate var store: KeychainPairingTokenStore {
        KeychainPairingTokenStore(service: "pl.programo.voiceflow.apiKey.\(rawValue)", account: "apiKey")
    }

    /// Klucz w `UserDefaults`, pod który skrypt może jednorazowo podrzucić
    /// wartość. Ten sam powód co przy tokenie konta: wpis dodany do Keychaina
    /// przez `security` z terminala ma partition-list narzędzi Apple i apka go
    /// nie odczyta. Aplikacja przenosi wartość do własnego wpisu i KASUJE ją z
    /// defaults przy najbliższym starcie.
    var importDefaultsKey: String { "voiceflow.apiKeyImport.\(rawValue)" }
}

/// Jedno miejsce odczytu kluczy. Pamięć podręczna w procesie, bo odczyt z
/// Keychaina na każde dyktowanie to niepotrzebny koszt; zapis z Ustawień ją
/// unieważnia.
final class APIKeys {
    static let shared = APIKeys()

    private let lock = NSLock()
    private var cache: [APIProvider: String] = [:]
    private var loaded: Set<APIProvider> = []
    /// Notyfikacja po zmianie dowolnego klucza — UI odświeża status.
    static let didChange = Notification.Name("voiceflow.apiKeysDidChange")

    func key(_ provider: APIProvider) -> String? {
        lock.lock()
        defer { lock.unlock() }
        if !loaded.contains(provider) {
            loaded.insert(provider)
            if let stored = provider.store.loadToken(), !stored.isEmpty {
                cache[provider] = stored
            } else if let env = ProcessInfo.processInfo.environment[provider.environmentVariable], !env.isEmpty {
                cache[provider] = env
            }
        }
        return cache[provider]
    }

    func hasKey(_ provider: APIProvider) -> Bool { key(provider) != nil }

    func set(_ value: String?, for provider: APIProvider) {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        lock.lock()
        if trimmed.isEmpty {
            provider.store.clearToken()
            cache[provider] = nil
        } else {
            provider.store.saveToken(trimmed)
            cache[provider] = trimmed
        }
        loaded.insert(provider)
        lock.unlock()
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    /// Klucze podane w środowisku przy uruchomieniu (np. pierwszy start z
    /// terminala) zapisujemy do Keychaina aplikacji, żeby kolejne starty z
    /// Findera/logowania też je miały. Nigdy pod XCTest — tam środowisko jest
    /// tymczasowe, a podpis aplikacji-hosta inny niż wydania.
    func persistEnvironmentKeysIfNeeded() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        for provider in APIProvider.allCases {
            guard provider.store.loadToken() == nil,
                  let value = ProcessInfo.processInfo.environment[provider.environmentVariable], !value.isEmpty else { continue }
            set(value, for: provider)
            DebugLog.write("Keys", "klucz \(provider.rawValue) ze środowiska zapisany w Keychainie (\(value.count) znaków)")
        }
    }

    /// Jednorazowy import z `defaults` (patrz `APIProvider.importDefaultsKey`).
    /// Wołane przy starcie aplikacji. Wartość znika z plisty od razu.
    func importFromDefaultsIfNeeded(_ defaults: UserDefaults = .standard) {
        for provider in APIProvider.allCases {
            let key = provider.importDefaultsKey
            guard let value = defaults.string(forKey: key) else { continue }
            defaults.removeObject(forKey: key)
            guard !value.isEmpty else { continue }
            set(value, for: provider)
            DebugLog.write("Keys", "klucz \(provider.rawValue) zaimportowany do Keychaina (\(value.count) znaków)")
        }
    }
}
