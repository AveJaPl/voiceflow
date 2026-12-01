import Foundation

/// Minimalny klient Claude Messages API po HTTP. Swift nie ma oficjalnego SDK
/// Anthropic, więc mówimy bezpośrednio z `POST /v1/messages` (wersja API
/// `2026-10-21`). Bloki treści trzymamy jako surowe słowniki JSON: odpowiedź
/// asystenta (z `tool_use`, wynikami wyszukiwania i ewentualnymi blokami
/// myślenia) wraca w następnym żądaniu BEZ ZMIAN, tak jak wymaga API.
struct AnthropicClient {
    typealias Block = [String: Any]

    struct Response {
        var content: [Block]
        var stopReason: String?

        var text: String {
            content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined()
        }

        var toolUses: [(id: String, name: String, input: [String: Any])] {
            content.compactMap { block in
                guard block["type"] as? String == "tool_use",
                      let id = block["id"] as? String, let name = block["name"] as? String else { return nil }
                return (id, name, block["input"] as? [String: Any] ?? [:])
            }
        }
    }

    enum StreamEvent {
        case textDelta(String)
        /// Model zaczął używać narzędzia (także serwerowego, np. `web_search`).
        case toolStarted(name: String)
    }

    enum ClientError: LocalizedError {
        case missingKey
        case http(Int, String)
        case invalidResponse
        case refusal

        var errorDescription: String? {
            switch self {
            case .missingKey: "Brak klucza Anthropic (Ustawienia → Klucze API)."
            case .http(let code, let message): "Claude HTTP \(code): \(message)"
            case .invalidResponse: "Claude zwrócił nieoczekiwaną odpowiedź."
            case .refusal: "Claude odmówił odpowiedzi."
            }
        }
    }

    static let apiVersion = "2026-10-21"
    static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!

    var apiKey: () -> String? = { APIKeys.shared.key(.anthropic) }
    var session: URLSession = .shared

    /// Treść żądania. Krótkie zadania bez narzędzi (wygładzanie) idą bez
    /// myślenia: Haiku 5.5 przyjmuje `disabled`, Sonnet 5.5 `between_tools`,
    /// Opus 5.5 nie pozwala wyłączyć myślenia, więc tam steruje tylko `effort`.
    static func requestBody(
        model: String, system: String, messages: [Block], maxTokens: Int,
        effort: String?, tools: [Block], stream: Bool
    ) -> Block {
        var body: Block = [
            "model": model,
            "max_tokens": maxTokens,
            "system": system,
            "messages": messages,
        ]
        if let effort { body["output_config"] = ["effort": effort] }
        // Głos i krótkie zadania: bez myślenia, bo każda sekunda do
        // pierwszego słowa jest słyszalna (Haiku z myśleniem i narzędziami:
        // 3,6 s do pierwszego tokenu na prostym pytaniu, zmierzone 1.12.2026).
        if model.contains("haiku") {
            body["thinking"] = ["type": "disabled"]
        } else if model.contains("sonnet") {
            // Sonnet 5.5 odrzuca `disabled`; `between_tools` wyłącza myślenie
            // przy effort ≤ high.
            body["thinking"] = ["type": "between_tools"]
        }
        if !tools.isEmpty { body["tools"] = tools }
        if stream { body["stream"] = true }
        return body
    }

    private func makeRequest(_ body: Block, timeout: TimeInterval) throws -> URLRequest {
        guard let key = apiKey(), !key.isEmpty else { throw ClientError.missingKey }
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// Jedno żądanie bez strumienia — do krótkich zadań (wygładzanie tekstu).
    func complete(
        model: String, system: String, messages: [Block], maxTokens: Int = 4_000,
        effort: String? = "low", tools: [Block] = [], timeout: TimeInterval = 30
    ) async throws -> Response {
        let body = Self.requestBody(model: model, system: system, messages: messages, maxTokens: maxTokens,
                                    effort: effort, tools: tools, stream: false)
        let (data, response) = try await session.data(for: try makeRequest(body, timeout: timeout))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else { throw ClientError.http(status, Self.errorMessage(data)) }
        guard let object = try JSONSerialization.jsonObject(with: data) as? Block,
              let content = object["content"] as? [Block] else { throw ClientError.invalidResponse }
        let stop = object["stop_reason"] as? String
        if stop == "refusal" { throw ClientError.refusal }
        return Response(content: content, stopReason: stop)
    }

    /// Strumień SSE: tekst idzie do `onEvent` od razu (asystent zaczyna mówić
    /// po pierwszym zdaniu), a na końcu wraca pełna lista bloków do historii.
    func stream(
        model: String, system: String, messages: [Block], maxTokens: Int = 8_000,
        effort: String? = "low", tools: [Block] = [], timeout: TimeInterval = 90,
        onEvent: @escaping @MainActor (StreamEvent) -> Void
    ) async throws -> Response {
        let body = Self.requestBody(model: model, system: system, messages: messages, maxTokens: maxTokens,
                                    effort: effort, tools: tools, stream: true)
        let (bytes, response) = try await session.bytes(for: try makeRequest(body, timeout: timeout))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            var collected = Data()
            for try await byte in bytes { collected.append(byte); if collected.count > 4_000 { break } }
            throw ClientError.http(status, Self.errorMessage(collected))
        }
        var assembler = StreamAssembler()
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let data = payload.data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? Block else { continue }
            // Po kolei, na głównym wątku: tekst trafia do głosu w tej samej
            // kolejności, w jakiej przyszedł.
            if let emitted = assembler.consume(event) { await onEvent(emitted) }
        }
        if assembler.stopReason == "refusal" { throw ClientError.refusal }
        if let error = assembler.error { throw ClientError.http(0, error) }
        return Response(content: assembler.finishedBlocks(), stopReason: assembler.stopReason)
    }

    static func errorMessage(_ data: Data) -> String {
        if let object = try? JSONSerialization.jsonObject(with: data) as? Block,
           let error = object["error"] as? Block, let message = error["message"] as? String {
            return message
        }
        return String(decoding: data.prefix(300), as: UTF8.self)
    }
}

/// Składa bloki treści ze zdarzeń SSE. Wydzielone jako czysta struktura, żeby
/// dało się ją przetestować na nagranych zdarzeniach bez sieci.
struct StreamAssembler {
    private var blocks: [Int: AnthropicClient.Block] = [:]
    private var partialJSON: [Int: String] = [:]
    private(set) var stopReason: String?
    private(set) var error: String?

    mutating func consume(_ event: AnthropicClient.Block) -> AnthropicClient.StreamEvent? {
        switch event["type"] as? String {
        case "content_block_start":
            guard let index = event["index"] as? Int, var block = event["content_block"] as? AnthropicClient.Block else { return nil }
            let type = block["type"] as? String
            if type == "tool_use" || type == "server_tool_use" {
                // Wejście narzędzia przychodzi kawałkami w `input_json_delta`.
                partialJSON[index] = ""
                block["input"] = block["input"] ?? [String: Any]()
            }
            blocks[index] = block
            if type == "tool_use" || type == "server_tool_use", let name = block["name"] as? String {
                return .toolStarted(name: name)
            }
            // Tekst z cytatami po wyszukiwaniu przychodzi CAŁY w
            // `content_block_start`, bez `text_delta` (zmierzone 1.12.2026:
            // odpowiedź o pogodzie nie trafiała ani na kartę, ani do głosu).
            if type == "text", let text = block["text"] as? String, !text.isEmpty {
                return .textDelta(text)
            }
        case "content_block_delta":
            guard let index = event["index"] as? Int, let delta = event["delta"] as? AnthropicClient.Block else { return nil }
            // Kopia lokalna zamiast `blocks[index]?[...] = blocks[index]?[...] + …`:
            // odczyt i zapis tego samego słownika w jednym wyrażeniu łamie
            // wyłączny dostęp w Swifcie (błąd kompilacji „overlapping accesses”).
            var block = blocks[index] ?? [:]
            var emitted: AnthropicClient.StreamEvent?
            switch delta["type"] as? String {
            case "text_delta":
                let piece = delta["text"] as? String ?? ""
                block["text"] = (block["text"] as? String ?? "") + piece
                if !piece.isEmpty { emitted = .textDelta(piece) }
            case "input_json_delta":
                partialJSON[index, default: ""] += delta["partial_json"] as? String ?? ""
            case "thinking_delta":
                block["thinking"] = (block["thinking"] as? String ?? "") + (delta["thinking"] as? String ?? "")
            case "signature_delta":
                block["signature"] = (block["signature"] as? String ?? "") + (delta["signature"] as? String ?? "")
            case "citations_delta":
                if let citation = delta["citation"] {
                    var citations = block["citations"] as? [Any] ?? []
                    citations.append(citation)
                    block["citations"] = citations
                }
            default:
                break
            }
            blocks[index] = block
            return emitted
        case "content_block_stop":
            guard let index = event["index"] as? Int else { return nil }
            if let json = partialJSON.removeValue(forKey: index) {
                let parsed = json.isEmpty ? [:] : ((try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? AnthropicClient.Block ?? [:])
                var block = blocks[index] ?? [:]
                block["input"] = parsed
                blocks[index] = block
            }
        case "message_delta":
            if let delta = event["delta"] as? AnthropicClient.Block, let stop = delta["stop_reason"] as? String {
                stopReason = stop
            }
        case "error":
            error = ((event["error"] as? AnthropicClient.Block)?["message"] as? String) ?? "błąd strumienia"
        default:
            break
        }
        return nil
    }

    func finishedBlocks() -> [AnthropicClient.Block] {
        blocks.keys.sorted().compactMap { blocks[$0] }
    }
}
