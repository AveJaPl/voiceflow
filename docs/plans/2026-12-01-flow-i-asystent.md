# VoiceFlow Mac: dyktowanie jak Wispr Flow i asystent głosowy

1.12.2026, gałąź `apple/voice-agent` (od `apple/2.0`). Cel od Wojtka: dyktowanie ma dorównać Wispr Flow
(szybkość, przecinki, wycinanie „yyy”, pauz i powtórzeń, słownik), pill i aplikacja mają być dopracowane,
a do tego asystent głosowy, który odpowiada głosem, szuka w sieci i steruje komputerem.

## Diagnoza: dlaczego ostatnio działało słabo

Dowody z `~/Library/Logs/VoiceFlow/voiceflow.log` i `history.jsonl` (1.12):

1. `apple/2.0` dodał wybór języka z domyślnym „automatycznym”, a whisper dostaje wtedy `language=auto`.
   Na 55 s dyktowaniu wyszło „[wypowiedź w języku rosyjskim] [wypowiedź w języku rosyjskim]”.
2. Domyślnym wejściem są AirPods Pro po Bluetooth (24 kHz, tryb rozmów). Wszystkie słabe wpisy powstały przy nich.
3. Model `small-q5_1` z beam 5 i długie dyktowania cięte na kawałki po 25 s bez kontekstu przecinków.

## Pomiary, na których stoją decyzje

Nagrania Wojtka z rolek (Mad Dog, `IMG_7041/7045/7050`, kawałki 25 s, 16 kHz):

| Silnik | Czas na 25 s | Uwagi |
| --- | --- | --- |
| `gpt-transcribe` + `keywords` + `languages[pl,en]` | 0,9–2,6 s | najlepsza interpunkcja, pusty wynik na ciszy |
| whisper `large-v3-turbo-q5` greedy, lokalnie | 2,0–6,0 s | brak przecinków, „I'm going to go ahead” na ciszy |
| whisper `small-q5_1` beam 5, lokalnie | 0,8–3,5 s | „[typanie]”, „[dźwięk zespołu]” na ciszy |

Model wygładzający (8 surowych dyktowań z historii, ten sam prompt): Claude Haiku 5.5 mediana 1,37 s,
`gpt-5.4-mini` 1,65 s, `gpt-5.4-nano` 2,15 s, `gpt-6.1-terra` 4,9 s. Haiku najlepiej wycina „generalnie”,
powtórzenia i poprawia interpunkcję, ale zamienia czasem słowa na synonimy, więc prompt zakazuje zmiany doboru słów.

Jev (`jev-1.13.0`, TypeSafe) jako router intencji: 0,24–0,35 s, 5/5 trafnych klas na polskich komendach.
`codex exec` (gpt-6.1-sol, effort low): ~6 s do pierwszej odpowiedzi. Haiku 5.5 + `web_search_20260209`: ~6 s.

## Decyzje

### Dyktowanie (tryb „Flow”)

- Nowy silnik `CloudSpeechEngine`: OpenAI `gpt-transcribe`, `languages`, `keywords` = słownik, `prompt` = aplikacja docelowa.
  Długie dyktowanie jest cięte w pauzach (najcichsze 200 ms po ≥ 12 s) i wysyłane w tle w trakcie mówienia,
  więc po puszczeniu klawisza liczy się tylko ogon. Awaria lub timeout → lokalny whisper z tego samego audio.
- `TextPolisher`: Claude Haiku 5.5 (bez myślenia, effort low), konserwatywny prompt: fillery, powtórzenia,
  autopoprawki („w piątek, nie, w sobotę”), interpunkcja, pisownia ze słownika, listy, komendy „nowa linia”.
  Timeout 3 s → tekst z ASR po deterministycznym czyszczeniu. Krótkie wypowiedzi (< 4 słowa) bez LLM.
- Deterministyczne wycinanie „yyy/eee/mmm/hmm” w `Formatter` (działa też przy silniku lokalnym).
- Język „automatyczny” dla whispera = polski (whisper nie zgaduje). Chmura dostaje `languages: [pl, en]`.
- Mikrofon: ustawienie „Wbudowany, gdy podłączone są słuchawki Bluetooth” (domyślnie włączone). Świeży `AVAudioEngine`
  na każde nagranie z urządzeniem ustawionym przed odczytem formatu. Przy okazji AirPods nie przechodzą w tryb rozmów.
- Klucze API w Keychainie aplikacji (Ustawienia → Klucze API), import jednorazowy przez `defaults` jak token konta.

### Asystent

- Wyzwalanie: wypowiedź zaczynająca się od „voice command”, „komenda” lub „asystencie”, osobny skrót
  (konfigurowalny modyfikator) i pozycja w menu. Kolejne przytrzymanie skrótu w ciągu 2 min kontynuuje rozmowę.
- Router: Jev klasyfikuje wypowiedź na `computer_task / web_question / knowledge_question / quick_action / edit_selection`.
  Niska pewność lub brak klucza → decyduje Claude przez tool use.
- Mózg: Claude (domyślnie Haiku 5.5, do wyboru Sonnet 5.5 / Opus 5.5), Messages API po HTTP (Swift nie ma SDK).
  Narzędzia: `web_search` (serwerowe), `open_application`, `open_url`, `media_control`, `set_volume`, `computer_task`.
- Wykonawca komputera: `codex exec --json` (gpt-6.1-sol, effort low, konfigurowalne) w katalogu
  `~/Library/Application Support/VoiceFlow/agent-workspace`, z MCP `computer-use` i Chrome z `~/.codex/config.toml`.
  Postęp z ramek JSON w pillu, kontynuacja przez `codex exec resume <thread>`, anulowanie Escape.
- Edycja zaznaczenia (jak „Command Mode” Flow): jeśli w aplikacji jest zaznaczony tekst, polecenie głosowe go przerabia.
- Głos: ElevenLabs (`eleven_flash_v2_5`, strumień PCM), awaryjnie OpenAI `gpt-4o-mini-tts`, na końcu głos systemowy.
  Wciśnięcie skrótu w trakcie mówienia ucina odpowiedź.

### UI

- Pill: kompaktowa kapsuła (fala + kropka nagrywania), stan przetwarzania, krótki „zrobione” po wklejeniu;
  karta z „Kopiuj” tylko gdy wklejenie się nie udało. Tryb asystenta: karta z pytaniem, odpowiedzią, etapem Codexa i Stop.
- Okno: strona „Asystent” (historia rozmów), w Ustawieniach sekcje Transkrypcja, Asystent i Klucze API.

## Granice i weryfikacja

- Prywatność: przy silniku chmurowym audio i tekst idą do OpenAI/Anthropic. To opcja z opisem w Ustawieniach.
  Silnik lokalny zostaje bez zmian i działa bez kluczy.
- Testy jednostkowe dla czystej logiki (detekcja prefiksu, fillery, parser ramek Codexa, cięcie kawałków, router).
- Build + testy `xcodebuild`, pomiar end-to-end na nagraniach z Mad Doga przez tryb testowy bez mikrofonu.
- Instalacja na Macu Wojtka podpisem Developer ID (`tools/release-mac.sh`), żeby nie zgubić uprawnień TCC.
  Publikacja wydania na GitHubie dopiero po odbiorze.
