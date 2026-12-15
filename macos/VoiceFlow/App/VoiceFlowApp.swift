import AppKit
import ApplicationServices
import Combine
import SwiftUI
import os.log

private let log = Logger(subsystem: "io.github.avejapl.voiceflow", category: "App")

@main
final class AppMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private let dictateItem = NSMenuItem(title: "Rozpocznij dyktowanie", action: #selector(toggleDictation), keyEquivalent: "")
    private let cancelItem = NSMenuItem(title: "Anuluj dyktowanie", action: #selector(cancelDictation), keyEquivalent: "")
    private var debugWindowController: RawDebugWindowController?
    private var sessionController: SessionController?
    /// Ten sam obiekt co `engine` w `SessionController`, trzymany osobno tylko
    /// po to, żeby zwolnić model przed wyjściem — patrz `applicationWillTerminate`.
    private var whisperEngine: WhisperSpeechEngine?
    /// Serwer HTTP „udostępnij silnik w LAN” — patrz `EngineShareServer`.
    private var engineShare: EngineShareServer?
    private var hotkeyMonitor: HotkeyMonitor?
    private var dictationLatch: DictationLatch?
    private var updateChecker: UpdateChecker?
    private let historyUploader = HistoryUploader()
    private let accountSync = AccountSync()
    private let ambient = AmbientListener()
    /// Migawki okien dla trybu nasłuchu — własna instancja, żeby nasłuch nie
    /// podbijał generacji, na której opiera się telefon.
    private let ambientSnapshotter = WindowSnapshotter()
    private var sharedAudioCapture: AudioCapture?
    private let notesStore = NotesStore()
    private let pillController = PillWindowController()
    /// Asystent głosowy (Claude + Codex + ElevenLabs) — patrz `AssistantController`.
    private let assistant = AssistantController()
    /// Osobny skrót asystenta (opcjonalny, `FlowSettings.assistantHotkeyKeyCode`).
    private var assistantHotkeyMonitor: HotkeyMonitor?
    private var assistantEscapeMonitor: Any?
    /// Agent na żywo: ciągły nasłuch, sterowanie Makiem — patrz `LiveAgentController`.
    private let live = LiveAgentController()
    private let liveItem = NSMenuItem(title: "Agent na żywo", action: #selector(toggleLive), keyEquivalent: "l")
    private var liveEscapeMonitor: Any?
    private var pillHideWorkItem: DispatchWorkItem?
    private let settingsModel = SettingsModel()
    private var settingsWindow: NSWindow?
    private var mainWindow: NSWindow?
    /// Stan, który widzi okno główne. Jedno źródło prawdy: aktualizuje je
    /// wyłącznie ten kontroler, okno samo niczego nie odpytuje.
    private lazy var uiModel = AppUIModel(store: notesStore)
    private var settingsCancellables: Set<AnyCancellable> = []
    /// Escape podczas `.listening` = anulowanie dyktowania (§Zadanie 2 audytu
    /// — Linux ma `voiceflow cancel`). Monitor GLOBALNY (nie lokalny) — VoiceFlow
    /// jest `LSUIElement` bez okna kluczowego w trakcie dyktowania (użytkownik
    /// pisze do INNEJ aplikacji), więc lokalny `NSEvent` monitor nigdy by nie
    /// zobaczył tego Escape. Zamierzony kompromis wersji "lżejszej" z zadania
    /// (zamiast osobnego `CGEventTap`): globalny monitor tylko OBSERWUJE,
    /// nie konsumuje zdarzenia — Escape leci też do aplikacji pod kursorem,
    /// akceptowalne dla klawisza, który w większości miejsc i tak nic nie robi
    /// albo zamyka coś nieistotne. Zakładany tylko na czas `.listening`.
    private var escapeMonitor: Any?
    /// Pełny narastający tekst tej sesji dyktowania — pokazywany w karcie
    /// `.result` po zakończeniu, żeby dało się go skopiować w całości.
    private var lastFullText: String = ""

    /// ggml-metal ma statyczny destruktor, który przy wyjściu z procesu robi
    /// `GGML_ASSERT([rsets->data count] == 0)` — jeśli jakikolwiek bufor Metalu
    /// wciąż żyje, apka kończy się `abort()` i macOS pisze raport awarii przy
    /// KAŻDYM zamknięciu (cztery takie raporty w DiagnosticReports z września).
    /// Zwalniamy więc model jawnie, a potem wychodzimy `_exit`, żeby żaden
    /// destruktor biblioteki nie miał już nic do powiedzenia. Logi są
    /// zapisywane synchronicznie, UserDefaults też — nic tu nie ginie.
    func applicationWillTerminate(_ notification: Notification) {
        whisperEngine?.unloadModelNow()
        DebugLog.write("App", "zamykanie: model zwolniony, wychodzę")
        _exit(0)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Testy jednostkowe ładują aplikację jako host. Bez tej bramki każdy
        // przebieg testów zakładał globalny skrót, łączył się z siecią i ładował
        // model whispera obok zainstalowanej kopii aplikacji.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil || NSClassFromString("XCTestCase") != nil { return }
        DebugLog.write("App", "=== start VoiceFlow, pid \(ProcessInfo.processInfo.processIdentifier) ===")
        // Klucze API PRZED wyborem silnika — od klucza OpenAI zależy, czy
        // domyślny jest tryb Flow.
        APIKeys.shared.importFromDefaultsIfNeeded()
        APIKeys.shared.persistEnvironmentKeysIfNeeded()
        if CommandLine.arguments.contains("--pill-demo") {
            runPillDemo()
            return
        }
        // PRZED czymkolwiek innym: jeśli poprzednia sesja padła z podmienionym
        // wejściem audio, użytkownik jest teraz niesłyszalny na czatach i nie
        // wie dlaczego. Naprawiamy to sami, zanim cokolwiek zaczniemy.
        InputDeviceSwitcher().recoverIfStuck()
        setupStatusItem()
        LaunchAtLogin.apply(preference: LaunchAtLogin.preference())
        requestAccessibilityPermissionIfNeeded()
        setupSessionController()
        setupAssistant()
        setupLive()
        setupHotkey()
        setupAssistantHotkey()
        importPairingTokenIfNeeded()
        setupEngineShare()

        // Samo-aktualizacja z GitHub Releases (kanał mac-vX.Y.Z) — patrz
        // UpdateChecker. Restart tylko w bezczynnej chwili, nigdy w trakcie
        // dyktowania.
        let updater = UpdateChecker(isBusy: { [weak self] in
            guard let state = self?.sessionController?.state else { return false }
            return state != .idle && state != .done
        })
        updateChecker = updater
        updater.start()

        // Kopia każdego dyktowania do historii konta — z niej czyta telefon.
        sessionController?.onNoteSaved = { [weak self] note in
            self?.historyUploader.upload(note)
        }
        // Jednorazowo: cała dotychczasowa lokalna historia na konto (dedup po
        // stronie klienta, flaga po komplecie).
        historyUploader.backfillIfNeeded(notes: notesStore.notes)
        // Słownik wspólny dla urządzeń konta — patrz `AccountSync`.
        accountSync.start(settings: settingsModel)

        setupAmbientListening()
        runLiveTextCommandIfRequested()

        uiModel.stateTitle = "Przygotowuję model…"
        uiModel.stateDetail = "Pierwsze uruchomienie pobiera wybrany model. Możesz zmienić go w Ustawieniach."
        if !UserDefaults.standard.bool(forKey: "voiceflow.hasOpenedSetup") {
            UserDefaults.standard.set(true, forKey: "voiceflow.hasOpenedSetup")
            showMainWindow()
        }
        Task { [weak self] in
            guard let self else { return }
            let ready = await sessionController?.prewarm() ?? false
            if sessionController?.state == .idle {
                uiModel.stateTitle = ready ? "Gotowy" : "Model niedostępny"
                uiModel.stateDetail = ready ? "Przytrzymaj skrót i mów. Przy wybranym F5 dwa stuknięcia włączają nagrywanie bez trzymania." : "Sprawdź połączenie i wybór modelu. Kolejne dyktowanie ponowi ładowanie."
            }
        }
    }

    // MARK: - Demo pilla (bez mikrofonu, bez skrótu)

    /// `VoiceFlow.app/Contents/MacOS/VoiceFlow --pill-demo` — pokazuje pill i
    /// przepuszcza go przez wszystkie fazy z syntetycznym poziomem audio:
    /// 3 s ciszy, 4 s „mowy”, tekst na żywo, domykanie, wynik. Jedyny cel:
    /// oglądać i mierzyć animacje pilla bez uruchamiania silnika i bez
    /// wchodzenia w drogę działającej kopii aplikacji (nie zakłada skrótu,
    /// nie dotyka mikrofonu). Numer okna leci do logu dla `screencapture -l`.
    private func runPillDemo() {
        let model = pillController.model
        model.phase = .listening
        pillController.show()
        DebugLog.write("PillDemo", "okno pilla: \(pillController.windowNumber)")
        print("pill-window \(pillController.windowNumber)")

        var tick = 0
        var frame = 0
        let words = """
        Dzień dobry, chciałbym dzisiaj porozmawiać o planach na przyszły tydzień.
        W poniedziałek omówimy projekt i ustalimy termin spotkania. We wtorek
        przejdziemy przez wszystkie uwagi od zespołu, a w środę wyślę gotową wersję.
        Daj proszę znać, czy taki plan Ci odpowiada.
        """.split(whereSeparator: \.isWhitespace)
        // Klatki do katalogu z argumentu `--frames <dir>` (co ~0,7 s) — jedyny
        // sposób, żeby agent bez zgody na nagrywanie ekranu zobaczył pill.
        let framesDir = CommandLine.arguments.firstIndex(of: "--frames")
            .flatMap { CommandLine.arguments.indices.contains($0 + 1) ? CommandLine.arguments[$0 + 1] : nil }
        let started = Date()
        Timer.scheduledTimer(withTimeInterval: 1.0 / 47, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            tick += 1
            let seconds = Date().timeIntervalSince(started)
            if let framesDir, tick % 33 == 0, let png = self.pillController.snapshotPNG() {
                frame += 1
                let url = URL(fileURLWithPath: framesDir).appendingPathComponent(String(format: "pill-%02d-%.1fs.png", frame, seconds))
                try? png.write(to: url)
            }
            switch seconds {
            case ..<3:
                model.audioLevel = 0.002
            case ..<9:
                // Sylaby: impulsy co ~180 ms o losowej sile, między nimi cisza.
                let syllable = Int(seconds * 5.5)
                let inSyllable = (seconds * 5.5 - Double(syllable)) < 0.55
                model.audioLevel = inSyllable ? Float.random(in: 0.04...0.14) : 0.006
                let shown = min(words.count, Int((seconds - 3) * 8.5))
                if shown > 0 {
                    model.liveText = words.prefix(shown).joined(separator: " ")
                    if model.phase == .listening { model.phase = .transcribing }
                }
            case ..<12:
                model.audioLevel = 0
                if model.phase != .finalizing { model.phase = .finalizing }
            case ..<13:
                if model.phase != .inserted { model.phase = .inserted }
            case ..<20:
                let assistant = self.assistant.model
                model.assistant = assistant
                if model.phase != .assistant {
                    assistant.isActive = true
                    assistant.userText = "Sprawdź w Gmailu, czy Robert odpisał w sprawie oferty, i streść mi to."
                    assistant.executor = "Codex · gpt-6.1-sol"
                    model.phase = .assistant
                }
                switch seconds {
                case ..<14.5: assistant.status = .thinking
                case ..<16.5: assistant.status = .working("Chrome: navigate")
                default:
                    assistant.status = .speaking
                    assistant.replyText = "Robert odpisał wczoraj o 18:40. Akceptuje ofertę, ale prosi o przesunięcie startu na 15 stycznia i pyta o fakturę w dwóch ratach."
                }
            default:
                timer.invalidate()
                self.pillController.hide()
                DebugLog.write("PillDemo", "koniec")
                NSApp.terminate(nil)
            }
        }
    }

    // MARK: - Menu bar

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "mic", accessibilityDescription: "VoiceFlow")
        item.button?.image?.isTemplate = true

        let menu = NSMenu()
        dictateItem.target = self
        cancelItem.target = self
        cancelItem.isHidden = true
        menu.addItem(dictateItem)
        menu.addItem(cancelItem)
        menu.addItem(.separator())
        let mainItem = NSMenuItem(title: "Otwórz voiceflow", action: #selector(showMainWindow), keyEquivalent: "o")
        mainItem.target = self
        menu.addItem(mainItem)
        let assistantItem = NSMenuItem(title: "Rozmowa z asystentem", action: #selector(openAssistant), keyEquivalent: "a")
        assistantItem.target = self
        menu.addItem(assistantItem)
        liveItem.target = self
        menu.addItem(liveItem)
        let settingsItem = NSMenuItem(title: "Ustawienia…", action: #selector(showSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        let debugItem = NSMenuItem(title: "Okno debugowania", action: #selector(showDebugWindow), keyEquivalent: "d")
        debugItem.target = self
        menu.addItem(debugItem)
        let selfTestItem = NSMenuItem(title: "Test wstrzykiwania (bez mikrofonu)", action: #selector(runInjectionSelfTest), keyEquivalent: "t")
        selfTestItem.target = self
        menu.addItem(selfTestItem)
        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Zakończ VoiceFlow", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)
        item.menu = menu

        statusItem = item
    }

    @objc private func toggleDictation() {
        guard let sessionController, let dictationLatch else { return }
        switch sessionController.state {
        case .idle, .done:
            dictationLatch.reset()
            if dictationLatch.toggleChord() == .begin { sessionController.beginUtterance() }
        case .listening:
            dictationLatch.reset()
            finishUtteranceFromHotkey()
        default:
            break
        }
    }

    @objc private func cancelDictation() {
        guard sessionController?.state == .listening else { return }
        dictationLatch?.reset()
        sessionController?.cancelUtterance()
    }

    @objc private func showMainWindow() {
        if mainWindow == nil {
            let root = MainView(model: uiModel, settingsModel: settingsModel, assistantModel: assistant.model,
                                openAssistant: { [weak self] in self?.assistant.open() })
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.title = "voiceflow"
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            // Ciemny wygląd na sztywno: paleta jest przeniesiona z Linuksa i
            // istnieje tylko w wersji ciemnej, więc jasny motyw systemu dałby
            // czarny tekst na czarnym tle.
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = NSHostingView(rootView: root)
            window.isReleasedWhenClosed = false
            window.center()
            mainWindow = window
        }
        uiModel.reload()
        mainWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func showSettings() {
        if settingsWindow == nil {
            let hosting = NSHostingView(rootView: SettingsView(model: settingsModel))
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 480, height: 900),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.title = "Ustawienia VoiceFlow"
            window.contentView = hosting
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func openAssistant() {
        if assistant.isConversationActive { assistant.close() }
        live.start(listen: false)
    }

    @objc private func runInjectionSelfTest() {
        Task { [weak self] in
            await self?.sessionController?.runInjectionSelfTest()
        }
    }

    @objc private func showDebugWindow() {
        if debugWindowController == nil {
            debugWindowController = RawDebugWindowController()
        }
        debugWindowController?.update(notes: notesStore.notes)
        debugWindowController?.showWindow(nil)
        debugWindowController?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Uprawnienia

    /// Dostępność (Accessibility) jest potrzebna do CGEventTap (skrót) i CGEvent
    /// posting (wstrzykiwanie). Wywołanie z promptem pokazuje natywny system-owy
    /// dialog zamiast po cichu failować przy pierwszej próbie.
    private func requestAccessibilityPermissionIfNeeded() {
        let options: [String: Bool] = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        let trusted = AXIsProcessTrustedWithOptions(options as CFDictionary)
        log.info("Accessibility trusted: \(trusted, privacy: .public)")
        DebugLog.write("App", "AXIsProcessTrusted = \(trusted)")
    }

    // MARK: - Rdzeń

    private func setupSessionController() {
        do {
            // Zapisany wybór języka z Ustawień; domyślnie polski. Zmiana wymaga
            // restartu aplikacji (silnik tworzy się raz, tutaj, przy starcie).
            let storedLanguage = UserDefaults.standard.string(forKey: SettingsKeys.language)
                .flatMap(DictationLanguage.init(rawValue:)) ?? .automatic
            let engine = try makeSpeechEngine(for: storedLanguage)
            whisperEngine = (engine as? WhisperSpeechEngine) ?? (engine as? CloudSpeechEngine)?.fallback
            // Słownik użytkownika (§Zadanie 1 audytu) scalony z domyślnym RAZ,
            // przy starcie — Formatter jest tworzony jeden raz tutaj, tak samo
            // jak silnik ASR wyżej, więc zmiana w Ustawieniach wymaga restartu
            // (whisper.cpp dostaje ją NATYCHMIAST inną drogą — patrz
            // `WhisperSpeechEngine.buildInitialPrompt`, czyta UserDefaults na żywo).
            let userVocabulary = UserDefaults.standard.stringArray(forKey: SettingsKeys.customVocabulary) ?? []
            let formatter = Formatter(dictionary: Formatter.mergedDictionary(userVocabulary: userVocabulary))
            // Instancja jawna (nie domyślny argument) — `RemoteMicClient`
            // (docs/plans/remote-mic-relay.md) potrzebuje TEJ SAMEJ instancji,
            // żeby na czas zdalnej wypowiedzi podstawić `startOverride`/
            // `stopOverride` bez duplikowania pipeline'u audio.
            let audioCapture = AudioCapture()
            sharedAudioCapture = audioCapture
            let controller = SessionController(audioCapture: audioCapture, engine: engine, formatter: formatter, notesStore: notesStore)
            controller.onStateChange = { [weak self] state in
                // Dyktowanie skrótem przejmuje mikrofon — nasłuch na ten czas
                // milczy, żeby nie liczyć tego samego audio dwa razy i nie
                // złapać komendy w środku promptu.
                self?.ambient.setMuted(state != .idle && state != .done)
                self?.live.setDictationActive(state != .idle && state != .done)
                self?.updateIcon(for: state)
                self?.updatePill(for: state)
                self?.updateEscapeMonitor(for: state)
                self?.updateWindow(for: state)
                self?.debugWindowController?.update(state: "\(state)")
            }
            controller.onTextChange = { [weak self] text in
                // Pełny narastający tekst (może obejmować kilka wypowiedzi przy
                // kontynuacji) — do okna debugowania i jako źródło karty wyniku
                // (`.result`) pokazywanej po zakończeniu dyktowania.
                self?.lastFullText = text
                self?.debugWindowController?.update(text: text)
            }
            controller.onUtteranceTextChange = { [weak self] utteranceText in
                guard let self, let controller = self.sessionController else { return }
                // Flow keeps hypotheses in the capsule until its final paste.
                guard engine is CloudSpeechEngine || controller.currentInjectionMode == .clipboardFallback else {
                    self.pillController.model.liveText = ""
                    return
                }
                self.pillController.model.liveText = utteranceText
                if !utteranceText.isEmpty, self.pillController.model.phase == .listening {
                    self.pillController.model.phase = .transcribing
                }
            }
            controller.onAudioLevel = { [weak self] level in
                self?.pillController.model.audioLevel = level
            }
            controller.onFirstTextLatency = { [weak self] latency in
                log.info("onset->pierwszy tekst: \(latency * 1000, privacy: .public) ms")
                self?.debugWindowController?.update(latencyMs: latency * 1000)
            }
            sessionController = controller
        } catch {
            log.error("Nie udało się zainicjować silnika rozpoznawania mowy: \(error.localizedDescription, privacy: .public)")
            statusItem?.button?.image = NSImage(systemSymbolName: "mic.slash", accessibilityDescription: "VoiceFlow — błąd")
        }
    }

    /// Angielski zawsze idzie przez Apple — poza zakresem tego zadania
    /// (docs/plans/whisper-local-engine-pl.md: dla en-US "nie ma dziś żadnego
    /// znanego problemu z tą ścieżką, nie dotykać"). Dla polskiego wybór
    /// idzie z Ustawień (`SettingsKeys.speechEngine`), domyślnie whisper.cpp —
    /// żeby awaria serwera Apple z 2026-08-10 (zero wyniku, zero błędu, patrz
    /// docs/plans/whisper-local-engine-pl.md) nie mogła się powtórzyć.
    private func makeSpeechEngine(for language: DictationLanguage) throws -> SpeechEngine {
        let code = language == .english ? "en" : "pl"
        switch SpeechEngineChoice.current() {
        case .localFlow:
            DebugLog.write("App", "silnik: Flow lokalny, transkrypcja na Macu")
            return CloudSpeechEngine(localOnly: true)
        case .cloud:
            DebugLog.write("App", "silnik: Flow (gpt-transcribe + wygładzanie), lokalny whisper jako zapas")
            return CloudSpeechEngine(localOnly: false)
        case .whisper: return WhisperSpeechEngine(language: code)
        case .apple: return try AppleSpeechEngine(locale: Locale(identifier: language == .english ? "en-US" : "pl-PL"))
        case .server: return RemoteWhisperEngine(language: code)
        }
    }

    /// Tryb nasłuchu: „terminal pierwszy nasłuchuj" → prompt → „koniec".
    /// Wyłączony domyślnie — mikrofon chodzący bez przerwy to świadoma decyzja
    /// użytkownika, nie domyślne zachowanie.
    private func setupAmbientListening() {
        ambient.targetsProvider = { [weak self] in
            guard let self else { return [] }
            let snapshot = ambientSnapshotter.snapshot()
            return TerminalRegistry
                .terminals(from: snapshot, snapshotter: ambientSnapshotter)
                .map(\.name)
        }
        ambient.onTargetLocated = { [weak self] targetName in
            guard let self, let terminal = terminal(named: targetName) else { return }
            pillController.moveOverWindow(
                x: terminal.window.x, y: terminal.window.y,
                width: terminal.window.w, height: terminal.window.h
            )
        }
        ambient.onCommit = { [weak self] targetName, text in
            self?.injectAmbient(text: text, into: targetName)
        }
        ambient.onStateChange = { [weak self] target, collected in
            // Pill pokazuje, do którego terminala leci prompt — inaczej nie
            // widać, czy komenda w ogóle została usłyszana.
            guard let self else { return }
            if let target {
                pillController.model.ambientTarget = target
                pillController.model.liveText = collected
                pillController.show()
            } else {
                pillController.model.ambientTarget = nil
                if sessionController?.state == .idle || sessionController?.state == .done {
                    pillController.hide()
                }
            }
        }
        if settingsModel.ambientEnabled {
            Task { await ambient.start() }
        }
        settingsModel.$ambientEnabled
            .dropFirst()
            .sink { [weak self] enabled in
                guard let self else { return }
                if enabled { Task { await self.ambient.start() } } else { ambient.stop() }
            }
            .store(in: &settingsCancellables)
    }

    /// Wklejenie promptu do nazwanego terminala — tą samą drogą co telefon:
    /// podnieś okno, POTWIERDŹ fokus, dopiero potem wklej. Bez potwierdzenia
    /// prompt trafiłby tam, gdzie akurat stoi kursor.
    /// Terminal o tej nazwie w BIEŻĄCEJ migawce, razem z jego prostokątem.
    private func terminal(named name: String) -> (terminal: TerminalRegistry.Terminal, window: WireWindow)? {
        let snapshot = ambientSnapshotter.snapshot()
        let terminals = TerminalRegistry.terminals(from: snapshot, snapshotter: ambientSnapshotter)
        guard let match = terminals.first(where: { VoiceCommandRouter.similar(
            VoiceCommandRouter.normalize($0.name), VoiceCommandRouter.normalize(name)
        ) }), let window = snapshot.windows.first(where: { $0.id == match.id }) else { return nil }
        return (match, window)
    }

    private func injectAmbient(text: String, into targetName: String) {
        guard let terminal = terminal(named: targetName)?.terminal else {
            DebugLog.write("Ambient", "nie znalazłem terminala „\(targetName)” — nic nie wklejam")
            return
        }
        Task { @MainActor in
            guard let windowID = UInt32(terminal.id),
                  await WindowFocuser.focus(windowID: windowID, pid: terminal.pid) else {
                DebugLog.write("Ambient", "nie udało się podnieść terminala „\(targetName)” — prompt zostaje w logu: \(text)")
                return
            }
            do {
                try TextInjector().insertViaClipboard(text)
                DebugLog.write("Ambient", "wklejono do „\(terminal.name)”: \(text)")
            } catch {
                DebugLog.write("Ambient", "wklejanie nie powiodło się: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Asystent

    private func setupAssistant() {
        pillController.model.assistant = assistant.model
        sessionController?.onAssistantCommand = { [weak self] command in
            guard let self else { return }
            // Każde polecenie głosowe idzie do agenta na subskrypcji Claude
            // (Claude Code), nie do starego asystenta na kluczu API. Bez
            // nasłuchu agent działa „na skrót” i sam się zamyka po ciszy.
            if LiveAgentController.isStartPhrase(command) {
                live.start()
                return
            }
            if !live.isRunning { live.start(listen: false) }
            live.handleCommand(command)
        }
        sessionController?.isAssistantConversationActive = { [weak self] in
            guard let self else { return false }
            // Karta agenta „na skrót” otwarta: kolejne przytrzymanie skrótu to odpowiedź.
            return assistant.isConversationActive || (live.isRunning && !live.isListening)
        }
        assistant.onActiveChanged = { [weak self] active in
            guard let self else { return }
            pillHideWorkItem?.cancel()
            if active {
                pillController.model.phase = .assistant
                pillController.show()
                installAssistantEscapeMonitor()
            } else {
                removeAssistantEscapeMonitor()
                let dictating = sessionController.map { $0.state == .listening || $0.state == .arming } ?? false
                if !dictating {
                    pillController.hide()
                    pillController.model.phase = .idle
                }
            }
        }
        NotificationCenter.default.addObserver(forName: .assistantCloseRequested, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.live.model.isActive { self.live.stop() } else { self.assistant.close() }
            }
        }
        NotificationCenter.default.addObserver(forName: .assistantStopRequested, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.live.isRunning { self.live.stopCurrent() } else { self.assistant.stopCurrent() }
            }
        }
    }

    // MARK: - Agent na żywo

    private func setupLive() {
        assistant.onLiveModeRequested = { [weak self] in self?.live.start() }
        live.onRunningChanged = { [weak self] active in
            guard let self else { return }
            liveItem.title = live.isRunning ? "Wyłącz agenta na żywo" : "Agent na żywo"
            pillHideWorkItem?.cancel()
            if active {
                if assistant.isConversationActive { assistant.close() }
                pillController.model.assistant = live.model
                pillController.model.phase = .assistant
                pillController.show()
                installLiveEscapeMonitor()
            } else {
                removeLiveEscapeMonitor()
                pillController.model.assistant = assistant.model
                let dictating = sessionController.map { $0.state == .listening || $0.state == .arming } ?? false
                if !dictating, !assistant.isConversationActive {
                    pillController.hide()
                    pillController.model.phase = .idle
                }
            }
        }
    }

    @objc private func toggleLive() {
        live.toggle()
    }

    /// Escape przerywa to, co agent robi albo mówi. Nasłuchu nie wyłącza —
    /// Esc pada w aplikacjach co chwilę. Klawisze wysłane przez samego agenta
    /// (`act` z „escape”) też tu trafiają, więc w trakcie akcji je pomijamy.
    private func installLiveEscapeMonitor() {
        guard liveEscapeMonitor == nil else { return }
        liveEscapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return }
            DispatchQueue.main.async {
                guard let self, !self.live.isActing, self.sessionController?.state != .listening, self.live.isBusyOrSpeaking else { return }
                self.live.stopCurrent()
            }
        }
    }

    private func removeLiveEscapeMonitor() {
        if let liveEscapeMonitor { NSEvent.removeMonitor(liveEscapeMonitor) }
        liveEscapeMonitor = nil
    }

    /// `VoiceFlow --live-text "otwórz TextEdit i napisz test"` — jedno polecenie
    /// dla agenta bez mikrofonu (sprawdzenie na żywo bez mówienia).
    /// `--live-listen` dodatkowo włącza nasłuch.
    private func runLiveTextCommandIfRequested() {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--live-text"), arguments.indices.contains(index + 1) else { return }
        let text = arguments[index + 1]
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            live.start(listen: arguments.contains("--live-listen"))
            live.handleCommand(text)
        }
    }

    /// Escape w trakcie rozmowy: najpierw przerywa to, co trwa, drugi raz zamyka.
    private func installAssistantEscapeMonitor() {
        guard assistantEscapeMonitor == nil else { return }
        assistantEscapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return }
            DispatchQueue.main.async {
                guard let self, self.sessionController?.state != .listening else { return }
                if self.assistant.model.status.isBusy || self.assistant.model.status == .speaking {
                    self.assistant.stopCurrent()
                } else {
                    self.assistant.close()
                }
            }
        }
    }

    private func removeAssistantEscapeMonitor() {
        if let assistantEscapeMonitor { NSEvent.removeMonitor(assistantEscapeMonitor) }
        assistantEscapeMonitor = nil
    }

    /// Osobny modyfikator „tylko do asystenta” — trzymasz, mówisz, puszczasz.
    private func setupAssistantHotkey() {
        let code = FlowSettings.assistantHotkeyKeyCode
        guard code > 0, code != Int(settingsModel.mainHotkey.keyCode) else { return }
        let monitor = HotkeyMonitor(keyCode: CGKeyCode(code))
        monitor.onPressed = { [weak self] _ in
            guard let self, let session = sessionController else { return }
            if !live.isRunning { live.start(listen: false) }
            session.nextUtteranceForAssistant = true
            session.beginUtterance()
        }
        monitor.onReleased = { [weak self] _ in self?.finishUtteranceFromHotkey() }
        if monitor.start() {
            DebugLog.write("Hotkey", "skrót asystenta: keyCode=\(code)")
            assistantHotkeyMonitor = monitor
        }
    }

    /// Wspólne zakończenie dyktowania ze skrótu — z hold-to-talk i z zatrzasku.
    private func finishUtteranceFromHotkey() {
        sessionController?.endUtterance()
        debugWindowController?.update(notes: notesStore.notes)
    }

    private func setupHotkey() {
        let monitor = HotkeyMonitor(keyCode: settingsModel.mainHotkey.keyCode)
        settingsModel.$mainHotkey
            .dropFirst()
            .sink { [weak monitor] hotkey in
                monitor?.configureMainKey(hotkey.keyCode)
                DebugLog.write("App", "Skrót zmieniony na keyCode=\(hotkey.keyCode)")
            }
            .store(in: &settingsCancellables)
        let latch = DictationLatch()
        dictationLatch = latch
        monitor.onPressed = { [weak self] timestamp in
            switch latch.pressed(at: timestamp) {
            case .begin:
                self?.sessionController?.beginUtterance()
            case .end:
                DebugLog.write("Hotkey", "zatrzask: stuknięcie kończy dyktowanie bez trzymania")
                self?.finishUtteranceFromHotkey()
            case .none:
                break
            }
        }
        monitor.onReleased = { [weak self] timestamp in
            guard let self else { return }
            switch latch.released(at: timestamp, latchOnSingleTap: settingsModel.mainHotkey == .f5) {
            case .end:
                finishUtteranceFromHotkey()
            case .none:
                if latch.isLatched {
                    DebugLog.write("Hotkey", "zatrzask: sesja zostaje otwarta — mów bez trzymania, stuknij aby zakończyć")
                }
            case .begin:
                break
            }
        }
        monitor.onToggleChord = { [weak self] in
            switch latch.toggleChord() {
            case .begin: self?.sessionController?.beginUtterance()
            case .end: self?.finishUtteranceFromHotkey()
            case .none: break // Fn already started this session; keep it open.
            }
        }
        if !monitor.start() {
            log.error("HotkeyMonitor nie wystartował — brak Dostępności/Monitorowania danych wejściowych")
            let alert = NSAlert()
            alert.messageText = "VoiceFlow potrzebuje uprawnienia Dostępność"
            alert.informativeText = "Włącz VoiceFlow w Ustawienia systemowe → Prywatność i bezpieczeństwo → Dostępność (i Monitorowanie danych wejściowych), potem uruchom aplikację ponownie."
            alert.addButton(withTitle: "Otwórz Ustawienia")
            alert.addButton(withTitle: "OK")
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            }
        } else {
            monitor.configureMainKey(settingsModel.mainHotkey.keyCode)
        }
        hotkeyMonitor = monitor
    }

    /// Udostępnianie silnika w LAN — liczy TYM SAMYM `WhisperSpeechEngine`,
    /// który obsługuje skrót, więc model jest jeden w pamięci, a żądania z
    /// sieci ustawiają się w kolejce za lokalnym dyktowaniem.
    private func setupEngineShare() {
        let server = EngineShareServer { [weak self] samples, prompt in
            guard let engine = self?.whisperEngine else { return "" }
            return await engine.transcribeExternal(samples: samples, prompt: prompt)
        }
        engineShare = server
        if settingsModel.engineShareEnabled { server.start() }
        settingsModel.$engineShareEnabled
            .dropFirst()
            .sink { [weak server] enabled in
                if enabled { server?.start() } else { server?.stop() }
            }
            .store(in: &settingsCancellables)
    }

    /// Jednorazowy import tokenu konta podrzuconego przez `defaults`
    /// (np. skonfigurowanego skryptem/agentem). Wpis do Keychaina zrobiony
    /// przez `security` z CLI ma partition-list ograniczoną do narzędzi
    /// Apple i apka NIE MOŻE go odczytać — jedyna czysta droga to zapis
    /// przez samą aplikację. Token jest natychmiast USUWANY z defaults;
    /// na dysku zostaje wyłącznie w Keychainie.
    private func importPairingTokenIfNeeded() {
        let importKey = "voiceflow.pairingTokenImport"
        if let imported = UserDefaults.standard.string(forKey: importKey), !imported.isEmpty {
            KeychainPairingTokenStore().saveToken(imported)
            UserDefaults.standard.removeObject(forKey: importKey)
            DebugLog.write("Account", "token konta zaimportowany z defaults do Keychaina")
        }
    }

    /// Zakłada/zdejmuje globalny monitor Escape — TYLKO aktywny w trakcie
    /// `.listening` (patrz doc-comment `escapeMonitor`), żeby Escape nie robił
    /// nic niespodziewanego resztę czasu (np. gdy VoiceFlow jest bezczynny).
    private func updateEscapeMonitor(for state: SessionController.State) {
        switch state {
        case .listening:
            guard escapeMonitor == nil else { return }
            escapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == 53 else { return } // Escape
                DispatchQueue.main.async {
                    DebugLog.write("App", "Escape wykryty podczas dyktowania — anuluję")
                    self?.cancelDictation()
                }
            }
        default:
            if let escapeMonitor {
                NSEvent.removeMonitor(escapeMonitor)
                self.escapeMonitor = nil
            }
        }
    }

    /// Przekłada stan sesji na to, co pokazuje okno główne: nazwę stanu, kropkę
    /// nagrywania i odświeżenie historii po zakończonym dyktowaniu. Okno jest
    /// zwykle zamknięte — aktualizacja modelu jest wtedy i tak darmowa, a przy
    /// otwartym oknie oszczędza odpytywania.
    private func updateWindow(for state: SessionController.State) {
        switch state {
        case .idle:
            uiModel.stateTitle = "Gotowy"
            uiModel.stateDetail = ""
            uiModel.isRecording = false
        case .arming, .listening:
            uiModel.stateTitle = "Nagrywanie"
            uiModel.stateDetail = "Mów — tekst pojawi się w aktywnym oknie"
            uiModel.isRecording = true
        case .finalizing:
            uiModel.stateTitle = "Przetwarzanie"
            uiModel.stateDetail = "Domykam wypowiedź"
            uiModel.isRecording = false
        case .done:
            uiModel.stateTitle = "Gotowy"
            uiModel.stateDetail = ""
            uiModel.isRecording = false
            // Notatka jest już zapisana (SessionController robi to przed
            // przejściem w .done), więc to najwcześniejszy moment, w którym
            // historia w oknie ma co pokazać.
            uiModel.noteAdded()
        case .error(let reason):
            uiModel.stateTitle = "Błąd"
            uiModel.stateDetail = reason
            uiModel.isRecording = false
        }
    }

    /// Steruje pillem: pojawia się przy skrócie, żyje przez cały czas mówienia
    /// i transkrypcji, po zakończeniu pokazuje pełny tekst z przyciskiem
    /// kopiowania (`.result`) i dopiero po chwili znika.
    ///
    /// `SessionController` po każdej wypowiedzi przechodzi `.done` -> `.idle`
    /// DWOMA kolejnymi, natychmiastowymi przejściami — `.idle` NIE MOŻE kasować
    /// timera schowania, który dopiero co ustawił `.done`, inaczej karta wyniku
    /// znika w tej samej klatce, w której się pojawia.
    private func updatePill(for state: SessionController.State) {
        // Agent „na skrót”: karta zostaje, dyktowanie zmienia tylko jej stan.
        if live.isRunning, !live.isListening {
            switch state {
            case .arming, .listening:
                pillHideWorkItem?.cancel()
                live.pushToTalkBegan()
                pillController.model.phase = .assistant
                pillController.show()
                return
            case .finalizing:
                live.pushToTalkFinalizing()
                return
            case .done:
                live.pushToTalkEnded()
                return
            case .idle:
                return
            case .error:
                break
            }
        }
        // Rozmowa z asystentem: karta zostaje na ekranie, dyktowanie zmienia
        // tylko jej stopkę (fala w trakcie mówienia, „Myślę” po puszczeniu).
        if assistant.isConversationActive || (sessionController?.nextUtteranceForAssistant ?? false) {
            switch state {
            case .arming, .listening:
                pillHideWorkItem?.cancel()
                if !assistant.isConversationActive { assistant.open() }
                assistant.userStartedSpeaking()
                pillController.model.phase = .assistant
                pillController.show()
                return
            case .finalizing:
                assistant.model.status = .thinking
                return
            case .done, .idle:
                return
            case .error:
                break
            }
        }
        switch state {
        case .arming:
            pillHideWorkItem?.cancel()
            assistant.userStartedSpeaking()
            pillController.model.audioLevel = 0
            pillController.model.liveText = ""
            pillController.model.phase = .arming
            pillController.model.armTrigger += 1
            pillController.show()
        case .listening:
            pillHideWorkItem?.cancel()
            pillController.model.microphoneNote = sharedAudioCapture?.activeDeviceName != nil ? "mikrofon Maca" : nil
            pillController.model.phase = pillController.model.liveText.isEmpty ? .listening : .transcribing
        case .finalizing:
            pillHideWorkItem?.cancel()
            pillController.model.phase = .finalizing
        case .done:
            pillHideWorkItem?.cancel()
            // Wypowiedź poszła do asystenta — on pokazuje swoją kartę.
            if assistant.isConversationActive { return }
            guard !lastFullText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                // Nic nie rozpoznano (stuknięcie skrótu, cisza) — po prostu znikamy.
                hidePill()
                return
            }
            let injected = sessionController?.lastInjectionSucceeded ?? true
            if injected {
                // Wispr-owo: krótkie potwierdzenie, bez karty z tekstem, który
                // i tak już stoi w polu.
                pillController.model.phase = .inserted
                pillController.show()
                schedulePillHide(after: PillWindowController.confirmationDuration)
            } else {
                pillController.model.resultText = lastFullText
                pillController.model.phase = .result
                pillController.show()
                schedulePillHide(after: 10)
            }
        case .idle:
            // `.idle` prosto z nagrywania = anulowanie Escape.
            switch pillController.model.phase {
            case .arming, .listening, .transcribing:
                pillHideWorkItem?.cancel()
                hidePill()
            default:
                break
            }
        case .error(let reason):
            pillHideWorkItem?.cancel()
            dictationLatch?.reset()
            pillController.model.phase = .error(reason: reason)
            pillController.show()
            schedulePillHide(after: 3.5)
        }
    }

    private func hidePill() {
        // Karta agenta na żywo wraca po każdym dyktowaniu, zamiast znikać.
        if live.model.isActive {
            pillController.model.liveText = ""
            pillController.model.resultText = ""
            pillController.model.phase = .assistant
            pillController.show()
            return
        }
        pillController.hide()
        pillController.model.phase = .idle
        pillController.model.liveText = ""
        pillController.model.resultText = ""
    }

    private func schedulePillHide(after seconds: Double) {
        pillHideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !assistant.isConversationActive else { return }
            hidePill()
        }
        pillHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func updateIcon(for state: SessionController.State) {
        dictateItem.title = state == .listening ? "Zakończ dyktowanie" : "Rozpocznij dyktowanie"
        dictateItem.isHidden = state == .arming || state == .finalizing
        cancelItem.isHidden = state != .listening
        let symbolName: String
        switch state {
        case .idle, .done: symbolName = "mic"
        case .arming, .listening: symbolName = "mic.fill"
        case .finalizing: symbolName = "mic.badge.plus"
        case .error: symbolName = "mic.slash"
        }
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "VoiceFlow")
        image?.isTemplate = true
        statusItem?.button?.image = image
    }
}
