import Foundation
import Network

/// Serves a `WidgetMCPServer` over MCP's Streamable HTTP transport at
/// `http://127.0.0.1:<port>/mcp`.
///
/// Deliberately minimal: JSON responses only (no SSE streams, which these tools don't
/// need), no sessions, one request per connection. It listens on the loopback interface
/// only, and rejects browser requests from other origins (DNS-rebinding protection).
public final class MCPHTTPServer: @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case stopped
        case listening(port: UInt16)
        case failed(String)
    }

    public static let defaultPort: UInt16 = 7337
    static let maxBodyBytes = 16 << 20

    public let port: UInt16
    let mcp: WidgetMCPServer
    let onStateChange: @Sendable (State) -> Void
    private let queue = DispatchQueue(label: "widgetforge.mcp.http")
    private var listener: NWListener?

    public init(mcp: WidgetMCPServer, port: UInt16 = MCPHTTPServer.defaultPort, onStateChange: @escaping @Sendable (State) -> Void = { _ in }) {
        self.mcp = mcp
        self.port = port
        self.onStateChange = onStateChange
    }

    public var endpoint: String { "http://127.0.0.1:\(port)/mcp" }

    public func start() {
        guard listener == nil else { return }
        do {
            guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw ServerError("Invalid port \(port)") }
            let params = NWParameters.tcp
            // No endpoint reuse: it would let a second process bind the same port and
            // silently take half the connections. A taken port fails with "in use" instead.
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
            let listener = try NWListener(using: params)
            listener.stateUpdateHandler = { [weak self, port] state in
                switch state {
                case .ready: self?.onStateChange(.listening(port: port))
                case .failed(let error):
                    // The owner calls stop() (or start() again after changing the port).
                    self?.onStateChange(.failed(Self.describe(error)))
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            onStateChange(.failed(error.localizedDescription))
        }
    }

    /// Call `start()` and `stop()` from one thread (the app uses the main actor).
    public func stop() {
        listener?.cancel()
        listener = nil
        onStateChange(.stopped)
    }

    static func describe(_ error: NWError) -> String {
        if case .posix(.EADDRINUSE) = error { return "Port already in use. Pick another port in Settings." }
        return error.localizedDescription
    }

    struct ServerError: LocalizedError {
        var errorDescription: String?
        init(_ s: String) { errorDescription = s }
    }

    // MARK: - Connections

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            switch HTTPRequest.parse(buffer, maxBody: Self.maxBodyBytes) {
            case .complete(let request):
                Task {
                    let response = await self.route(request)
                    self.send(response, on: connection)
                }
            case .tooLarge:
                self.send(HTTPResponse(status: 413, body: Data("Request too large".utf8)), on: connection)
            case .incomplete where isComplete || error != nil:
                connection.cancel()
            case .incomplete:
                self.receive(on: connection, buffer: buffer)
            case .invalid:
                self.send(HTTPResponse(status: 400, body: Data("Bad request".utf8)), on: connection)
            }
        }
    }

    private func send(_ response: HTTPResponse, on connection: NWConnection) {
        connection.send(content: response.serialized, completion: .contentProcessed { _ in connection.cancel() })
    }

    func route(_ request: HTTPRequest) async -> HTTPResponse {
        if let origin = request.headers["origin"], !Self.isLocalOrigin(origin) {
            return HTTPResponse(status: 403, body: Data("Forbidden origin".utf8))
        }
        let path = request.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"
        guard path == "/mcp" || path == "/" else {
            return HTTPResponse(status: 404, body: Data("WidgetForge MCP endpoint is /mcp".utf8))
        }
        switch request.method {
        case "POST":
            guard let reply = await mcp.handle(request.body) else { return HTTPResponse(status: 202) }
            return HTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: reply)
        default:
            // GET would open a server→client SSE stream; this server never sends unprompted messages.
            return HTTPResponse(status: 405, headers: ["Allow": "POST"])
        }
    }

    static func isLocalOrigin(_ origin: String) -> Bool {
        guard let host = URL(string: origin)?.host else { return false }
        return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
    }
}

// MARK: - Minimal HTTP/1.1

struct HTTPRequest {
    var method: String
    var path: String
    /// Lowercased names.
    var headers: [String: String]
    var body: Data

    enum ParseResult {
        case complete(HTTPRequest)
        case incomplete
        case tooLarge
        case invalid
    }

    static func parse(_ data: Data, maxBody: Int) -> ParseResult {
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else {
            return data.count > 64 * 1024 ? .tooLarge : .incomplete
        }
        let head = String(decoding: data[data.startIndex..<headerEnd.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return .invalid }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let rest = data[headerEnd.upperBound...]
        let body: Data
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            switch decodeChunked(Data(rest)) {
            case .some(let decoded): body = decoded
            case .none: return rest.count > maxBody ? .tooLarge : .incomplete
            }
        } else {
            let length = Int(headers["content-length"] ?? "0") ?? 0
            guard length <= maxBody else { return .tooLarge }
            guard rest.count >= length else { return .incomplete }
            body = Data(rest.prefix(length))
        }
        return .complete(HTTPRequest(method: String(requestLine[0]).uppercased(), path: String(requestLine[1]), headers: headers, body: body))
    }

    /// Decodes a complete chunked body, or returns nil if more data is needed.
    static func decodeChunked(_ data: Data) -> Data? {
        var out = Data()
        var index = data.startIndex
        let crlf = Data("\r\n".utf8)
        while true {
            guard let lineEnd = data.range(of: crlf, in: index..<data.endIndex) else { return nil }
            let sizeText = String(decoding: data[index..<lineEnd.lowerBound], as: UTF8.self)
                .split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            guard let size = Int(sizeText, radix: 16) else { return nil }
            let start = lineEnd.upperBound
            if size == 0 { return out }
            guard data.distance(from: start, to: data.endIndex) >= size + 2 else { return nil }
            let end = data.index(start, offsetBy: size)
            out.append(data[start..<end])
            index = data.index(end, offsetBy: 2)
        }
    }
}

struct HTTPResponse {
    var status: Int
    var headers: [String: String] = [:]
    var body = Data()

    var serialized: Data {
        let reason = [200: "OK", 202: "Accepted", 400: "Bad Request", 403: "Forbidden", 404: "Not Found",
                      405: "Method Not Allowed", 413: "Payload Too Large"][status] ?? "Status"
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        var all = headers
        all["Content-Length"] = String(body.count)
        all["Connection"] = "close"
        for (k, v) in all.sorted(by: { $0.key < $1.key }) { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        return Data(head.utf8) + body
    }
}
