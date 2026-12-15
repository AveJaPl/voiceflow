import Foundation
import Network

/// Minimalny serwer MCP (Streamable HTTP, odpowiedzi JSON bez SSE) w procesie
/// VoiceFlow. Przez niego Claude Code — mózg agenta na żywo, działający na
/// subskrypcji — woła narzędzia aplikacji: patrzenie na ekran, klikanie,
/// pisanie. Słucha wyłącznie na 127.0.0.1 i wymaga losowego tokenu, bo te
/// narzędzia sterują całym Makiem.
final class LocalMCPServer: @unchecked Sendable {
    struct Tool {
        let name: String
        let description: String
        let inputSchema: [String: Any]
    }

    /// Wynik narzędzia w formacie MCP: bloki `text` i `image`.
    struct ToolResult {
        var content: [[String: Any]]
        var isError: Bool

        static func text(_ text: String, isError: Bool = false) -> ToolResult {
            ToolResult(content: [["type": "text", "text": text]], isError: isError)
        }
    }

    let token = UUID().uuidString + UUID().uuidString
    private(set) var port: UInt16 = 0
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "pl.programo.voiceflow.mcp")
    private let tools: () -> [Tool]
    private let handler: @MainActor (String, [String: Any]) async -> ToolResult

    init(tools: @escaping () -> [Tool], handler: @escaping @MainActor (String, [String: Any]) async -> ToolResult) {
        self.tools = tools
        self.handler = handler
    }

    var url: String { "http://127.0.0.1:\(port)/mcp" }

    func start() throws {
        guard listener == nil else { return }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 3)
        guard let port = listener.port?.rawValue, port > 0 else {
            listener.cancel()
            throw NSError(domain: "LocalMCPServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Serwer narzędzi nie wystartował."])
        }
        self.port = port
        self.listener = listener
        DebugLog.write("Live", "serwer narzędzi MCP na 127.0.0.1:\(port)")
    }

    func stop() {
        listener?.cancel()
        listener = nil
        port = 0
    }

    // MARK: - HTTP

    private func accept(_ connection: NWConnection) {
        // Tylko pętla zwrotna — połączenie z zewnątrz nie ma prawa tu dotrzeć,
        // ale sprawdzamy jeszcze raz, zanim cokolwiek przeczytamy.
        if case .hostPort(let host, _) = connection.endpoint {
            let text = "\(host)"
            guard text.hasPrefix("127.") || text == "::1" || text.hasPrefix("::ffff:127.") else { connection.cancel(); return }
        }
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = HTTPRequest.parse(&buffer) {
                handle(request, on: connection) { keepAlive in
                    if keepAlive { self.receive(on: connection, buffer: buffer) } else { connection.cancel() }
                }
                return
            }
            if isComplete || error != nil || buffer.count > 8 << 20 { connection.cancel(); return }
            receive(on: connection, buffer: buffer)
        }
    }

    private func handle(_ request: HTTPRequest, on connection: NWConnection, done: @escaping (Bool) -> Void) {
        let keepAlive = request.header("connection")?.lowercased() != "close"
        func send(_ status: Int, _ body: Data?, contentType: String = "application/json") {
            var head = "HTTP/1.1 \(status) \(HTTPRequest.reason(status))\r\nContent-Length: \(body?.count ?? 0)\r\n"
            if body != nil { head += "Content-Type: \(contentType)\r\n" }
            head += keepAlive ? "Connection: keep-alive\r\n\r\n" : "Connection: close\r\n\r\n"
            var payload = Data(head.utf8)
            if let body { payload.append(body) }
            connection.send(content: payload, completion: .contentProcessed { _ in done(keepAlive) })
        }
        guard request.header("authorization") == "Bearer \(token)" else { send(401, nil); return }
        guard request.path.hasPrefix("/mcp") else { send(404, nil); return }
        switch request.method {
        case "POST": break
        case "DELETE": send(200, nil); return
        default: send(405, nil); return
        }
        guard let message = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else {
            send(400, Self.encode(Self.error(id: nil, code: -32700, message: "Parse error")))
            return
        }
        // Powiadomienia (bez `id`) dostają samo 202.
        guard let id = message["id"] else { send(202, nil); return }
        let method = message["method"] as? String ?? ""
        let params = message["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            let version = params["protocolVersion"] as? String ?? "2025-06-18"
            send(200, Self.encode(Self.result(id: id, [
                "protocolVersion": version,
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "voiceflow", "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"],
            ])))
        case "ping":
            send(200, Self.encode(Self.result(id: id, [:])))
        case "tools/list":
            let list = tools().map { ["name": $0.name, "description": $0.description, "inputSchema": $0.inputSchema] as [String: Any] }
            send(200, Self.encode(Self.result(id: id, ["tools": list])))
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            let handler = handler
            Task { @MainActor in
                let outcome = await handler(name, arguments)
                send(200, Self.encode(Self.result(id: id, ["content": outcome.content, "isError": outcome.isError])))
            }
        default:
            send(200, Self.encode(Self.error(id: id, code: -32601, message: "Method not found: \(method)")))
        }
    }

    static func result(id: Any, _ result: [String: Any]) -> [String: Any] { ["jsonrpc": "2.0", "id": id, "result": result] }

    static func error(id: Any?, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id ?? NSNull(), "error": ["code": code, "message": message]]
    }

    static func encode(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
    }
}

/// Jedno żądanie HTTP/1.1 z nagłówkiem Content-Length (bez chunked — klient MCP
/// wysyła JSON w całości).
struct HTTPRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data

    func header(_ name: String) -> String? { headers[name.lowercased()] }

    /// Wyjmuje z bufora jedno kompletne żądanie; nil, gdy jeszcze nie doszło całe.
    static func parse(_ buffer: inout Data) -> HTTPRequest? {
        guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let head = String(data: buffer[buffer.startIndex..<headerEnd.lowerBound], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = headerEnd.upperBound
        guard buffer.distance(from: bodyStart, to: buffer.endIndex) >= length else { return nil }
        let bodyEnd = buffer.index(bodyStart, offsetBy: length)
        let body = Data(buffer[bodyStart..<bodyEnd])
        buffer = Data(buffer[bodyEnd...])
        return HTTPRequest(method: String(requestLine[0]), path: String(requestLine[1]), headers: headers, body: body)
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 202: "Accepted"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        default: "Error"
        }
    }
}
