import Foundation
import WidgetForgeKit

// widgetforge — exercise the spec pipeline without Xcode.
//
//   widgetforge mcp    [--port 7337]          stdio MCP server, bridged to the running WidgetForge app
//   widgetforge mcp    --local [--store dir]  stdio MCP server that works on its own (no app needed)
//   widgetforge serve  [--port 7337] [--store dir]  HTTP MCP server without the app
//   widgetforge check  spec.json
//   widgetforge render spec.json [--family small|medium|large|extraLarge|all] [--out dir] [--scale 2]

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data("error: \(msg)\n".utf8))
    exit(1)
}

func option(_ name: String, in args: [String]) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

func loadSpec(_ path: String) -> WidgetSpec {
    let url = URL(fileURLWithPath: path)
    guard let data = try? Data(contentsOf: url) else { fail("cannot read \(path)") }
    // Accept either a bare spec or a saved WidgetDocument.
    if let spec = try? JSONDecoder().decode(WidgetSpec.self, from: data) { return spec }
    let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
    if let doc = try? d.decode(WidgetDocument.self, from: data) { return doc.spec }
    do { return try JSONDecoder().decode(WidgetSpec.self, from: data) } catch { fail("invalid spec: \(error)") }
}

func printDiagnostics(_ diag: SpecDiagnostics) {
    print(diag.isClean ? "✓ all bindings resolve" : "Problems:\n\(diag.report)")
}

func storeOption(_ args: [String]) -> SpecStore {
    option("--store", in: args).map { SpecStore(root: URL(fileURLWithPath: $0)) } ?? SpecStore()
}

func portOption(_ args: [String]) -> UInt16 {
    guard let raw = option("--port", in: args) else { return MCPHTTPServer.defaultPort }
    guard let port = UInt16(raw) else { fail("invalid port \(raw)") }
    return port
}

func writeLine(_ data: Data) {
    FileHandle.standardOutput.write(data + Data("\n".utf8))
}

/// Forwards one JSON-RPC message to the app's HTTP endpoint and returns its reply.
func bridge(_ line: Data, to endpoint: URL) async -> Data? {
    var req = URLRequest(url: endpoint, timeoutInterval: 300)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
    req.httpBody = line
    do {
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 202 || data.isEmpty { return nil }
        if (200..<300).contains(status) { return data }
        return bridgeError(for: line, "WidgetForge returned HTTP \(status): \(String(decoding: data, as: UTF8.self))")
    } catch {
        return bridgeError(for: line, "Can't reach WidgetForge at \(endpoint.absoluteString). Open the WidgetForge app and turn on its MCP server (Settings). (\(error.localizedDescription))")
    }
}

func bridgeError(for line: Data, _ message: String) -> Data? {
    guard let msg = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let id = msg["id"] else { return nil }
    let reply: [String: Any] = ["jsonrpc": "2.0", "id": id, "error": ["code": -32000, "message": message]]
    return try? JSONSerialization.data(withJSONObject: reply)
}

let args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else {
    print("usage: widgetforge mcp|serve|check|render …")
    exit(2)
}

switch command {
case "mcp":
    // stdio transport: one JSON-RPC message per line. Only JSON goes to stdout.
    let local = args.contains("--local")
    let server = WidgetMCPServer(store: storeOption(args))
    let endpoint = URL(string: "http://127.0.0.1:\(portOption(args))/mcp")!
    for try await line in FileHandle.standardInput.bytes.lines {
        let data = Data(line.utf8)
        guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
        let reply = local ? await server.handle(data) : await bridge(data, to: endpoint)
        if let reply { writeLine(reply) }
    }

case "serve":
    let store = storeOption(args)
    let http = MCPHTTPServer(mcp: WidgetMCPServer(store: store), port: portOption(args)) { state in
        switch state {
        case .listening(let port):
            FileHandle.standardError.write(Data("MCP server on http://127.0.0.1:\(port)/mcp (widgets in \(store.root.path))\n".utf8))
        case .failed(let why): fail(why)
        case .stopped: break
        }
    }
    http.start()
    while true { try await Task.sleep(for: .seconds(3600)) }

case "check":
    guard args.count >= 2 else { fail("check needs a spec path") }
    let spec = loadSpec(args[1])
    let rendered = await DataResolver().render(spec, context: await DataResolver().resolve(spec))
    let ctx = rendered.context
    print("\(spec.name): \(spec.dataSources.count) source(s), sizes: \(spec.supportedFamilies.map(\.rawValue).joined(separator: ", "))")
    printDiagnostics(SpecDiagnostics(spec: rendered.spec, context: ctx))
    for overflow in await MainActor.run(body: { LayoutCheck.overflows(in: rendered.spec, context: ctx) }) {
        print("✗ layout: \(overflow)")
    }

case "render":
    guard args.count >= 2 else { fail("render needs a spec path") }
    let spec = loadSpec(args[1])
    let outDir = URL(fileURLWithPath: option("--out", in: args) ?? ".")
    let scale = CGFloat(Double(option("--scale", in: args) ?? "2") ?? 2)
    let familyArg = option("--family", in: args) ?? "all"
    let families = familyArg == "all"
        ? spec.supportedFamilies
        : [WidgetFamilyKind(rawValue: familyArg) ?? { fail("unknown family \(familyArg)") }()]
    let rendered = await DataResolver().render(spec, context: await DataResolver().resolve(spec))
    let ctx = rendered.context
    try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    let base = URL(fileURLWithPath: args[1]).deletingPathExtension().lastPathComponent
    for family in families {
        let url = outDir.appendingPathComponent("\(base)-\(family.rawValue).png")
        let png = await MainActor.run { PNGRenderer.render(spec: rendered.spec, family: family, context: ctx, scale: scale) }
        guard let png else { fail("render failed for \(family.rawValue)") }
        try png.write(to: url)
        print("wrote \(url.path)")
    }
    printDiagnostics(SpecDiagnostics(spec: rendered.spec, context: ctx))
    for overflow in await MainActor.run(body: { LayoutCheck.overflows(in: rendered.spec, context: ctx) }) {
        print("✗ layout: \(overflow)")
    }

default:
    fail("unknown command \(command)")
}
