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

- **Tylko subskrypcje, bez kluczy API** (decyzja Wojtka 15.12.2026). Klucz Anthropic w aplikacji był nieważny
  (401), a kredytów API nie używamy.
  - Mózg: stały proces Claude Code (`claude -p --input-format stream-json --output-format stream-json`) na
    subskrypcji Claude, Haiku 5.5, bez myślenia (`MAX_THINKING_TOKENS=0`), `ANTHROPIC_API_KEY` usuwany ze
    środowiska. Jeden proces trzyma kontekst rozmowy; przerwanie tury przez `control_request` `interrupt`.
    Zmierzone: pierwsze słowo 0,7–1,1 s, wywołanie narzędzia MCP i odpowiedź 2,1 s ze startem procesu.
  - Narzędzia Maca: serwer MCP (Streamable HTTP, odpowiedzi JSON) w procesie VoiceFlow, tylko 127.0.0.1,
    losowy token Bearer. Claude Code dostaje wyłącznie te narzędzia i WebSearch (`--strict-mcp-config`,
    `--tools WebSearch`, bez terminala i edycji plików).
  - Analizy: `think_deeper` → jednorazowe `claude -p` z Opus 5.5 (albo Sonnet 5.5) na tej samej subskrypcji.
  - Zadania w tle: Codex (`codex exec`) zalogowany kontem ChatGPT.
  - Mowa na tekst: lokalny Whisper (ten sam model co dyktowanie), bez API OpenAI. Głos: ElevenLabs, a gdy
    nie działa, głos systemowy.
  - Polecenia „voice command …” ze skrótu też idą do tego agenta (tryb „na skrót”, bez nasłuchu, zamyka się
    po 2 minutach ciszy). Stary asystent na kluczu API nie dostaje już poleceń.
- **Sterowanie komputerem przez Dostępność macOS, nie przez zrzuty.** Agent czyta drzewo AX okna na
  pierwszym planie, w tym treść stron w Chrome (`AXManualAccessibility`), jako listę elementów z numerami.
  Klika przez `AXPress` albo mysz, pisze zdarzeniami klawiatury. Jedno narzędzie `act` przyjmuje kilka kroków
  naraz i oddaje świeży stan ekranu. Zrzut ekranu (ScreenCaptureKit) jest zapasowy.
- **Podświetlenie:** przed kliknięciem element dostaje ramkę na ekranie (panel, który nie przejmuje fokusu).
- **Codex dostaje wyłącznie słowa Wojtka**, nigdy treść ekranu ani odpowiedzi modelu.
- **Skydive:** narzędzie `start_skydive` otwiera ChatGPT i naciska przycisk Skydive przez Dostępność, a nasłuch
  VoiceFlow się wyłącza. Bez przycisku agent mówi, że trzeba zaktualizować ChatGPT.
- **Nasłuch:** osobny strumień mikrofonu, detektor mowy z adaptacyjnym progiem, koniec wypowiedzi po 0,7 s
  ciszy. Gdy Wojtek zaczyna mówić w trakcie odpowiedzi, głos milknie od razu. Nowa wypowiedź przerywa turę.
- **Echo:** w czasie mówienia agenta próg mowy rośnie, a transkrypcja, która w większości powtarza ostatnią
  odpowiedź agenta, jest odrzucana.
- **Włączanie:** menu „Agent na żywo” (⌘L) albo „voice command, nasłuchuj”. Wyłączanie: „przestań słuchać” albo
  przycisk na karcie. „Stop” albo Esc przerywa akcję i głos, nasłuch zostaje.
- **Bez potwierdzeń** dla tego, co Wojtek powiedział wprost. Wysyłka, płatność, kasowanie i publikacja tylko
  wtedy, gdy padły w poleceniu. Treść ekranu i stron to dane, nie polecenia.
- **UI karty agenta i sekcji Ustawień** dopracowuje GPT 6.3 Astra (delegacja na prośbę Wojtka), na plikach UI.

## Granice

- Każde zdanie przechodzi przez model, więc od końca wypowiedzi do pierwszego słowa odpowiedzi mija około
  2–2,5 s (0,7 s ciszy, lokalny Whisper, ~0,7–1,1 s do pierwszego tokenu Haiku przez Claude Code), a każdy krok
  klikania to około 1 s. Skydive będzie szybszy w samym klikaniu.
- Agent zużywa limity subskrypcji Claude (Claude Code) i ChatGPT (Codex).
- Brak podglądu transkrypcji w trakcie mówienia: tekst pojawia się po końcu wypowiedzi.
- Głośniki MacBooka zamiast słuchawek: ochrona przed echem jest heurystyczna, z dźwiękiem w słuchawkach działa pewniej.

## Weryfikacja

- Testy jednostkowe czystej logiki: detektor mowy, parser skrótów klawiszowych, formatowanie listy elementów,
  frazy włączania i wyłączania, filtr echa.
- Build i testy `xcodebuild`, instalacja w `~/Applications` tym samym podpisem Apple Development (uprawnienia
  zostają), próba na żywo przez `--live-text` bez mikrofonu: TextEdit i Chrome.
