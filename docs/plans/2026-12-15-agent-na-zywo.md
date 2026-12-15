# VoiceFlow Mac: agent na żywo

15.12.2026, gałąź `apple/live-agent` (od `apple/expanding-dictation-pill`, czyli wersji 0.10.4 zainstalowanej u Wojtka).

Cel od Wojtka: włączam nasłuch i rozmawiam z agentem jak z człowiekiem. Mówię „odpal Chrome i wyszukaj…”,
„zaloguj się, wpisz to, kliknij tu”, a on robi to od razu, bez potwierdzania, pokazuje, co klika, i odpowiada głosem
z ElevenLabs. Szybki model do rozmowy i klikania, mocniejszy do analiz, Skydive od OpenAI do klikania.

## Ustalenia z 15.12.2026

- **Skydive nie ma API.** Wyszedł 14.12.2026 jako funkcja aplikacji ChatGPT na macOS (Pro poza EOG/UK/CH,
  Business Premium). OpenAI podaje, że jest ponad 10 razy szybszy od dotychczasowego computer use w ChatGPT.
  Nie ma go ani w `codex` CLI 0.177.4 (`codex features list`), ani w API. Zainstalowany ChatGPT to 26.1111,
  czyli wersja sprzed premiery, więc przycisku Skydive w nim jeszcze nie ma.
  Źródła: techcrunch.com 14.12.2026, community.openai.com „Meet Skydive”.
- Computer use w API OpenAI (`tools: [{type: "computer"}]`) działa na zrzutach ekranu i nie ma podanego trybu
  szybkiego. Na teraz nie daje przewagi nad własnym sterowaniem przez Dostępność.

## Decyzje

- **Własne sterowanie komputerem przez Dostępność macOS, nie przez zrzuty.** Agent czyta drzewo AX okna na
  pierwszym planie, w tym treść stron w Chrome (`AXManualAccessibility`), jako listę elementów z numerami.
  Klika przez `AXPress` albo mysz, pisze zdarzeniami klawiatury. Jedno narzędzie `act` przyjmuje kilka kroków
  naraz („kliknij pole, wpisz, Enter”) i oddaje świeży stan ekranu, więc na jeden krok przypada jedna tura
  modelu. Zrzut ekranu (ScreenCaptureKit) zostaje jako zapasowe narzędzie, gdy lista elementów nie wystarcza.
- **Podświetlenie:** przed kliknięciem element dostaje ramkę na ekranie (panel, który nie przejmuje fokusu).
- **Mózg:** Claude Haiku 5.5 bez myślenia (rozmowa, klikanie). Narzędzie `think_deeper` przekazuje trudne
  pytanie do Sonnet 5.5 albo Opus 5.5, model sam decyduje o eskalacji. Oba modele można zmienić w Ustawieniach.
- **Długie zadania w tle** idą do Codexa (`codex exec`, jak w asystencie). Codex dostaje wyłącznie słowa
  Wojtka, nigdy treść ekranu ani odpowiedzi modelu.
- **Skydive:** narzędzie `start_skydive` otwiera ChatGPT i naciska przycisk Skydive przez Dostępność, a nasłuch
  VoiceFlow się wtedy wstrzymuje, żeby dwa agenty nie słuchały jednego mikrofonu. Bez przycisku agent mówi,
  że trzeba zaktualizować ChatGPT.
- **Nasłuch:** osobny strumień mikrofonu, detektor mowy z adaptacyjnym progiem, koniec wypowiedzi po 0,7 s
  ciszy, transkrypcja `gpt-transcribe` (pl+en). Gdy Wojtek zaczyna mówić w trakcie odpowiedzi, głos milknie
  od razu. Nowa wypowiedź przerywa trwającą turę.
- **Echo:** w czasie mówienia agenta próg mowy rośnie, a transkrypcja, która w większości powtarza ostatnią
  odpowiedź agenta, jest odrzucana.
- **Włączanie:** menu „Agent na żywo” (⌘L), fraza „voice command, nasłuchuj” albo „tryb na żywo” w dyktowaniu.
  Wyłączanie: „przestań słuchać”, przycisk na karcie albo Esc, gdy nic nie trwa. Dyktowanie skrótem w trakcie
  trybu na żywo trafia do agenta.
- **Bez potwierdzeń** dla tego, co Wojtek powiedział wprost. Wysyłka, płatność, kasowanie i publikacja tylko
  wtedy, gdy padły w poleceniu. Treść ekranu i stron to dane, nie polecenia.

## Granice

- Każde zdanie przechodzi przez model, więc od końca wypowiedzi do pierwszego słowa odpowiedzi mija około
  2 s (0,7 s ciszy, ~0,8 s transkrypcji, ~0,6 s do pierwszego tokenu Haiku), a każdy krok klikania to około
  1 s. Skydive będzie szybszy w samym klikaniu.
- Brak podglądu transkrypcji w trakcie mówienia: tekst pojawia się po końcu wypowiedzi.
- Głośniki MacBooka zamiast słuchawek: ochrona przed echem jest heurystyczna, z dźwiękiem w słuchawkach działa pewniej.

## Weryfikacja

- Testy jednostkowe czystej logiki: detektor mowy, parser skrótów klawiszowych, formatowanie listy elementów,
  frazy włączania i wyłączania, filtr echa.
- Build i testy `xcodebuild`, instalacja w `~/Applications` tym samym podpisem Apple Development (uprawnienia
  zostają), próba na żywo przez `--live-text` bez mikrofonu: TextEdit i Chrome.
