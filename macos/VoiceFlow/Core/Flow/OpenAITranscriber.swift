import Foundation

/// OpenAI `gpt-transcribe` (`POST /v1/audio/transcriptions`). Model przyjmuje
/// trzy rodzaje kontekstu: `prompt` (o czym jest nagranie), `keywords`
/// (słownik użytkownika jako podpowiedzi, nie wymuszenie) i `languages`
/// (lista spodziewanych języków; zastępuje pojedyncze `language`).
/// Źródło: developers.openai.com/api/docs/guides/speech-to-text, stan 1.12.2026.
///
/// Zmierzone na nagraniach Wojtka (25 s, 16 kHz): 0,9–2,6 s, interpunkcja
/// poprawna, cisza zwraca pusty tekst zamiast „[typanie]” jak whisper.
struct OpenAITranscriber {
    static let endpoint = URL(string: "https://api.openai.com/v1/audio/transcriptions")!
    static let model = "gpt-transcribe"
    /// Limit liczby podpowiedzi — długa lista rozmywa sygnał i wydłuża żądanie.
    static let maxKeywords = 100
    static let maxPromptCharacters = 600

    var apiKey: () -> String? = { APIKeys.shared.key(.openAI) }
    var session: URLSession = .shared

    enum TranscriberError: LocalizedError {
        case missingKey
        case http(Int, String)
        case invalidResponse

        var errorDescription: String? {
            switch self {
            case .missingKey: "Brak klucza OpenAI (Ustawienia → Klucze API)."
            case .http(let code, let message): "OpenAI HTTP \(code): \(message)"
            case .invalidResponse: "OpenAI zwrócił odpowiedź bez tekstu."
            }
        }
    }

    /// API odrzuca CAŁE żądanie, gdy podpowiedź zawiera `<`, `>` albo znak
    /// nowej linii, więc czyścimy je tutaj, a nie liczymy na Ustawienia.
    static func sanitizedKeywords(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for term in raw {
            let cleaned = term
                .replacingOccurrences(of: "<", with: "")
                .replacingOccurrences(of: ">", with: "")
                .components(separatedBy: .newlines).joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
            guard !cleaned.isEmpty, cleaned.count <= 50, seen.insert(cleaned.lowercased()).inserted else { continue }
            result.append(cleaned)
            if result.count == maxKeywords { break }
        }
        return result
    }

    static func multipartBody(boundary: String, wav: Data, languages: [String], keywords: [String], prompt: String) -> Data {
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(contentsOf: Array("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("model", model)
        field("response_format", "json")
        for language in languages { field("languages[]", language) }
        for keyword in sanitizedKeywords(keywords) { field("keywords[]", keyword) }
        let trimmedPrompt = String(prompt.components(separatedBy: .newlines).joined(separator: " ").prefix(maxPromptCharacters))
        if !trimmedPrompt.isEmpty { field("prompt", trimmedPrompt) }
        body.append(contentsOf: Array("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(wav)
        body.append(contentsOf: Array("\r\n--\(boundary)--\r\n".utf8))
        return body
    }

    func transcribe(samples: [Float], languages: [String], keywords: [String], prompt: String, timeout: TimeInterval) async throws -> String {
        guard let key = apiKey(), !key.isEmpty else { throw TranscriberError.missingKey }
        let boundary = "voiceflow-\(UUID().uuidString)"
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.httpBody = Self.multipartBody(
            boundary: boundary, wav: TranscriptionWire.wavData(samples: samples),
            languages: languages, keywords: keywords, prompt: prompt
        )
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            throw TranscriberError.http(status, AnthropicClient.errorMessage(data))
        }
        guard let text = TranscriptionWire.text(fromResponse: data) else { throw TranscriberError.invalidResponse }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
