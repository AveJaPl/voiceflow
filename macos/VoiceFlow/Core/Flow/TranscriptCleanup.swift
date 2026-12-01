import Foundation

/// Deterministyczne sprzątanie transkryptu: działa zawsze, także bez sieci i
/// bez LLM. Wygładzanie Claude'em (`TextPolisher`) robi resztę.
enum TranscriptCleanup {
    /// Wtrącenia-dźwięki. Lista jawna zamiast wzorca „dowolne litery m/y/e/h/u”,
    /// bo tamten zjadał prawdziwe słowa: „mu”, „my”, „hej” (zmierzone na
    /// `Formatter.elongatedFillerPattern`).
    static let hesitationPattern =
        "(?i)(?<![\\p{L}])(?:y{2,}|e{2,}|m{2,}|a{3,}|h+m+|e+h*m+|y+h*m+|u+h+m*|u+m+|ekhm|eh|yh)(?![\\p{L}])[,.…]*"

    /// Usuwa „yyy”, „eee”, „mmm”, „hmm”, „ehm” itd. razem z przecinkiem, który
    /// ASR zwykle stawia po nich, i sprząta podwójne spacje.
    static func removeHesitations(_ text: String) -> String {
        let removed = text.replacingOccurrences(of: hesitationPattern, with: "", options: .regularExpression)
        return tidySpacing(removed)
    }

    /// Znaczniki dźwięków od whispera: „[muzyka]”, „[typanie]”, „(śmiech)”.
    static func removeSoundTags(_ text: String) -> String {
        let removed = text
            .replacingOccurrences(of: "\\[[^\\]]{1,60}\\]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\((?:muzyka|śmiech|szum|cisza|music|laughs?|applause)\\)", with: "",
                                  options: [.regularExpression, .caseInsensitive])
        return tidySpacing(removed)
    }

    /// Cały tekst to śmieć (same znaczniki albo zmyślone pożegnanie z ciszy).
    static func isJunk(_ text: String) -> Bool {
        let withoutTags = removeSoundTags(text)
        if withoutTags.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).isEmpty { return true }
        return HallucinationFilter.farewells.contains(HallucinationFilter.normalize(withoutTags))
    }

    /// Powtórzone słowo tuż po sobie („do do obu”, „że że”) — typowe przy
    /// zacięciu w mowie. Zostawia celowe powtórzenia z przecinkiem („nie, nie”).
    static func collapseStutter(_ text: String) -> String {
        tidySpacing(text.replacingOccurrences(of: "(?i)\\b(\\p{L}+)(\\s+\\1\\b)+", with: "$1", options: .regularExpression))
    }

    static func tidySpacing(_ text: String) -> String {
        var result = text.replacingOccurrences(of: "[ \\t]{2,}", with: " ", options: .regularExpression)
        result = result.replacingOccurrences(of: " +([,.!?;:])", with: "$1", options: .regularExpression)
        result = result.replacingOccurrences(of: "([,;:]){2,}", with: "$1", options: .regularExpression)
        result = result.replacingOccurrences(of: "^[\\s,;:.]+", with: "", options: .regularExpression)
        return result.trimmingCharacters(in: .whitespaces)
    }

    /// Pełne czyszczenie bez LLM: znaczniki, wtrącenia, zacięcia.
    static func basic(_ text: String) -> String {
        collapseStutter(removeHesitations(removeSoundTags(text)))
    }
}

/// Komendy wypowiadane w treści dyktowania.
enum DictationCommands {
    /// Frazy, które na POCZĄTKU wypowiedzi przełączają ją do asystenta zamiast
    /// wklejać. Celowo bez gołego „komenda”: to słowo pada w zwykłych zdaniach
    /// („komenda git push nie działa”).
    static let assistantPrefixes: [String] = [
        "voice command", "voicecommand", "voice commands", "wojs komand", "wojs komend", "wois komand",
        "hej flow", "hey flow", "hejflow", "okej flow", "ok flow",
        "hej asystencie", "asystencie", "hej asystent", "hey assistant",
    ]

    /// Jeśli wypowiedź zaczyna się od frazy asystenta, zwraca resztę polecenia
    /// (może być pusta: „voice command” samo = otwórz rozmowę).
    static func assistantCommand(in text: String) -> String? {
        let normalizedFull = HallucinationFilter.normalize(text)
        for prefix in assistantPrefixes.sorted(by: { $0.count > $1.count }) {
            guard normalizedFull == prefix || normalizedFull.hasPrefix(prefix + " ") else { continue }
            // Odcinamy w ORYGINALNYM tekście tyle słów, ile ma prefiks.
            let wordCount = prefix.split(separator: " ").count
            let words = text.split(whereSeparator: { $0.isWhitespace })
            let rest = words.dropFirst(wordCount).joined(separator: " ")
            return rest.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        }
        return nil
    }

    /// Tylko jednoznaczna fraza sterująca. Gołe „enter” na końcu zdania
    /// („zatwierdza się klawiszem Enter.”) nie może wysyłać wiadomości.
    static let enterPattern = "(?i)[\\s,;:.…-]*\\b(?:naciśnij|nacisnij|wciśnij|wcisnij|press)\\s+enter[\\s.!…]*$"

    /// „…, naciśnij enter.” na końcu: zwraca tekst bez komendy (z zachowanym
    /// formatowaniem — akapity i listy zostają) i `true`, a aplikacja po
    /// wklejeniu naciska Return.
    static func stripPressEnter(_ text: String) -> (text: String, pressEnter: Bool) {
        guard let range = text.range(of: enterPattern, options: .regularExpression) else {
            return (text.trimmingCharacters(in: .whitespacesAndNewlines), false)
        }
        var rest = String(text[..<range.lowerBound])
        while let last = rest.last, last.isWhitespace || ",;:".contains(last) { rest.removeLast() }
        if !rest.isEmpty, let last = rest.last, !".!?…".contains(last), !rest.hasSuffix("\n") { rest += "." }
        return (rest, true)
    }

    /// Czy początek hipotezy może być frazą asystenta (całą albo jej początkiem).
    static func mayBeAssistantPrefix(_ text: String) -> Bool {
        let normalized = HallucinationFilter.normalize(text)
        guard !normalized.isEmpty else { return false }
        return assistantPrefixes.contains { prefix in
            prefix.hasPrefix(normalized) || normalized == prefix || normalized.hasPrefix(prefix + " ")
        }
    }
}
