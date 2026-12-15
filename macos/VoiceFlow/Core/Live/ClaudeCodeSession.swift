import Foundation

/// Stały proces Claude Code (`claude -p`, stream-json na wejściu i wyjściu)
/// jako mózg agenta na żywo. Działa na subskrypcji Claude zalogowanej w CLI —
/// bez klucza API (zmienna `ANTHROPIC_API_KEY` jest usuwana ze środowiska,
/// bo inaczej CLI przełączyłby się na płatne API).
///
/// Jeden proces trzyma kontekst całej rozmowy: kolejna wypowiedź to kolejna
/// linia JSON na stdin, odpowiedź przychodzi strumieniowo (pierwszy token
/// ~0,7–1,1 s, zmierzone 15.12.2026 na Haiku 5.5). Narzędzia Maca dostaje
/// przez `LocalMCPServer`. Przerwanie trwającej tury: `control_request`
/// z `interrupt` (zmierzone: tura kończy się od razu, następna idzie normalnie).
final class ClaudeCodeSession: @unchecked Sendable {
    enum Event: Equatable {
        case text(String)
        case toolStarted(String)
        /// Koniec tury; `interrupted` gdy przerwana przez nas.
        case turnFinished(interrupted: Bool, error: String?)
        case exited(String)
    }

    struct Configuration {
        var model: String
        var systemPrompt: String
        var mcpURL: String
        var mcpToken: String
        var workingDirectory: URL
    }

    var onEvent: (@MainActor (Event) -> Void)?

    private let queue = DispatchQueue(label: "pl.programo.voiceflow.claude-session")
    private var process: Process?
    private var stdin: FileHandle?
    private var lineBuffer = Data()
    private var configuration: Configuration?
    private var turnActive = false
    private var skipUntilResult = false
    private var stderrTail = ""

    var isRunning: Bool { queue.sync { process?.isRunning ?? false } }

    static func resolveBinary() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["/opt/homebrew/bin/claude", "/usr/local/bin/claude", "\(home)/.local/bin/claude", "\(home)/.claude/local/claude"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func arguments(for configuration: Configuration) -> [String] {
        let mcp: [String: Any] = ["mcpServers": ["voiceflow": [
            "type": "http", "url": configuration.mcpURL,
            "headers": ["Authorization": "Bearer \(configuration.mcpToken)"],
        ]]]
        let mcpJSON = String(data: (try? JSONSerialization.data(withJSONObject: mcp)) ?? Data(), encoding: .utf8) ?? "{}"
        return [
            "-p", "--input-format", "stream-json", "--output-format", "stream-json",
            "--include-partial-messages", "--verbose",
            "--model", configuration.model,
            "--no-session-persistence",
            "--setting-sources", "",
            "--strict-mcp-config", "--mcp-config", mcpJSON,
            // Wbudowane narzędzia Claude Code: tylko wyszukiwanie w sieci. Żadnego
            // terminala ani edycji plików — od tego jest Codex w tle.
            "--tools", "WebSearch",
            "--allowedTools", "mcp__voiceflow__*", "WebSearch",
            "--system-prompt", configuration.systemPrompt,
        ]
    }

    func start(_ configuration: Configuration) throws {
        try queue.sync {
            guard process == nil || process?.isRunning == false else { return }
            guard let binary = Self.resolveBinary() else {
                throw NSError(domain: "ClaudeCodeSession", code: 1, userInfo: [NSLocalizedDescriptionKey: "Nie znalazłem Claude Code (claude). Zainstaluj go i zaloguj subskrypcją: claude login."])
            }
            try FileManager.default.createDirectory(at: configuration.workingDirectory, withIntermediateDirectories: true)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: binary)
            process.arguments = Self.arguments(for: configuration)
            process.currentDirectoryURL = configuration.workingDirectory
            var environment = ProcessInfo.processInfo.environment
            environment.removeValue(forKey: "ANTHROPIC_API_KEY")
            environment.removeValue(forKey: "ANTHROPIC_AUTH_TOKEN")
            environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:" + (environment["PATH"] ?? "")
            // Głos: każda sekunda do pierwszego słowa jest słyszalna — bez myślenia.
            environment["MAX_THINKING_TOKENS"] = "0"
            environment["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
            process.environment = environment
            let input = Pipe(), output = Pipe(), errors = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = errors
            output.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                self?.queue.async { self?.consume(data) }
            }
            errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let text = String(decoding: handle.availableData, as: UTF8.self)
                self?.queue.async { self?.stderrTail = String(((self?.stderrTail ?? "") + text).suffix(800)) }
            }
            process.terminationHandler = { [weak self] finished in
                output.fileHandleForReading.readabilityHandler = nil
                errors.fileHandleForReading.readabilityHandler = nil
                self?.queue.async {
                    // Stary proces (po stop() albo zmianie modelu) nie może
                    // wyczyścić stanu nowego, już uruchomionego procesu.
                    guard let self, self.process == nil || self.process === finished else { return }
                    let reason = "Claude Code zakończył się (kod \(finished.terminationStatus)). \(self.stderrTail.trimmingCharacters(in: .whitespacesAndNewlines).suffix(300))"
                    self.process = nil
                    self.stdin = nil
                    self.turnActive = false
                    self.skipUntilResult = false
                    self.emit(.exited(reason))
                }
            }
            try process.run()
            self.process = process
            self.stdin = input.fileHandleForWriting
            self.configuration = configuration
            self.lineBuffer = Data()
            self.stderrTail = ""
            DebugLog.write("Live", "Claude Code uruchomiony (\(configuration.model), pid \(process.processIdentifier))")
        }
    }

    func stop() {
        queue.sync {
            stdin?.closeFile()
            stdin = nil
            if let process, process.isRunning { process.terminate() }
            process = nil
            turnActive = false
            skipUntilResult = false
        }
    }

    /// Kolejna wypowiedź. Gdy poprzednia tura jeszcze trwa, najpierw ją przerywamy.
    func send(_ text: String) {
        queue.async { [weak self] in
            guard let self else { return }
            if turnActive { interruptLocked() }
            let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": text]]
            write(message)
            turnActive = true
        }
    }

    func interrupt() {
        queue.async { [weak self] in
            guard let self, turnActive else { return }
            interruptLocked()
        }
    }

    private func interruptLocked() {
        write(["type": "control_request", "request_id": "int-\(UUID().uuidString.prefix(8))", "request": ["subtype": "interrupt"]])
        skipUntilResult = true
        turnActive = false
    }

    private func write(_ object: [String: Any]) {
        guard let stdin, var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(0x0A)
        do { try stdin.write(contentsOf: data) } catch {
            DebugLog.write("Live", "zapis do Claude Code nie powiódł się: \(error.localizedDescription)")
        }
    }

    // MARK: - Strumień wyjścia

    private func consume(_ data: Data) {
        guard !data.isEmpty else { return }
        lineBuffer.append(data)
        while let newline = lineBuffer.firstIndex(of: 0x0A) {
            let line = lineBuffer[lineBuffer.startIndex..<newline]
            lineBuffer.removeSubrange(lineBuffer.startIndex...newline)
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            handle(object)
        }
    }

    private func handle(_ object: [String: Any]) {
        guard let parsed = Self.parse(object) else { return }
        switch parsed {
        case .text, .toolStarted:
            // Resztki przerwanej tury nie trafiają już na kartę ani do głosu.
            guard !skipUntilResult else { return }
            emit(parsed)
        case .turnFinished(_, let error):
            if skipUntilResult {
                skipUntilResult = false
                emit(.turnFinished(interrupted: true, error: nil))
            } else {
                turnActive = false
                emit(.turnFinished(interrupted: false, error: error))
            }
        case .exited:
            emit(parsed)
        }
    }

    private func emit(_ event: Event) {
        let callback = onEvent
        Task { @MainActor in callback?(event) }
    }

    /// Jednorazowe pytanie do mocniejszego modelu (`claude -p`, odpowiedź jako
    /// tekst), na tej samej subskrypcji, bez narzędzi i bez MCP.
    static func oneShot(model: String, system: String, prompt: String, workingDirectory: URL,
                        timeout: TimeInterval = 180) async -> Result<String, Error> {
        guard let binary = resolveBinary() else {
            return .failure(NSError(domain: "ClaudeCodeSession", code: 1, userInfo: [NSLocalizedDescriptionKey: "Nie znalazłem Claude Code (claude)."]))
        }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: binary)
                process.arguments = ["-p", "--output-format", "text", "--model", model, "--no-session-persistence",
                                     "--setting-sources", "", "--strict-mcp-config", "--tools", "", "--system-prompt", system]
                try? FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
                process.currentDirectoryURL = workingDirectory
                var environment = ProcessInfo.processInfo.environment
                environment.removeValue(forKey: "ANTHROPIC_API_KEY")
                environment.removeValue(forKey: "ANTHROPIC_AUTH_TOKEN")
                environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:" + (environment["PATH"] ?? "")
                process.environment = environment
                let input = Pipe(), output = Pipe(), errors = Pipe()
                process.standardInput = input
                process.standardOutput = output
                process.standardError = errors
                do { try process.run() } catch { continuation.resume(returning: .failure(error)); return }
                input.fileHandleForWriting.write(Data(prompt.utf8))
                input.fileHandleForWriting.closeFile()
                let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                let data = output.fileHandleForReading.readDataToEndOfFile()
                let errorText = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                process.waitUntilExit()
                killer.cancel()
                let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if process.terminationStatus == 0 {
                    continuation.resume(returning: .success(text))
                } else {
                    let reason = (text.isEmpty ? errorText : text).trimmingCharacters(in: .whitespacesAndNewlines)
                    continuation.resume(returning: .failure(NSError(domain: "ClaudeCodeSession", code: Int(process.terminationStatus),
                                                                     userInfo: [NSLocalizedDescriptionKey: String(reason.suffix(300))])))
                }
            }
        }
    }

    /// Jedna linia stream-json → zdarzenie (czysta funkcja, testowana).
    static func parse(_ object: [String: Any]) -> Event? {
        switch object["type"] as? String {
        case "stream_event":
            guard let event = object["event"] as? [String: Any] else { return nil }
            switch event["type"] as? String {
            case "content_block_delta":
                let delta = event["delta"] as? [String: Any] ?? [:]
                guard delta["type"] as? String == "text_delta", let text = delta["text"] as? String, !text.isEmpty else { return nil }
                return .text(text)
            case "content_block_start":
                let block = event["content_block"] as? [String: Any] ?? [:]
                let type = block["type"] as? String
                guard type == "tool_use" || type == "server_tool_use", let name = block["name"] as? String else { return nil }
                return .toolStarted(name.replacingOccurrences(of: "mcp__voiceflow__", with: ""))
            default:
                return nil
            }
        case "result":
            let subtype = object["subtype"] as? String ?? ""
            let isError = object["is_error"] as? Bool ?? false
            if subtype == "success", !isError { return .turnFinished(interrupted: false, error: nil) }
            let message = (object["result"] as? String) ?? (object["errors"] as? [String])?.joined(separator: " ") ?? subtype
            return .turnFinished(interrupted: subtype == "error_during_execution", error: message)
        default:
            return nil
        }
    }
}
