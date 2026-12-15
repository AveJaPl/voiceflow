import Foundation

/// Rozpoznawanie wypowiedzi agenta na żywo lokalnie (whisper.cpp na Metalu),
/// bez API. Ten sam model, który Wojtek wybrał do dyktowania. Własny kontekst
/// ładowany przy włączeniu nasłuchu i zwalniany przy wyłączeniu; wszystkie
/// wywołania whispera idą przez jedną kolejkę, bo kontekst nie jest
/// bezpieczny wątkowo.
final class LiveLocalTranscriber: @unchecked Sendable {
    private let queue = DispatchQueue(label: "pl.programo.voiceflow.live.whisper", qos: .userInitiated)
    private var context: WhisperContext?

    var isLoaded: Bool { queue.sync { context != nil } }

    func load() async throws {
        guard !isLoaded else { return }
        let url = try await WhisperModelProvisioner.ensureModelAvailable(.current())
        let loaded = try await Task.detached(priority: .userInitiated) { try WhisperContext.load(modelPath: url.path) }.value
        queue.sync { context = loaded }
        DebugLog.write("Live", "whisper do nasłuchu załadowany: \(url.lastPathComponent)")
    }

    func unload() {
        queue.async { [weak self] in self?.context = nil }
    }

    func transcribe(_ samples: [Float], prompt: String) async -> String {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let context = self?.context else { continuation.resume(returning: ""); return }
                let raw = context.transcribeFull(samples: samples, language: "pl", initialPrompt: prompt, beamSize: 1)
                continuation.resume(returning: Self.clean(raw))
            }
        }
    }

    /// Whisper dopisuje na szumie „[muzyka]”, „(śmiech)” i podobne — to nie polecenia.
    static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: "\\[[^\\]]*\\]|\\([^)]*\\)|\\*[^*]*\\*", with: "", options: .regularExpression)
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
