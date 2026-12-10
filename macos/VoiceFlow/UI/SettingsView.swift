import SwiftUI
import AppKit

/// Klucze UserDefaults — te SAME, których czytają `AudioDucker` i
/// `DiscordMuteToggle` (Core/), żeby ustawienia i mechanizm nigdy się nie
/// rozjechały. Zmiana tutaj działa NATYCHMIAST, bo obie klasy czytają
/// UserDefaults na żywo przy każdym `start()`, nie raz przy starcie aplikacji.
enum SettingsKeys {
    static let duckingEnabled = "voiceflow.audioDuckingEnabled"
    static let duckVolume = "voiceflow.duckVolume"
    static let discordKeyCode = "voiceflow.discordMuteHotkeyKeyCode"
    static let discordModifierFlags = "voiceflow.discordMuteHotkeyModifierFlags"
    static let insertionMode = "voiceflow.insertionMode"
    /// Transkrypcja na żywo. Wyłączona = whisper NIE dekoduje w trakcie
    /// mówienia (co 300 ms), tylko raz, na końcu — mikrofon zbiera samo audio.
    /// Na maszynie bez zapasu mocy to jest różnica między „mieli" a „nie mieli".
    static let livePreview = "voiceflow.livePreviewEnabled"
    static let language = "voiceflow.language"
    static let mainHotkeyKeyCode = "voiceflow.mainHotkeyKeyCode"
    static let speechEngine = "voiceflow.speechEngine"
    /// Model whisper.cpp — patrz `WhisperModelChoice` po pomiary, na których
    /// oparto domyślny wybór.
    static let whisperModel = "voiceflow.whisperModel"
    /// Po ilu minutach bez dyktowania whisper zwalnia model z pamięci (0 = nigdy).
    static let modelIdleUnloadMinutes = "voiceflow.modelIdleUnloadMinutes"
    static let micIsolationEnabled = "voiceflow.micIsolationEnabled"
    static let pillPositionX = "voiceflow.pillPositionX"
    static let pillPositionY = "voiceflow.pillPositionY"
    static let customVocabulary = "voiceflow.customVocabulary"
    static let discordPresenceEnabled = "voiceflow.discordPresenceEnabled"
    static let discordPresenceClientID = "voiceflow.discordPresenceClientID"
    /// Adres serwera konta (relay). Klucz historycznie nazywał się
    /// `remoteMicHost` — zostaje, żeby istniejące instalacje nie straciły
    /// adresu przy aktualizacji.
    static let accountHost = "voiceflow.remoteMicHost"
    /// „Laboratorium”: pokazuje w Ustawieniach funkcje eksperymentalne
    /// (Discord, komendy głosowe). Domyślnie schowane — publiczna apka ma mieć
    /// mało opcji, a te są dla kilku osób.
    static let labEnabled = "voiceflow.labEnabled"
    /// Własny serwer transkrypcji (kontrakt `TranscriptionWire`). Pusty =
    /// liczenie lokalne. Używany, gdy `speechEngine == .server`.
    static let transcriptionServerURL = "voiceflow.transcriptionServerURL"
    /// Mac udostępnia własny silnik w LAN (`EngineShareServer`). Domyślnie NIE.
    static let engineShareEnabled = "voiceflow.engineShareEnabled"
    // Wspólny pokój dyktowania — jedyna część aplikacji, która cokolwiek wysyła
    // poza tę maszynę, i wyłącznie zdarzenia obecności oraz liczby.
    static let roomEnabled = "voiceflow.roomEnabled"
    static let roomServer = "voiceflow.roomServer"
    static let roomCode = "voiceflow.roomCode"
    static let roomToken = "voiceflow.roomToken"
    static let roomDuckForOthers = "voiceflow.roomDuckForOthers"
    static let roomShareClaudeUsage = "voiceflow.roomShareClaudeUsage"
    static let roomDisplayName = "voiceflow.roomDisplayName"
    /// E-mail zalogowanego konta — czysto informacyjny (token mieszka w
    /// Keychainie); sidebar pokazuje go w lewym dolnym rogu.
    static let accountEmail = "voiceflow.accountEmail"
    /// Tryb nasłuchu: mikrofon chodzi ciągle i słucha komend głosowych
    /// („terminal pierwszy nasłuchuj"). Domyślnie WYŁĄCZONY.
    static let ambientEnabled = "voiceflow.ambientEnabled"
}

/// Modyfikator do przytrzymania jako główny skrót dyktowania. TYLKO klawisze
/// modyfikujące (nie kombinacje z literą jak przy Discordzie) — trzymamy
/// jeden z nich, to jest cała semantyka hold-to-talk.
///
/// Prawy ⌘ (poprzedni domyślny) leży dosłownie obok Return/Enter — realnie
/// zaobserwowane 2026-08-09: koliduje z ⌘+Enter (częste w czatach, np. wysyłka
/// wiadomości), bo prawa ręka naturalnie sięga po PRAWY ⌘ przy tym skrócie.
/// Prawy ⌥ jest teraz domyślny — nic powszechnego nie używa go jako modyfikatora.
enum MainHotkey: String, CaseIterable, Identifiable {
    /// Fn/Globe — TEN SAM wybór co Wispr Flow i wbudowane Dyktowanie Apple,
    /// właśnie dlatego że prawie nic go nie używa jako pojedynczego
    /// modyfikatora. keyCode i bit ZMIERZONE sondą 2026-08-09 (nie zgadywane),
    /// patrz Hotkey/HotkeyMonitor.swift.
    case fn
    /// F5 as a standard function key. A Mac can also map its dictation key to F5.
    case f5
    case rightOption
    case rightControl
    case rightShift
    case rightCommand
    case leftControl

    var id: String { rawValue }

    var keyCode: CGKeyCode {
        switch self {
        case .fn: 0x3F
        case .f5: 0x60
        case .rightOption: 0x3D
        case .rightControl: 0x3E
        case .rightShift: 0x3C
        case .rightCommand: 0x36
        case .leftControl: 0x3B
        }
    }

    static func from(keyCode: CGKeyCode) -> MainHotkey {
        allCases.first { $0.keyCode == keyCode } ?? .fn
    }

    var label: String {
        switch self {
        case .fn: "Fn / klawisz kuli ziemskiej (zalecane — jak Wispr Flow i Dyktowanie Apple)"
        case .f5: "F5 — stuknij dwukrotnie, aby mówić bez trzymania"
        case .rightOption: "Prawy ⌥ — u Ciebie odpalał się samoistnie"
        case .rightControl: "Prawy ⌃ — może nie istnieć na Twojej klawiaturze"
        case .rightShift: "Prawy ⇧"
        case .rightCommand: "Prawy ⌘ — koliduje z ⌘+Enter w wielu aplikacjach"
        case .leftControl: "Lewy ⌃ — koliduje z Ctrl+A/E/K (nawigacja w polu tekstowym)"
        }
    }
}

/// Silnik rozpoznawania mowy dla polskiego (angielski zawsze zostaje na Apple —
/// docs/plans/whisper-local-engine-pl.md, "nie ma dziś żadnego znanego problemu
/// z tą ścieżką, nie dotykać"). Nazwa celowo INNA niż protokół `SpeechEngine`
/// z `Core/SpeechEngine.swift`, żeby ich nie mylić.
enum SpeechEngineChoice: String, CaseIterable, Identifiable {
    /// Tryb „Flow”: OpenAI gpt-transcribe + wygładzanie Claude'em, lokalny
    /// whisper jako zabezpieczenie. Domyślny, gdy jest klucz OpenAI.
    case cloud
    case localFlow
    /// Domyślny od 2026-08-10 — lokalnie, offline, zero zależności od serwera
    /// Apple (patrz nagłówek pliku VoiceFlowApp.swift o awarii, która to wymusiła).
    case whisper
    case apple
    /// Własny serwer (`server/`), drugi Mac w LAN albo płatne API — patrz
    /// `RemoteWhisperEngine`. Adres w `SettingsKeys.transcriptionServerURL`.
    case server

    var id: String { rawValue }

    var label: String {
        switch self {
        case .localFlow: "Flow na Macu · Whisper"
        case .cloud: "Flow w chmurze · OpenAI"
        case .whisper: "whisper.cpp (offline, na urządzeniu)"
        case .apple: "Apple (serwer Apple, wymaga sieci)"
        case .server: "Własny serwer transkrypcji (adres niżej)"
        }
    }

    /// New installations use on-device dictation regardless of stored API keys.
    static func current(_ defaults: UserDefaults = .standard) -> SpeechEngineChoice {
        if let stored = defaults.string(forKey: SettingsKeys.speechEngine).flatMap(SpeechEngineChoice.init(rawValue:)) {
            return stored
        }
        return .localFlow
    }
}

/// Trzyma ustawienia widoczne dla użytkownika, czytane/zapisywane bezpośrednio
/// do UserDefaults — bez tego pośredniego kroku zmiana w formularzu i realne
/// zachowanie `AudioDucker`/`DiscordMuteToggle` mogłyby się rozjechać.
final class SettingsModel: ObservableObject {
    @Published var duckingEnabled: Bool {
        didSet { defaults.set(duckingEnabled, forKey: SettingsKeys.duckingEnabled) }
    }
    /// 0...1 — jak GŁOŚNO zostaje audio w tle (0.2 = przyciszone do 20%).
    @Published var duckVolume: Double {
        didSet { defaults.set(duckVolume, forKey: SettingsKeys.duckVolume) }
    }
    @Published var discordHotkey: RecordedHotkey? {
        didSet {
            if let discordHotkey {
                defaults.set(Int(discordHotkey.keyCode), forKey: SettingsKeys.discordKeyCode)
                defaults.set(Int(discordHotkey.flags.rawValue), forKey: SettingsKeys.discordModifierFlags)
            } else {
                defaults.removeObject(forKey: SettingsKeys.discordKeyCode)
                defaults.removeObject(forKey: SettingsKeys.discordModifierFlags)
            }
        }
    }
    @Published var livePreview: Bool {
        didSet { defaults.set(livePreview, forKey: SettingsKeys.livePreview) }
    }
    @Published var ambientEnabled: Bool {
        didSet { defaults.set(ambientEnabled, forKey: SettingsKeys.ambientEnabled) }
    }

    @Published var insertionMode: InsertionMode {
        didSet { defaults.set(insertionMode.rawValue, forKey: SettingsKeys.insertionMode) }
    }
    @Published var language: DictationLanguage {
        didSet { defaults.set(language.rawValue, forKey: SettingsKeys.language) }
    }
    /// Zmiana wymaga restartu — silnik tworzy się raz, przy starcie
    /// (`VoiceFlowApp.setupSessionController`), tak samo jak `language` wyżej.
    @Published var whisperModel: WhisperModelChoice {
        didSet { defaults.set(whisperModel.rawValue, forKey: SettingsKeys.whisperModel) }
    }

    @Published var speechEngine: SpeechEngineChoice {
        didSet { defaults.set(speechEngine.rawValue, forKey: SettingsKeys.speechEngine) }
    }
    /// Zmiana działa NATYCHMIAST, bez restartu — `HotkeyMonitor.keyCode` czyta
    /// się na żywo (patrz komentarz w Hotkey/HotkeyMonitor.swift). AppDelegate
    /// nasłuchuje tej zmiany i podmienia `keyCode` na żywym monitorze.
    @Published var mainHotkey: MainHotkey {
        didSet { defaults.set(Int(mainHotkey.keyCode), forKey: SettingsKeys.mainHotkeyKeyCode) }
    }
    /// Domyślnie WYŁĄCZONE — wymaga zainstalowanego BlackHole (§Core/
    /// InputDeviceSwitcher) i ustawienia Discorda na "Domyślne" urządzenie
    /// wejściowe. Nie zgadujemy, że to zrobione — użytkownik włącza jawnie.
    @Published var micIsolationEnabled: Bool {
        didSet { defaults.set(micIsolationEnabled, forKey: SettingsKeys.micIsolationEnabled) }
    }
    /// Nazwy własne, które ASR często myli (§Zadanie 1 audytu — `model
    /// .vocabulary` z config.yaml Linuksa). whisper.cpp dostaje je od razu
    /// (`WhisperSpeechEngine` czyta UserDefaults na żywo przy każdym oknie),
    /// Apple-engine dopiero po restarcie (`Formatter` budowany raz przy
    /// starcie, patrz `VoiceFlowApp.setupSessionController`).
    @Published var customVocabulary: [String] {
        didSet { defaults.set(customVocabulary, forKey: SettingsKeys.customVocabulary) }
    }
    /// Discord Rich Presence (§Zadanie 3 audytu — `presence.enabled` z
    /// config.yaml Linuksa). Działa na żywo, bez restartu — `DiscordPresence`
    /// czyta UserDefaults przy każdym `start()`/`stop()`.
    @Published var discordPresenceEnabled: Bool {
        didSet { defaults.set(discordPresenceEnabled, forKey: SettingsKeys.discordPresenceEnabled) }
    }
    @Published var discordPresenceClientID: String {
        didSet { defaults.set(discordPresenceClientID, forKey: SettingsKeys.discordPresenceClientID) }
    }
    /// Adres serwera konta — pełny URL (`https://…` albo `wss://…`) lub sam
    /// host. Pusty = domyślny serwer (`SettingsView.defaultAccountHost`).
    @Published var accountHost: String {
        didSet { defaults.set(accountHost, forKey: SettingsKeys.accountHost) }
    }
    @Published var accountEmail: String? {
        didSet {
            if let accountEmail { defaults.set(accountEmail, forKey: SettingsKeys.accountEmail) }
            else { defaults.removeObject(forKey: SettingsKeys.accountEmail) }
        }
    }
    @Published var labEnabled: Bool {
        didSet { defaults.set(labEnabled, forKey: SettingsKeys.labEnabled) }
    }
    @Published var transcriptionServerURL: String {
        didSet { defaults.set(transcriptionServerURL, forKey: SettingsKeys.transcriptionServerURL) }
    }
    @Published var engineShareEnabled: Bool {
        didSet { defaults.set(engineShareEnabled, forKey: SettingsKeys.engineShareEnabled) }
    }
    @Published var launchAtLogin: Bool {
        didSet {
            defaults.set(launchAtLogin, forKey: LaunchAtLogin.preferenceKey)
            LaunchAtLogin.apply(preference: launchAtLogin)
        }
    }
    /// Minuty bezczynności, po których whisper zwalnia model (0 = nigdy).
    @Published var modelIdleUnloadMinutes: Int {
        didSet { defaults.set(modelIdleUnloadMinutes, forKey: SettingsKeys.modelIdleUnloadMinutes) }
    }

    private let defaults: UserDefaults
    private var remoteVocabularyObserver: NSObjectProtocol?

    /// Po zdalnej zmianie słownika (`AccountSync.pull`) lista w Ustawieniach
    /// ma pokazać to, co przyszło z konta, a nie starą kopię.
    func reloadVocabularyFromDefaults() {
        let words = defaults.stringArray(forKey: SettingsKeys.customVocabulary) ?? []
        if words != customVocabulary { customVocabulary = words }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if defaults.object(forKey: SettingsKeys.mainHotkeyKeyCode) != nil {
            self.mainHotkey = MainHotkey.from(keyCode: CGKeyCode(defaults.integer(forKey: SettingsKeys.mainHotkeyKeyCode)))
        } else {
            // TRZECIA zmiana domyślnego (2026-08-09): ⌘ kolidował z ⌘+Enter,
            // ⌥ odpalał się samoistnie ~10x/9s, prawy ⌃ nie istnieje na
            // klawiaturze Wojtka. Fn zmierzone sondą (keyCode=63/0x3F,
            // bit=0x800000) — ten sam wybór co Wispr Flow i Dyktowanie Apple.
            self.mainHotkey = .fn
            defaults.set(Int(MainHotkey.fn.keyCode), forKey: SettingsKeys.mainHotkeyKeyCode)
        }
        self.micIsolationEnabled = defaults.bool(forKey: SettingsKeys.micIsolationEnabled)
        self.duckingEnabled = defaults.object(forKey: SettingsKeys.duckingEnabled) == nil
            ? true : defaults.bool(forKey: SettingsKeys.duckingEnabled)
        let storedDuck = defaults.object(forKey: SettingsKeys.duckVolume) as? Double
        self.duckVolume = (storedDuck.map { $0 > 0 && $0 < 1 } ?? false) ? storedDuck! : 0.2
        if defaults.object(forKey: SettingsKeys.discordKeyCode) != nil {
            let keyCode = CGKeyCode(defaults.integer(forKey: SettingsKeys.discordKeyCode))
            let flags = CGEventFlags(rawValue: UInt64(defaults.integer(forKey: SettingsKeys.discordModifierFlags)))
            self.discordHotkey = RecordedHotkey(keyCode: keyCode, flags: flags)
        } else {
            // NIE ustawiamy nic domyślnie. Wcześniej wpisywaliśmy tu stockowe
            // ⌘⇧M — przez co aplikacja wysyłała je przy każdym dyktowaniu,
            // nawet po ręcznym skasowaniu ustawienia (init nadpisywał je z
            // powrotem przy starcie). Efekt: Discord wyciszał się bez zgody
            // użytkownika i nie zawsze odciszał. Skrót wyłącznie jawnie
            // nagrany przez użytkownika.
            self.discordHotkey = nil
        }
        self.ambientEnabled = defaults.bool(forKey: SettingsKeys.ambientEnabled)
        self.livePreview = defaults.object(forKey: SettingsKeys.livePreview) == nil
            ? true
            : defaults.bool(forKey: SettingsKeys.livePreview)
        self.insertionMode = defaults.string(forKey: SettingsKeys.insertionMode)
            .flatMap(InsertionMode.init(rawValue:)) ?? .liveTyping
        self.language = defaults.string(forKey: SettingsKeys.language)
            .flatMap(DictationLanguage.init(rawValue:)) ?? .automatic
        self.whisperModel = WhisperModelChoice.current(defaults)
        self.speechEngine = SpeechEngineChoice.current(defaults)
        self.customVocabulary = defaults.stringArray(forKey: SettingsKeys.customVocabulary) ?? []
        self.discordPresenceEnabled = defaults.bool(forKey: SettingsKeys.discordPresenceEnabled)
        self.discordPresenceClientID = defaults.string(forKey: SettingsKeys.discordPresenceClientID) ?? ""
        self.accountHost = defaults.string(forKey: SettingsKeys.accountHost) ?? ""
        self.accountEmail = defaults.string(forKey: SettingsKeys.accountEmail)
        self.labEnabled = defaults.bool(forKey: SettingsKeys.labEnabled)
        self.transcriptionServerURL = defaults.string(forKey: SettingsKeys.transcriptionServerURL) ?? ""
        self.engineShareEnabled = defaults.bool(forKey: SettingsKeys.engineShareEnabled)
        self.launchAtLogin = LaunchAtLogin.preference(in: defaults)
        self.modelIdleUnloadMinutes = defaults.object(forKey: SettingsKeys.modelIdleUnloadMinutes) == nil
            ? WhisperSpeechEngine.defaultIdleUnloadMinutes
            : defaults.integer(forKey: SettingsKeys.modelIdleUnloadMinutes)
        remoteVocabularyObserver = NotificationCenter.default.addObserver(
            forName: AccountSync.vocabularyDidChangeRemotely, object: nil, queue: .main
        ) { [weak self] _ in self?.reloadVocabularyFromDefaults() }
    }
}

/// Kategorie ustawień — jedna lista po lewej zamiast jednego długiego zwoju.
enum SettingsCategory: String, CaseIterable, Identifiable, Hashable {
    case dictation, flow, insertion, audio, vocabulary, room, account, advanced

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dictation: "Dyktowanie"
        case .flow: "Flow i asystent"
        case .insertion: "Wstawianie tekstu"
        case .audio: "Dźwięk"
        case .vocabulary: "Słownik"
        case .room: "Wspólny pokój"
        case .account: "Konto"
        case .advanced: "Zaawansowane"
        }
    }

    var subtitle: String {
        switch self {
        case .dictation: "Skrót, silnik rozpoznawania, model i język."
        case .flow: "Transkrypcja w chmurze, wygładzanie, mikrofon, asystent głosowy i klucze API."
        case .insertion: "Jak podyktowany tekst trafia do aktywnego okna."
        case .audio: "Przyciszanie tła, izolacja mikrofonu i Discord."
        case .vocabulary: "Nazwy własne, których silnik ma nie przekręcać."
        case .room: "Wspólna sesja dyktowania z innym komputerem."
        case .account: "Historia i słownik wspólne dla Maca i telefonu."
        case .advanced: "Silnik, pamięć, izolacja mikrofonu i Laboratorium."
        }
    }

    var icon: String {
        switch self {
        case .dictation: "mic"
        case .flow: "sparkles"
        case .insertion: "text.cursor"
        case .audio: "speaker.wave.2"
        case .vocabulary: "character.book.closed"
        case .room: "person.2"
        case .account: "person.crop.circle"
        case .advanced: "slider.horizontal.3"
        }
    }
}

/// Ustawienia w tym samym języku wizualnym co reszta okna: karty `vfCard`,
/// wersalikowe etykiety sekcji, kontrolki na ciemnej powierzchni. Wcześniej był
/// tu systemowy `Form(.grouped)` — jedyny ekran aplikacji wyglądający jak
/// panel z innego programu.
///
/// Widok żyje w dwóch miejscach naraz: jako osobne okno (`VoiceFlowApp
/// .showSettings`) i jako strona okna głównego. `embedded` rozstrzyga różnicę —
/// osadzony nie narzuca rozmiaru, nie rysuje tła i zamiast bocznej kolumny
/// pokazuje poziomy pasek kategorii, bo boczne menu ma już okno główne.
struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    var embedded: Bool = false

    // Logowanie kontem — ta sama para (email+hasło) co w apce na telefonie;
    // zwrócony stały token konta ląduje w Keychainie.
    @State private var accountEmail = ""
    @State private var accountPassword = ""
    @State private var accountStatus: String?
    @State private var isLoggingIn = false
    /// Serwer kont Programo — domyślny dom logowania. Własny serwer
    /// (`relay/README.md`, jeden kontener) wpisuje się w Zaawansowanych.
    static let defaultAccountHost = "https://voiceflow-relay.159.195.206.7.sslip.io"
    @State private var category: SettingsCategory = .dictation
    @State private var transcriptionServerKey = KeychainPairingTokenStore.transcriptionServerKey.loadToken() ?? ""

    var body: some View {
        if embedded {
            VStack(alignment: .leading, spacing: VF.Space.x24) {
                categoryChips
                sections
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(spacing: 0) {
                categorySidebar
                Divider().overlay(VF.Color.border)
                ScrollView {
                    VStack(alignment: .leading, spacing: VF.Space.x24) {
                        VFPageHeader(title: category.title, subtitle: category.subtitle)
                        sections
                    }
                    .padding(VF.Space.x24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(VF.Color.background)
            }
            .frame(width: 860, height: 640)
            .background(VF.Color.background)
        }
    }

    @ViewBuilder
    private var sections: some View {
        switch category {
        case .dictation: dictationSections
        case .flow: FlowSettingsSections(model: model)
        case .insertion: insertionSections
        case .audio: audioSections
        case .vocabulary: vocabularySections
        case .room: RoomSettingsSection()
        case .account: accountSections
        case .advanced: advancedSections
        }
    }

    /// Lewa kolumna z kategoriami. Powód podziału: wcześniej wszystkie sekcje
    /// leżały jedna pod drugą w oknie wysokim na 900 punktów — żeby zmienić
    /// model, trzeba było przewinąć obok Discorda, izolacji mikrofonu i
    /// słownika. Kształt pozycji taki sam jak w bocznym menu okna głównego.
    private var categorySidebar: some View {
        VStack(alignment: .leading, spacing: VF.Space.x4) {
            Text("ustawienia")
                .font(VF.Font.display(15))
                .foregroundStyle(VF.Color.text)
                .padding(.horizontal, VF.Space.x12)
                .padding(.bottom, VF.Space.x16)

            ForEach(SettingsCategory.allCases.filter { ![.room, .account, .advanced].contains($0) || model.labEnabled }) { item in
                Button {
                    category = item
                } label: {
                    HStack(spacing: VF.Space.x12) {
                        Image(systemName: item.icon)
                            .frame(width: 16)
                        Text(item.title)
                            .font(VF.Font.body(13))
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, VF.Space.x12)
                    .padding(.vertical, VF.Space.x8)
                    .foregroundStyle(category == item ? VF.Color.text : VF.Color.muted)
                    .background(
                        RoundedRectangle(cornerRadius: VF.Radius.control, style: .continuous)
                            .fill(category == item ? VF.Color.surfaceRaised : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, VF.Space.x20)
        .frame(width: 220, alignment: .topLeading)
        .background(VF.Color.surface)
    }

    /// Wersja pozioma na potrzeby strony w oknie głównym — druga kolumna z
    /// kategoriami obok istniejącego menu bocznego byłaby jedną nawigacją za dużo.
    private var categoryChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: VF.Space.x8) {
                ForEach(SettingsCategory.allCases.filter { ![.room, .account, .advanced].contains($0) || model.labEnabled }) { item in
                    Button {
                        category = item
                    } label: {
                        HStack(spacing: VF.Space.x8) {
                            Image(systemName: item.icon)
                            Text(item.title)
                                .font(VF.Font.body(12))
                        }
                        .padding(.horizontal, VF.Space.x12)
                        .padding(.vertical, VF.Space.x8)
                        .foregroundStyle(category == item ? VF.Color.background : VF.Color.muted)
                        .background(
                            RoundedRectangle(cornerRadius: VF.Radius.control, style: .continuous)
                                .fill(category == item ? VF.Color.text : VF.Color.surfaceRaised)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: VF.Radius.control, style: .continuous)
                                .strokeBorder(category == item ? Color.clear : VF.Color.border, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.bottom, 2)
        }
    }

    // MARK: - Dyktowanie

    @ViewBuilder
    private var dictationSections: some View {
        VFSection(title: "Skrót", subtitle: "Przytrzymaj wybrany klawisz i mów. Dwukrotne stuknięcie F5 włącza nagrywanie bez trzymania.") {
            VFChoiceList(
                options: MainHotkey.allCases.map { (value: $0, label: $0.label) },
                selection: $model.mainHotkey
            )
            if model.mainHotkey == .f5 {
                VFHint("Jeśli klawisz mikrofonu uruchamia Dyktowanie Apple, użyj Fn + F5 albo włącz standardowe klawisze funkcyjne w ustawieniach macOS.")
            }
            VFHint("Zmiana działa od razu, bez restartu aplikacji. Prawy ⌘ bywa tym samym klawiszem, którego prawa ręka używa do ⌘+Enter (np. wysyłka wiadomości w czatach) — stąd zalecany Fn.")
        }

        VFSection(title: "Podgląd na żywo") {
            VFSettingToggle(
                title: "Transkrypcja na żywo",
                subtitle: "Pokazuj rozpoznawane słowa w trakcie mówienia.",
                isOn: $model.livePreview
            )
            VFHint("W trybie Flow słowa pojawiają się w kapsule. Gotowy tekst jest wklejany po zakończeniu nagrania.")
        }

        VFSection(title: "Model whisper.cpp") {
            VFChoiceList(
                options: WhisperModelChoice.allCases.map { (value: $0, label: $0.displayName) },
                selection: $model.whisperModel
            )
            VFHint("Liczenie idzie na GPU (Metal). large-v3-turbo jest najdokładniejszy i z wiązką 1 domyka się w ułamku sekundy; base jest najlżejszy w pamięci. Pierwsze użycie pobiera model. Zmiana działa od następnej wypowiedzi.")
        }

        VFSection(title: "Język dyktowania") {
            VFChoiceList(
                options: DictationLanguage.allCases.map { (value: $0, label: $0.label) },
                selection: $model.language
            )
            VFHint("„Automatycznie” to polski z angielskimi wtrąceniami: chmura dostaje oba języki, a lokalny whisper liczy po polsku (zgadywanie języka dawało rosyjski na zaszumionym nagraniu). Zmiana działa od następnej wypowiedzi.")
        }
    }

    // MARK: - Wstawianie tekstu

    @ViewBuilder
    private var insertionSections: some View {
        VFSection(title: "Tryb wstawiania") {
            VFChoiceList(
                options: InsertionMode.allCases.map { (value: $0, label: $0.label) },
                selection: $model.insertionMode
            )
            VFHint(insertionModeHint)
        }
    }

    // MARK: - Dźwięk

    @ViewBuilder
    private var audioSections: some View {
        VFSection(title: "Przyciszanie audio w trakcie mówienia") {
            VFSettingToggle(
                title: "Przyciszaj muzykę i inne dźwięki systemowe",
                isOn: $model.duckingEnabled
            )
            if model.duckingEnabled {
                VStack(alignment: .leading, spacing: VF.Space.x8) {
                    HStack {
                        Text("Poziom przyciszenia")
                            .font(VF.Font.body(13))
                            .foregroundStyle(VF.Color.text)
                        Spacer()
                        Text("\(Int((1 - model.duckVolume) * 100))%")
                            .font(VF.Font.body(13).monospacedDigit())
                            .foregroundStyle(VF.Color.muted)
                    }
                    Slider(value: $model.duckVolume, in: 0.05...0.6)
                        .tint(VF.Color.text)
                }
                VFHint("Głośność wraca do poprzedniej wartości chwilę po zakończeniu dyktowania — nie migocze między krótkimi przerwami w mówieniu.")
            }
        }

    }

    // MARK: - Słownik

    @ViewBuilder
    private var vocabularySections: some View {
        VFSection(title: "Słowa własne") {
            VocabularyEditor(words: $model.customVocabulary)
            VFHint("Nazwy własne, które silnik rozpoznawania mowy często myli (np. „Programo”, „Estalo”). Dla whisper.cpp trafiają wprost do promptu dekodera — działa od razu, bez restartu. Dla silnika Apple działają jak wbudowany słownik (poprawka wielkości liter) — wymaga restartu VoiceFlow.")
        }
    }

    // MARK: - Konto

    @ViewBuilder
    private var accountSections: some View {
        if let email = model.accountEmail, !email.isEmpty {
            VFSection(title: "Zalogowano", subtitle: email) {
                HStack(spacing: VF.Space.x12) {
                    Button("Wyloguj") { logOut() }
                        .buttonStyle(VFButtonStyle(prominent: false))
                    if let accountStatus {
                        Text(accountStatus)
                            .font(VF.Font.body(11))
                            .foregroundStyle(VF.Color.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                VFHint("Każde dyktowanie trafia do historii konta, a słownik jest wspólny dla wszystkich urządzeń na tym koncie. Nagranie i tekst w trakcie dyktowania nigdy nie opuszczają tego Maca — synchronizuje się wyłącznie gotowa historia.")
            }
        } else {
            VFSection(title: "Konto", subtitle: "Ten sam e-mail i hasło co w aplikacji na telefonie.") {
                VFTextField(placeholder: "E-mail", text: $accountEmail)
                VFTextField(placeholder: "Hasło", text: $accountPassword, secure: true)
                HStack(spacing: VF.Space.x12) {
                    Button(isLoggingIn ? "Loguję…" : "Zaloguj") { logInWithAccount() }
                        .buttonStyle(VFButtonStyle(prominent: true))
                        .disabled(isLoggingIn || accountEmail.isEmpty || accountPassword.isEmpty)
                    if let accountStatus {
                        Text(accountStatus)
                            .font(VF.Font.body(11))
                            .foregroundStyle(VF.Color.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                VFHint("Konto jest opcjonalne. Bez niego VoiceFlow działa w całości lokalnie; z nim historia i słownik są wspólne dla Maca i telefonu. Konta zakłada administrator serwera — własny serwer stawia się jednym kontenerem (relay/README.md).")
            }
        }
    }

    // MARK: - Zaawansowane

    @ViewBuilder
    private var advancedSections: some View {
        VFSection(title: "Uruchamianie") {
            VFSettingToggle(
                title: "Uruchamiaj przy logowaniu",
                subtitle: "Bez tego po restarcie Maca skrót nic nie robi, dopóki nie otworzysz VoiceFlow ręcznie.",
                isOn: $model.launchAtLogin
            )
            if model.launchAtLogin && LaunchAtLogin.needsApproval {
                VFHint("macOS czeka na zgodę: Ustawienia systemowe → Ogólne → Rzeczy otwierane podczas logowania → włącz VoiceFlow.")
            }
        }

        VFSection(title: "Silnik rozpoznawania", subtitle: "Dotyczy wyłącznie polskiego.") {
            VFChoiceList(
                options: SpeechEngineChoice.allCases.map { (value: $0, label: $0.label) },
                selection: $model.speechEngine
            )
            VFHint("Angielski zawsze idzie przez Apple. Zmiana wymaga restartu VoiceFlow. whisper.cpp działa w pełni lokalnie i offline — zalecane po awarii serwera Apple 2026-08-10.")
        }

        VFSection(title: "Serwer transkrypcji", subtitle: "Gdy silnik wyżej to „Własny serwer”.") {
            VFTextField(placeholder: "http://192.168.1.10:8090 albo https://api.openai.com/v1", text: $model.transcriptionServerURL)
            VFTextField(placeholder: "Klucz API (opcjonalnie, trzymany w Keychainie)", text: $transcriptionServerKey, secure: true)
                .onChange(of: transcriptionServerKey) { _, value in
                    if value.isEmpty { KeychainPairingTokenStore.transcriptionServerKey.clearToken() }
                    else { KeychainPairingTokenStore.transcriptionServerKey.saveToken(value) }
                }
            VFHint("Kontrakt zgodny z OpenAI (POST /v1/audio/transcriptions). Własny serwer stawia się jednym `docker compose up` z katalogu server/ w repo; działa też drugi Mac z włączonym udostępnianiem niżej. Gdy serwer nie odpowie, wypowiedź jest liczona lokalnie — nic nie ginie.")
        }

        VFSection(title: "Udostępnianie silnika", subtitle: "Ten Mac liczy dla telefonu i innych komputerów w sieci lokalnej.") {
            VFSettingToggle(title: "Udostępnij silnik w sieci lokalnej (port \(TranscriptionWire.defaultPort))", isOn: $model.engineShareEnabled)
            VFHint("iPhone z VoiceFlow w tej samej sieci Wi-Fi zobaczy ten Mac na liście w Ustawieniach i będzie liczył na jego GPU zamiast na własnej baterii. Nagranie przychodzi po sieci lokalnej, wraca tekst, nic nie jest zapisywane.")
        }

        VFSection(title: "Pamięć", subtitle: "Model whisper zajmuje od 0,4 do 1 GB, gdy jest załadowany.") {
            VFChoiceList(
                options: [
                    (value: 0, label: "Trzymaj model w pamięci cały czas — zero opóźnienia, najwięcej RAM"),
                    (value: 10, label: "Zwolnij po 10 minutach bez dyktowania (zalecane)"),
                    (value: 30, label: "Zwolnij po 30 minutach"),
                    (value: 2, label: "Zwolnij po 2 minutach — najmniej RAM"),
                ],
                selection: $model.modelIdleUnloadMinutes
            )
            VFHint("Po zwolnieniu następne wciśnięcie skrótu ładuje model w tle, gdy już mówisz — słowa nie giną, tylko wynik pojawia się o czas ładowania później (small: ułamek sekundy, large-v3-turbo: kilka sekund).")
        }

        VFSection(title: "Serwer konta") {
            VFTextField(placeholder: Self.defaultAccountHost, text: $model.accountHost)
            VFHint("Puste = serwer Programo. Własny: adres relaya z relay/README.md. Zmiana wymaga ponownego zalogowania.")
        }

        VFSection(title: "Laboratorium", subtitle: "Funkcje dla kilku osób, nie dla wszystkich.") {
            VFSettingToggle(title: "Pokaż funkcje eksperymentalne", isOn: $model.labEnabled)
            VFHint("Izolacja mikrofonu przez BlackHole, skrót i status Discorda oraz sterowanie terminalami głosem. Działają, ale wymagają dodatkowej konfiguracji i nie są częścią zwykłego dyktowania.")
        }

        if model.labEnabled {
            labSections
        }
    }

    @ViewBuilder
    private var labSections: some View {
        VFSection(title: "Tryb nasłuchu", subtitle: "Sterowanie terminalami samym głosem, bez dotykania klawiatury.") {
            VFSettingToggle(
                title: "Nasłuchuj komend głosowych",
                subtitle: "Powiedz „halo lampa”, podyktuj prompt, powiedz „koniec”.",
                isOn: $model.ambientEnabled
            )
            VFHint("Mikrofon chodzi wtedy CIĄGLE, a whisper rozpoznaje mowę w tle (model small, na GPU). Okna terminali mają NAZWY KODOWE: lampa, zebra, kokos, radio, mewa, hotel, wagon, sosna — liczone od lewego górnego rogu ekranu. Dyktowanie skrótem ma pierwszeństwo — na jego czas nasłuch milczy.")
        }

        VFSection(title: "Izolacja mikrofonu", subtitle: "Discord i inne czaty.") {
            VFSettingToggle(
                title: "Podczas dyktowania nikt na czacie mnie nie słyszy",
                isOn: $model.micIsolationEnabled
            )
            VFHint("Na czas dyktowania podmienia systemowe domyślne wejście audio na ciche (BlackHole) i przywraca po. Dwa warunki: BlackHole musi być zainstalowany i Discord musi mieć Urządzenie wejściowe ustawione na „Domyślne” w Ustawienia → Głos i wideo — nie na nazwaną kartę na sztywno. Sprawdź to raz ręcznie w Discordzie, zanim włączysz.")
        }

        VFSection(title: "Discord — skrót „Wycisz”", subtitle: "Starsza alternatywa dla izolacji mikrofonu.") {
            DiscordHotkeyRecorder(hotkey: $model.discordHotkey)
            VFHint("Symuluje przycisk „Wycisz” w Discordzie. Mniej niezawodne niż izolacja mikrofonu wyżej (Discord czasem gubi jedno z dwóch identycznych naciśnięć). Jeśli włączyłeś izolację mikrofonu, ten skrót jest zbędny — możesz zostawić puste.")
        }

        VFSection(title: "Discord — status dyktowania", subtitle: "Rich Presence.") {
            VFSettingToggle(
                title: "Pokazuj w Discordzie, że właśnie dyktuję",
                isOn: $model.discordPresenceEnabled
            )
            if model.discordPresenceEnabled {
                VFTextField(placeholder: "Client ID aplikacji Discorda", text: $model.discordPresenceClientID)
            }
            VFHint("Wymaga własnej aplikacji założonej na discord.com/developers/applications — to samo pole co „presence.client_id” w konfiguracji Linuksa. Jeśli Discord nie jest uruchomiony albo client ID jest puste, funkcja po prostu nic nie robi.")
        }
    }

    /// `POST /login` → stały token konta → Keychain. Ta sama semantyka co
    /// logowanie w apce iOS.
    private func logInWithAccount() {
        isLoggingIn = true
        accountStatus = nil
        let host = model.accountHost.isEmpty ? Self.defaultAccountHost : model.accountHost
        let email = accountEmail.trimmingCharacters(in: .whitespaces)
        let password = accountPassword
        Task { @MainActor in
            defer { isLoggingIn = false }
            do {
                let token = try await AccountAPI.logIn(host: host, email: email, password: password)
                KeychainPairingTokenStore().saveToken(token)
                model.accountEmail = email
                accountPassword = ""
                accountStatus = nil
                await AccountSync().pull()
                model.reloadVocabularyFromDefaults()
                DebugLog.write("Account", "zalogowano kontem \(email) — token konta w Keychainie")
            } catch {
                accountStatus = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    private func logOut() {
        KeychainPairingTokenStore().clearToken()
        model.accountEmail = nil
        accountStatus = nil
        DebugLog.write("Account", "wylogowano — token usunięty z Keychaina")
    }

    private var insertionModeHint: String {
        switch model.insertionMode {
        case .liveTyping:
            "Tekst leci pod kursorem w trakcie mówienia. Aplikacje na Electronie (Slack, Discord, Notion, Claude Desktop) i IDE zawsze dostają bezpieczny tryb poniżej, niezależnie od tego ustawienia."
        case .showThenInsert:
            "Tekst widać w pillu, wstawiany jest dopiero po zakończeniu dyktowania — przez schowek, najbardziej niezawodna droga, ale bez podglądu na żywo w polu."
        }
    }
}

// MARK: - Kontrolki ustawień w języku VF

/// Wybór jednej opcji z listy — zamiennik `Picker(.radioGroup)`, który na tle
/// palety VoiceFlow wyglądał jak wklejony z Ustawień systemowych. Wiersz ma ten
/// sam kształt co pozycja bocznego menu: zaznaczony dostaje jaśniejsze tło.
struct VFChoiceList<Value: Hashable>: View {
    let options: [(value: Value, label: String)]
    @Binding var selection: Value

    var body: some View {
        VStack(spacing: VF.Space.x4) {
            ForEach(options.indices, id: \.self) { index in
                let option = options[index]
                let isSelected = option.value == selection
                Button {
                    selection = option.value
                } label: {
                    HStack(alignment: .top, spacing: VF.Space.x12) {
                        Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(isSelected ? VF.Color.text : VF.Color.faint)
                        Text(option.label)
                            .font(VF.Font.body(13))
                            .foregroundStyle(isSelected ? VF.Color.text : VF.Color.muted)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, VF.Space.x12)
                    .padding(.vertical, VF.Space.x8)
                    .background(
                        RoundedRectangle(cornerRadius: VF.Radius.control, style: .continuous)
                            .fill(isSelected ? VF.Color.surfaceRaised : Color.clear)
                    )
                    // Bez tego kliknięcie między liniami opisu nie trafia w przycisk.
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Przełącznik z opisem — układ `VFRow`, żeby wiersze ustawień i wiersze
/// statystyk trzymały tę samą siatkę.
struct VFSettingToggle: View {
    let title: String
    var subtitle: String?
    @Binding var isOn: Bool

    var body: some View {
        VFRow(title: title, subtitle: subtitle) {
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(VFSwitchStyle())
        }
    }
}

/// Przełącznik rysowany od zera. Systemowy `Toggle(.switch)` maluje się
/// akcentem systemu (u Wojtka niebieskim) i na macOS nie słucha `.tint` — a
/// jedynym kolorem w tym interfejsie jest czerwień nagrywania.
struct VFSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                Capsule()
                    .fill(configuration.isOn ? VF.Color.text : VF.Color.surfaceRaised)
                    .overlay(Capsule().strokeBorder(VF.Color.border, lineWidth: 1))
                Circle()
                    .fill(configuration.isOn ? VF.Color.background : VF.Color.muted)
                    .frame(width: 16, height: 16)
                    .padding(3)
            }
            .frame(width: 40, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(VF.Motion.quick, value: configuration.isOn)
    }
}

/// Objaśnienie pod kontrolką: te same 11 punktów i ten sam przygaszony odcień
/// co podpisy w kartach statystyk.
struct VFHint: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(VF.Font.body(11))
            .foregroundStyle(VF.Color.faint)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Pole tekstowe na ciemnej powierzchni — `.roundedBorder` rysuje jasną ramkę
/// systemową, która w tej palecie świeci jak dziura w karcie.
struct VFTextField: View {
    let placeholder: String
    @Binding var text: String
    var secure: Bool = false

    var body: some View {
        Group {
            if secure {
                SecureField(placeholder, text: $text)
            } else {
                TextField(placeholder, text: $text)
            }
        }
        .textFieldStyle(.plain)
        .font(VF.Font.body(13))
        .foregroundStyle(VF.Color.text)
        .padding(.horizontal, VF.Space.x12)
        .padding(.vertical, VF.Space.x8)
        .background(
            RoundedRectangle(cornerRadius: VF.Radius.control, style: .continuous)
                .fill(VF.Color.surfaceRaised)
        )
        .overlay(
            RoundedRectangle(cornerRadius: VF.Radius.control, style: .continuous)
                .strokeBorder(VF.Color.border, lineWidth: 1)
        )
    }
}

/// Skrót klawiszowy zarejestrowany przez `DiscordHotkeyRecorder` — trzyma dość
/// informacji, żeby `DiscordMuteToggle` (Core/) mógł go odtworzyć przez CGEvent.
struct RecordedHotkey: Equatable {
    let keyCode: CGKeyCode
    let flags: CGEventFlags

    var displayString: String {
        var parts: [String] = []
        if flags.contains(.maskControl) { parts.append("⌃") }
        if flags.contains(.maskAlternate) { parts.append("⌥") }
        if flags.contains(.maskShift) { parts.append("⇧") }
        if flags.contains(.maskCommand) { parts.append("⌘") }
        parts.append(Self.keyName(for: keyCode))
        return parts.joined()
    }

    static func from(event: NSEvent) -> RecordedHotkey {
        var flags: CGEventFlags = []
        if event.modifierFlags.contains(.command) { flags.insert(.maskCommand) }
        if event.modifierFlags.contains(.shift) { flags.insert(.maskShift) }
        if event.modifierFlags.contains(.option) { flags.insert(.maskAlternate) }
        if event.modifierFlags.contains(.control) { flags.insert(.maskControl) }
        return RecordedHotkey(keyCode: CGKeyCode(event.keyCode), flags: flags)
    }

    /// Mapowanie zdecydowanej większości klawiszy alfanumerycznych — resztę
    /// (rzadkie klawisze specjalne) pokazujemy jako surowy kod, wystarczające
    /// do rozpoznania "czy to na pewno TA kombinacja", nawet jeśli nazwa
    /// nie jest ładna.
    private static func keyName(for keyCode: CGKeyCode) -> String {
        let names: [CGKeyCode: String] = [
            0: "A", 11: "B", 8: "C", 2: "D", 14: "E", 3: "F", 5: "G", 4: "H",
            34: "I", 38: "J", 40: "K", 37: "L", 46: "M", 45: "N", 31: "O", 35: "P",
            12: "Q", 15: "R", 1: "S", 17: "T", 32: "U", 9: "V", 13: "W", 7: "X",
            16: "Y", 6: "Z", 18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6",
            26: "7", 28: "8", 25: "9", 29: "0", 49: "Spacja",
        ]
        return names[keyCode] ?? "kod \(keyCode)"
    }
}

/// Widget "kliknij i naciśnij kombinację" — standardowy wzorzec z Ustawień
/// systemowych. Nagrywa lokalny monitor zdarzeń tylko na czas nagrywania,
/// zdejmuje go natychmiast po złapaniu pierwszej sensownej kombinacji.
private struct DiscordHotkeyRecorder: View {
    @Binding var hotkey: RecordedHotkey?
    @State private var isRecording = false
    @State private var monitor: Any?

    var body: some View {
        HStack(spacing: VF.Space.x8) {
            Text(isRecording ? "Naciśnij kombinację…" : (hotkey?.displayString ?? "Nie ustawiono"))
                .font(VF.Font.mono(13))
                .foregroundStyle(isRecording ? VF.Color.faint : VF.Color.text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, VF.Space.x12)
                .padding(.vertical, VF.Space.x8)
                .background(
                    RoundedRectangle(cornerRadius: VF.Radius.control, style: .continuous)
                        .fill(VF.Color.surfaceRaised)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: VF.Radius.control, style: .continuous)
                        .strokeBorder(isRecording ? VF.Color.text.opacity(0.4) : VF.Color.border, lineWidth: 1)
                )

            Button(isRecording ? "Anuluj" : "Nagraj") {
                isRecording ? stopRecording() : startRecording()
            }
            .buttonStyle(VFButtonStyle())
            if hotkey != nil {
                Button("Wyczyść") {
                    hotkey = nil
                }
                .buttonStyle(VFButtonStyle())
            }
        }
        .onDisappear { stopRecording() }
    }

    private func startRecording() {
        isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Sam Escape bez modyfikatorów = anuluj, nie zapisuj jako skrót.
            if event.keyCode == 53, event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty {
                stopRecording()
                return nil
            }
            hotkey = RecordedHotkey.from(event: event)
            stopRecording()
            return nil
        }
    }

    private func stopRecording() {
        isRecording = false
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}

/// Lista edytowalna słów/fraz — dodaj, edytuj wiersz tekstowy, usuń. Te same
/// pola i przyciski co reszta ustawień, żeby słownik nie wyglądał jak wyjątek.
private struct VocabularyEditor: View {
    @Binding var words: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: VF.Space.x8) {
            if words.isEmpty {
                Text("Lista jest pusta.")
                    .font(VF.Font.body(12))
                    .foregroundStyle(VF.Color.faint)
            }
            ForEach(words.indices, id: \.self) { index in
                HStack(spacing: VF.Space.x8) {
                    VFTextField(placeholder: "np. Programo", text: Binding(
                        get: { words[index] },
                        set: { words[index] = $0 }
                    ))
                    Button {
                        words.remove(at: index)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(VF.Color.faint)
                    .help("Usuń")
                }
            }
            Button("Dodaj słowo") {
                words.append("")
            }
            .buttonStyle(VFButtonStyle())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
