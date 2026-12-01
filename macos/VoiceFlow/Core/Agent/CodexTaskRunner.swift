import Foundation

struct CodexTaskUpdate: Equatable {
    enum Kind: Equatable {
        case started(threadID: String), progress(String), message(String)
        case finished(finalAnswer: String), failed(String)
    }
    let kind: Kind
}

final class CodexTaskRunner {
    private let codexPath: String?
    private let workspace: URL
    private let model: () -> String
    private let effort: () -> String
    private let queue = DispatchQueue(label: "io.github.avejapl.voiceflow.codex")
    private var process: Process?
    private var activeID: UUID?
    private var callback: (@MainActor (CodexTaskUpdate) -> Void)?
    private var finalAnswer = ""
    private var lastStderr = ""
    private var timeout: DispatchWorkItem?

    init(codexPath: String? = nil, workspace: URL,
         model: @escaping () -> String = { "gpt-6.1-sol" },
         effort: @escaping () -> String = { "low" }) {
        self.codexPath = codexPath
        self.workspace = workspace
        self.model = model
        self.effort = effort
    }

    var isRunning: Bool { queue.sync { activeID != nil } }

    func run(instruction: String, resumeThreadID: String?, onUpdate: @escaping @MainActor (CodexTaskUpdate) -> Void) {
        let chosenModel = model()
        let chosenEffort = effort()
        queue.async { [self] in
            guard activeID == nil else {
                DispatchQueue.main.async { onUpdate(CodexTaskUpdate(kind: .failed("Zadanie już trwa"))) }
                return
            }
            callback = onUpdate
            finalAnswer = ""
            lastStderr = ""
            guard let binary = Self.resolveBinary(explicitPath: codexPath) else {
                emit(.failed("Nie znaleziono programu Codex")); callback = nil; return
            }
            do {
                try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
                let child = Process()
                child.executableURL = URL(fileURLWithPath: binary)
                child.currentDirectoryURL = workspace
                child.arguments = Self.arguments(instruction: instruction, resumeThreadID: resumeThreadID,
                                                 model: chosenModel, effort: chosenEffort, workspace: workspace.path)
                var environment = ProcessInfo.processInfo.environment
                environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:" + (environment["PATH"] ?? "")
                child.environment = environment
                child.standardInput = FileHandle.nullDevice
                let stdout = Pipe(), stderr = Pipe()
                child.standardOutput = stdout
                child.standardError = stderr
                let id = UUID()
                activeID = id
                process = child
                let readers = DispatchGroup()
                child.terminationHandler = { [weak self] terminated in
                    readers.notify(queue: self?.queue ?? .global()) { [weak self] in
                        guard let self, self.activeID == id else { return }
                        let reason = self.lastStderr.isEmpty
                            ? "Codex zakończył pracę bez odpowiedzi (kod \(terminated.terminationStatus))"
                            : self.lastStderr
                        self.finish(.failed(reason), id: id)
                    }
                }
                // Grupa musi być zajęta przed run(): proces może zakończyć się od razu.
                readers.enter(); readers.enter()
                do { try child.run() } catch {
                    readers.leave(); readers.leave(); throw error
                }
                readLines(stdout.fileHandleForReading, id: id, group: readers, stderr: false)
                readLines(stderr.fileHandleForReading, id: id, group: readers, stderr: true)
                let deadline = DispatchWorkItem { [weak self] in
                    self?.terminate(id: id, reason: "Przekroczono limit 15 minut")
                }
                timeout = deadline
                queue.asyncAfter(deadline: .now() + 15 * 60, execute: deadline)
            } catch {
                activeID = nil; process = nil
                emit(.failed("Nie można uruchomić Codexa: \(error.localizedDescription)"))
                callback = nil
            }
        }
    }

    func cancel() {
        queue.async { [weak self] in
            guard let self, let id = self.activeID else { return }
            self.terminate(id: id, reason: "Przerwano")
        }
    }

    private func readLines(_ handle: FileHandle, id: UUID, group: DispatchGroup, stderr: Bool) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer { try? handle.close(); group.leave() }
            var pending = Data()
            while true {
                let data = handle.availableData
                if data.isEmpty { break }
                pending.append(data)
                while let newline = pending.firstIndex(of: 10) {
                    let line = String(decoding: pending[..<newline], as: UTF8.self)
                    pending.removeSubrange(...newline)
                    self?.accept(line, id: id, stderr: stderr)
                }
            }
            if !pending.isEmpty { self?.accept(String(decoding: pending, as: UTF8.self), id: id, stderr: stderr) }
        }
    }

    private func accept(_ line: String, id: UUID, stderr: Bool) {
        queue.async { [weak self] in
            guard let self, self.activeID == id else { return }
            if stderr {
                if !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { self.lastStderr = String(line.suffix(500)) }
                return
            }
            guard let update = Self.parseLine(line) else { return }
            switch update.kind {
            case .message(let text): self.finalAnswer = text; self.emit(update.kind)
            case .finished: self.finish(.finished(finalAnswer: self.finalAnswer), id: id)
            case .failed(let reason): self.terminate(id: id, reason: reason)
            default: self.emit(update.kind)
            }
        }
    }

    private func emit(_ kind: CodexTaskUpdate.Kind) {
        guard let callback else { return }
        DispatchQueue.main.async { callback(CodexTaskUpdate(kind: kind)) }
    }

    private func finish(_ kind: CodexTaskUpdate.Kind, id: UUID) {
        guard activeID == id else { return }
        timeout?.cancel(); timeout = nil
        activeID = nil
        process = nil
        emit(kind)
        callback = nil
    }

    private func terminate(id: UUID, reason: String) {
        guard activeID == id else { return }
        let child = process
        if let child, child.isRunning { child.terminate() }
        // Zachowaj konkretny Process: PID może zostać ponownie wykorzystany.
        queue.asyncAfter(deadline: .now() + 2) {
            if let child, child.isRunning { kill(child.processIdentifier, SIGKILL) }
        }
        finish(.failed(reason), id: id)
    }

    static func resolveBinary(explicitPath: String?, exists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> String? {
        if let explicitPath { return exists(explicitPath) ? explicitPath : nil }
        return ["/opt/homebrew/bin/codex", "/usr/local/bin/codex",
                FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/codex").path].first(where: exists)
    }

    static func arguments(instruction: String, resumeThreadID: String?, model: String, effort: String, workspace: String) -> [String] {
        var result = ["exec"]
        if resumeThreadID != nil { result.append("resume") }
        result += ["--json", "-m", model, "-c", "model_reasoning_effort=\"\(effort)\"", "--skip-git-repo-check"]
        if resumeThreadID == nil { result += ["--cd", workspace] }
        result.append("--dangerously-bypass-approvals-and-sandbox")
        // -- chroni polecenia głosowe zaczynające się od myślnika.
        result.append("--")
        if let resumeThreadID { result.append(resumeThreadID) }
        result.append(instruction)
        return result
    }

    static func parseLine(_ line: String) -> CodexTaskUpdate? {
        guard let data = line.data(using: .utf8),
              let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = event["type"] as? String else { return nil }
        func update(_ kind: CodexTaskUpdate.Kind) -> CodexTaskUpdate { CodexTaskUpdate(kind: kind) }
        func failure(_ message: String?) -> CodexTaskUpdate? {
            guard let message, !message.hasPrefix("Under-development features") else { return nil }
            return update(.failed(message))
        }
        switch type {
        case "thread.started": return (event["thread_id"] as? String).map { update(.started(threadID: $0)) }
        case "turn.started": return update(.progress("Zaczynam zadanie"))
        case "turn.completed": return update(.finished(finalAnswer: ""))
        case "turn.failed":
            return failure((event["error"] as? [String: Any])?["message"] as? String ?? event["message"] as? String)
        case "error": return failure(event["message"] as? String)
        case "item.started", "item.completed":
            guard let item = event["item"] as? [String: Any], let itemType = item["type"] as? String else { return nil }
            switch itemType {
            case "agent_message":
                guard type == "item.completed" else { return nil }
                return (item["text"] as? String).map { update(.message($0)) }
            case "reasoning": return update(.progress("Analizuję zadanie"))
            case "command_execution":
                guard let command = item["command"] as? String else { return nil }
                return update(.progress(String("Polecenie: \(command.replacingOccurrences(of: "\n", with: " "))".prefix(60))))
            case "mcp_tool_call":
                let server = (item["server"] as? String ?? "").lowercased()
                let tool = item["tool"] as? String ?? "narzędzie"
                let label = server.contains("chrome") || server.contains("browser") ? "Chrome" : server.contains("computer") || server.contains("cua") ? "Komputer" : "Narzędzie"
                return update(.progress(String("\(label): \(tool)".prefix(60))))
            case "web_search": return update(.progress("Szukam w sieci"))
            case "file_change": return update(.progress("Edytuję pliki"))
            case "error": return failure(item["message"] as? String)
            default: return nil
            }
        default: return nil
        }
    }
}
