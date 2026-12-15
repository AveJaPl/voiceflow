import SwiftUI

/// Ustawienia trybu Flow i asystenta. Osobny plik, bo `SettingsView` ma już
/// ponad tysiąc linii; wartości idą prosto do `UserDefaults` (`FlowSettings`)
/// i do Keychaina (`APIKeys`).
struct FlowSettingsSections: View {
    @ObservedObject var model: SettingsModel

    @AppStorage(FlowSettings.Key.polishEnabled) private var polishEnabled = true
    @AppStorage(FlowSettings.Key.polishModel) private var polishModel = "claude-sonnet-5-5"
    @AppStorage(FlowSettings.Key.microphoneMode) private var microphoneMode = MicrophoneMode.builtInWhenBluetooth.rawValue
    @AppStorage(FlowSettings.Key.pressEnterCommand) private var pressEnter = true
    @AppStorage(FlowSettings.Key.assistantEnabled) private var assistantEnabled = true
    @AppStorage(FlowSettings.Key.assistantModel) private var assistantModel = "claude-haiku-5-5"
    @AppStorage(FlowSettings.Key.assistantSpeaks) private var assistantSpeaks = true
    @AppStorage(FlowSettings.Key.assistantVoiceProvider) private var voiceProvider = "elevenLabs"
    @AppStorage(FlowSettings.Key.elevenLabsVoiceID) private var voiceID = ""
    @AppStorage(FlowSettings.Key.codexModel) private var codexModel = "gpt-6.1-sol"
    @AppStorage(FlowSettings.Key.codexEffort) private var codexEffort = "low"
    @AppStorage(FlowSettings.Key.jevEnabled) private var jevEnabled = true
    @AppStorage(FlowSettings.Key.assistantHotkeyKeyCode) private var assistantHotkey = 0
    @AppStorage(FlowSettings.Key.liveFastModel) private var liveFastModel = "claude-haiku-5-5"
    @AppStorage(FlowSettings.Key.liveDeepModel) private var liveDeepModel = "claude-opus-5-5"
    @State private var voices: [(id: String, name: String)] = []

    var body: some View {
        VFSection(title: "Silnik rozpoznawania", subtitle: "Wybierz, gdzie przetwarzać nagranie.") {
            VFChoiceList(
                options: SpeechEngineChoice.allCases.map { (value: $0, label: $0.label) },
                selection: $model.speechEngine
            )
            VFHint("Flow na Macu rozpoznaje i czyści tekst na tym urządzeniu. Flow w chmurze wysyła audio do OpenAI i może wygładzać tekst przez Claude. Zmiana silnika wymaga restartu.")
        }

        VFSection(title: "Wygładzanie tekstu", subtitle: "Jak w Wispr Flow: bez „yyy”, „generalnie”, powtórzeń, z poprawną interpunkcją.") {
            VFSettingToggle(title: "Wygładzaj podyktowany tekst", subtitle: "Dotyczy pozostałych silników. Flow na Macu zawsze czyści tekst lokalnie.", isOn: $polishEnabled)
            VFChoiceList(
                options: [
                    (value: "claude-sonnet-5-5", label: "Claude Sonnet 5.5 — najdokładniej (zalecane)"),
                    (value: "claude-haiku-5-5", label: "Claude Haiku 5.5 — taniej, zostawia więcej wtrąceń"),
                ],
                selection: $polishModel
            )
            VFSettingToggle(title: "Komenda „naciśnij enter”", subtitle: "„…, naciśnij enter” na końcu dyktowania wysyła wiadomość (Return po wklejeniu).", isOn: $pressEnter)
            VFHint("Czysty, krótki tekst z rozpoznawania nie idzie do modelu — oszczędza to ułamek sekundy. Gdy wynik modelu wygląda na odpowiedź zamiast poprawionego tekstu, wklejany jest tekst po prostym czyszczeniu.")
        }

        VFSection(title: "Mikrofon") {
            VFChoiceList(
                options: MicrophoneMode.allCases.map { (value: $0.rawValue, label: $0.label) },
                selection: $microphoneMode
            )
            VFHint("Słuchawki Bluetooth (AirPods) nagrywają w trybie rozmów: 24 kHz lub mniej i mocna kompresja. Samo włączenie ich mikrofonu przełącza też dźwięk w słuchawkach na gorszą jakość. Wbudowany mikrofon Maca rozpoznaje się wyraźnie lepiej.")
        }

        VFSection(title: "Asystent głosowy", subtitle: "Powiedz „voice command …” na początku dyktowania albo użyj osobnego skrótu.") {
            VFSettingToggle(title: "Asystent włączony", subtitle: "Odpowiada głosem, szuka w sieci, otwiera aplikacje, a zadania na komputerze zleca Codexowi.", isOn: $assistantEnabled)
            VFRow(title: "Osobny skrót asystenta", subtitle: "Trzymasz, mówisz, puszczasz — wypowiedź idzie do asystenta. Restart aplikacji.") {
                Picker("", selection: $assistantHotkey) {
                    Text("Brak").tag(0)
                    ForEach(MainHotkey.allCases.filter { Int($0.keyCode) != Int(model.mainHotkey.keyCode) }) { key in
                        Text(key.shortLabel).tag(Int(key.keyCode))
                    }
                }
                .labelsHidden()
                .frame(width: 180)
            }
            VFChoiceList(
                options: [
                    (value: "claude-haiku-5-5", label: "Claude Haiku 5.5 — najszybsze odpowiedzi (zalecane)"),
                    (value: "claude-sonnet-5-5", label: "Claude Sonnet 5.5 — mądrzej, wolniej"),
                    (value: "claude-opus-5-5", label: "Claude Opus 5.5 — najmądrzej, najwolniej"),
                ],
                selection: $assistantModel
            )
            VFSettingToggle(title: "Router Jev", subtitle: "TypeSafe Jev rozpoznaje typ polecenia w ~0,3 s, więc zadanie dla Codexa rusza od razu.", isOn: $jevEnabled)
            VFHint("W trakcie rozmowy karta asystenta zostaje na ekranie: kolejne przytrzymanie skrótu to odpowiedź, bez frazy. „Dzięki” albo Esc kończy rozmowę. Zaznaczony tekst + polecenie („przetłumacz na angielski”) podmienia zaznaczenie.")
        }

        VFSection(title: "Wykonawca na komputerze", subtitle: "Codex z Twoją konfiguracją: computer-use, zalogowany Chrome, terminal.") {
            VFChoiceList(
                options: [
                    (value: "gpt-6.1-sol", label: "GPT-6.1 Sol (zalecane)"),
                    (value: "gpt-6.2-sol", label: "GPT-6.2 Sol"),
                    (value: "gpt-6.1-terra", label: "GPT-6.1 Terra"),
                ],
                selection: $codexModel
            )
            VFChoiceList(
                options: [(value: "low", label: "Wysiłek: niski — najszybciej"), (value: "medium", label: "Wysiłek: średni")],
                selection: $codexEffort
            )
            VFHint("Codex pracuje w ~/Library/Application Support/VoiceFlow/agent-workspace i ma polecenie, żeby nie wysyłać, nie płacić i nie kasować bez wyraźnej prośby. Postęp widać w karcie asystenta; Esc przerywa.")
        }

        VFSection(title: "Agent na żywo", subtitle: "Wybierz „Agent na żywo” w menu (⌘L) albo powiedz „voice command, nasłuchuj”. Mikrofon pozostanie włączony do zakończenia nasłuchu.") {
            VFHint("Powiedz „stop” albo naciśnij Esc, żeby przerwać bieżącą akcję. Aby wyłączyć nasłuch, powiedz „przestań słuchać” albo zamknij kartę przyciskiem ×.")
            VFChoiceList(
                options: [
                    (value: "claude-haiku-5-5", label: "Rozmowa i sterowanie Makiem · Haiku 5.5"),
                    (value: "claude-sonnet-5-5", label: "Rozmowa i sterowanie Makiem · Sonnet 5.5"),
                ],
                selection: $liveFastModel
            )
            VFChoiceList(
                options: [
                    (value: "claude-opus-5-5", label: "Analiza · Opus 5.5"),
                    (value: "claude-sonnet-5-5", label: "Analiza · Sonnet 5.5"),
                ],
                selection: $liveDeepModel
            )
            VFHint("Whisper rozpoznaje mowę na Macu. Claude otrzymuje tekst i informacje o elementach ekranu. ElevenLabs czyta odpowiedzi na głos.")
            VFHint("Claude Code korzysta z Twojej subskrypcji Claude bez klucza API. Zadania w tle wykonuje Codex w ramach subskrypcji ChatGPT.")
            VFHint("Powiedz „włącz Skydive”, żeby przekazać sterowanie aplikacji ChatGPT. Potrzebujesz aktualnej wersji aplikacji i planu Pro.")
        }

        VFSection(title: "Głos asystenta") {
            VFSettingToggle(title: "Odpowiadaj głosem", isOn: $assistantSpeaks)
            VFChoiceList(
                options: [
                    (value: "elevenLabs", label: "ElevenLabs (Flash v2.5) — najlepszy głos"),
                    (value: "openAI", label: "OpenAI gpt-4o-mini-tts"),
                    (value: "system", label: "Głos systemowy macOS — offline"),
                ],
                selection: $voiceProvider
            )
            if voices.isEmpty {
                VFTextField(placeholder: "ID głosu ElevenLabs (puste = Melania PL)", text: $voiceID)
            } else {
                VFRow(title: "Głos ElevenLabs", subtitle: "Polskie głosy z Twojego konta.") {
                    Picker("", selection: $voiceID) {
                        Text("Domyślny (Melania PL)").tag("")
                        ForEach(voices, id: \.id) { voice in Text(voice.name).tag(voice.id) }
                    }
                    .labelsHidden()
                    .frame(width: 260)
                }
            }
        }
        .task { voices = await Self.polishVoices() }

        VFSection(title: "Klucze API", subtitle: "Trzymane w Keychainie tej aplikacji, nigdy w plikach ustawień.") {
            ForEach(APIProvider.allCases) { provider in
                APIKeyRow(provider: provider)
            }
        }
    }
}

extension FlowSettingsSections {
    /// Polskie głosy z konta ElevenLabs (lista do wyboru w Ustawieniach).
    static func polishVoices() async -> [(id: String, name: String)] {
        guard let key = APIKeys.shared.key(.elevenLabs) else { return [] }
        var request = URLRequest(url: URL(string: "https://api.elevenlabs.io/v1/voices")!)
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        request.timeoutInterval = 10
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = object["voices"] as? [[String: Any]] else { return [] }
        return list.compactMap { voice in
            guard let id = voice["voice_id"] as? String, let name = voice["name"] as? String,
                  ((voice["labels"] as? [String: Any])?["language"] as? String) == "pl" else { return nil }
            return (id, name)
        }
    }
}

private struct APIKeyRow: View {
    let provider: APIProvider
    @State private var draft = ""
    @State private var saved: Bool

    init(provider: APIProvider) {
        self.provider = provider
        _saved = State(initialValue: APIKeys.shared.hasKey(provider))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: VF.Space.x8) {
            HStack {
                Text(provider.displayName).font(VF.Font.body(13)).foregroundStyle(VF.Color.text)
                Spacer()
                Text(saved ? "Zapisany" : "Brak").font(VF.Font.body(11)).foregroundStyle(saved ? VF.Color.muted : VF.Color.faint)
            }
            HStack(spacing: VF.Space.x8) {
                VFTextField(placeholder: saved ? "Wklej nowy, żeby podmienić" : "Wklej klucz", text: $draft, secure: true)
                Button("Zapisz") {
                    APIKeys.shared.set(draft, for: provider)
                    draft = ""
                    saved = APIKeys.shared.hasKey(provider)
                }
                .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                if saved {
                    Button("Usuń") {
                        APIKeys.shared.set(nil, for: provider)
                        saved = false
                    }
                }
            }
            VFHint(provider.purpose)
        }
        .padding(.vertical, VF.Space.x4)
    }
}

extension MainHotkey {
    /// Krótka nazwa do listy rozwijanej.
    var shortLabel: String {
        switch self {
        case .fn: "Fn / kula ziemska"
        case .f5: "F5 / mikrofon"
        case .rightOption: "Prawy ⌥"
        case .rightControl: "Prawy ⌃"
        case .rightShift: "Prawy ⇧"
        case .rightCommand: "Prawy ⌘"
        case .leftControl: "Lewy ⌃"
        }
    }
}
