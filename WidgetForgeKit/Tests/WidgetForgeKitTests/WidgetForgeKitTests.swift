import AppKit
import Foundation
import SwiftUI
import Testing
@testable import WidgetForgeKit

private let sampleContext: DataContext = {
    let price = try! JSONValue(data: Data(#"{"bitcoin":{"usd":64123.456,"usd_24h_change":-2.345}}"#.utf8))
    let chart = try! JSONValue(data: Data(#"{"prices":[[1,10.0],[2,12.5],[3,11.0]]}"#.utf8))
    let items = try! JSONValue(data: Data(#"[{"title":"First","when":"2026-01-02T03:04:05Z"},{"title":"Second","when":1767225600}]"#.utf8))
    return DataContext(values: ["price": price, "chart": chart, "items": items])
}()

private let engine = TemplateEngine(context: sampleContext, locale: Locale(identifier: "en_US"))

@Suite struct TemplateTests {
    @Test func plainPaths() {
        #expect(engine.render("BTC {{price.bitcoin.usd|number:0}}") == "BTC 64,123")
        #expect(engine.render("{{items.0.title}} / {{items.-1.title}} / {{items.last.title}}") == "First / Second / Second")
        #expect(engine.render("{{items.count}} items") == "2 items")
        #expect(engine.render("no bindings") == "no bindings")
    }

    @Test func filters() {
        #expect(engine.render("{{price.bitcoin.usd|currency:USD}}") == "$64,123.46")
        #expect(engine.render("{{price.bitcoin.usd_24h_change|signed:1}}") == "−2.3")
        #expect(engine.render("{{chart.prices.1.1|signed}}") == "+12.5")
        #expect(engine.render("{{price.bitcoin.usd_24h_change|percent:1}}") == "-2.3%")
        #expect(engine.render("{{price.bitcoin.usd|compact}}") == "64.1K")
        #expect(engine.render("{{price.bitcoin.usd_24h_change|sign:green:red}}") == "red")
        #expect(engine.render("{{items.0.title|upper}}") == "FIRST")
        #expect(engine.render("{{missing.path|default:n/a}}") == "n/a")
        #expect(engine.render("{{missing.path}}") == "—")
    }

    @Test func numbersAndSeries() {
        #expect(engine.number("{{price.bitcoin.usd}}") == 64123.456)
        #expect(engine.number("42") == 42)
        #expect(engine.series("{{chart.prices.*.1}}") == [10, 12.5, 11])
        // Pairs are accepted directly too: the last element is used.
        #expect(engine.series("{{chart.prices}}") == [10, 12.5, 11])
    }

    @Test func dates() {
        let iso = engine.rawValue("{{items.0.when}}").flatMap(DateParser.date(from:))
        #expect(iso == ISO8601DateFormatter().date(from: "2026-01-02T03:04:05Z"))
        let epoch = engine.rawValue("{{items.1.when}}").flatMap(DateParser.date(from:))
        #expect(epoch == Date(timeIntervalSince1970: 1767225600))
        #expect(DateParser.date(from: .number(1767225600000)) == Date(timeIntervalSince1970: 1767225600))
    }

    @Test func missingPaths() {
        #expect(engine.missingPaths(in: "{{price.bitcoin.eur}} {{price.bitcoin.usd}}") == ["price.bitcoin.eur"])
    }
}

@Suite struct SpecTests {
    @Test func liveSecondsNeedsCommandSourcesAndIsClamped() throws {
        func spec(_ json: String) throws -> WidgetSpec { try JSONDecoder().decode(WidgetSpec.self, from: Data(json.utf8)) }
        let cmd = #""dataSources":[{"id":"mem","command":"vm_stat"}]"#
        #expect(try spec(#"{"name":"A",\#(cmd)}"#).effectiveLiveSeconds == nil)
        #expect(try spec(#"{"name":"A","liveSeconds":1,\#(cmd)}"#).effectiveLiveSeconds == 1)
        #expect(try spec(#"{"name":"A","liveSeconds":600,\#(cmd)}"#).effectiveLiveSeconds == 60)
        #expect(try spec(#"{"name":"A","liveSeconds":1,"dataSources":[{"id":"x","url":"https://example.com"}]}"#).effectiveLiveSeconds == nil)
        // Round-trips, and stays out of the JSON when off.
        let live = try spec(#"{"name":"A","liveSeconds":5,\#(cmd)}"#)
        #expect(try spec(String(decoding: JSONEncoder().encode(live), as: UTF8.self)).liveSeconds == 5)
        #expect(!String(decoding: try JSONEncoder().encode(spec(#"{"name":"A"}"#)), as: UTF8.self).contains("liveSeconds"))
    }

    @Test func decodesFixtureAndFallsBackAcrossSizes() throws {
        let url = Bundle.module.url(forResource: "bitcoin", withExtension: "json", subdirectory: "Fixtures")!
        let spec = try JSONDecoder().decode(WidgetSpec.self, from: Data(contentsOf: url))
        #expect(spec.name == "Bitcoin")
        #expect(spec.supportedFamilies == [.small, .medium])
        #expect(spec.layout(for: .large)?.family == .medium)
        #expect(spec.dataSources.first?.method == "GET")
    }

    @Test func sentinelValuesDecodeAsUnset() throws {
        let json = #"""
        {"id":"a","kind":"text","children":[],"text":"hi","symbol":"","url":"","value":"","minValue":0,"maxValue":0,
         "series":"","chartStyle":"none","dateStyle":"none","font":"none","fontSize":0,"weight":"bold","design":"none",
         "color":"","backgroundColor":"","alignment":"none","spacing":-1,"padding":0,"cornerRadius":0,"lineLimit":0,
         "fillWidth":false,"fillHeight":false}
        """#
        let node = try JSONDecoder().decode(Node.self, from: Data(json.utf8))
        #expect(node.symbol == nil && node.font == nil && node.fontSize == nil && node.spacing == nil && node.lineLimit == nil)
        #expect(node.weight == .bold && node.text == "hi")
    }

    @Test func schemaIsValidJSONWithoutRefs() throws {
        let schema = SpecSchema.json
        let layouts = try #require((schema["properties"] as? [String: Any])?["layouts"] as? [String: Any])
        let layout = try #require(layouts["items"] as? [String: Any])
        let nodes = try #require((layout["properties"] as? [String: Any])?["nodes"] as? [String: Any])
        let node = try #require(nodes["items"] as? [String: Any])
        let props = try #require(node["properties"] as? [String: Any])
        // Every Node field is described in the schema.
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Node(id: "x", kind: .text, text: "t"))) as! [String: Any]
        #expect(Set(encoded.keys).isSubset(of: Set(props.keys)))
        // No $ref: not every MCP client resolves them.
        #expect(!SpecSchema.text.contains("$ref"))
    }

    @Test func diagnosticsFindBrokenStructureAndBindings() {
        let spec = WidgetSpec(name: "t", layouts: [
            Layout(family: .small, root: "r", nodes: [
                Node(id: "r", kind: .vstack, children: ["a", "ghost"]),
                Node(id: "a", kind: .text, text: "{{price.bitcoin.eur}}"),
            ]),
        ])
        let diag = SpecDiagnostics(spec: spec, context: sampleContext)
        #expect(diag.missingBindings == ["price.bitcoin.eur"])
        #expect(diag.problems.count == 1)
        #expect(!diag.isClean)
    }

    @Test func storeRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = SpecStore(root: dir)
        let doc = WidgetDocument(prompts: ["clock"], spec: WidgetSpec(name: "Clock", layouts: []))
        try store.save(doc)
        #expect(store.list().map(\.id) == [doc.id])
        store.saveCache(sampleContext, for: doc.id)
        #expect(store.loadCache(doc.id)?.values["price"] == sampleContext.values["price"])
        store.delete(doc.id)
        #expect(store.list().isEmpty)
        try? FileManager.default.removeItem(at: dir)
    }
}

@Suite struct MCPTests {
    let clockSpec: [String: Any] = [
        "name": "Clock",
        "layouts": [["family": "small", "root": "t", "nodes": [["id": "t", "kind": "date", "text": "now", "dateStyle": "time"]]]],
    ]

    func makeServer() -> (WidgetMCPServer, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return (WidgetMCPServer(store: SpecStore(root: dir)), dir)
    }

    func call(_ server: WidgetMCPServer, _ method: String, _ params: [String: Any] = [:], id: Int = 1) async throws -> [String: Any] {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        let reply = try #require(await server.handle(JSONSerialization.data(withJSONObject: request)))
        return try #require(JSONSerialization.jsonObject(with: reply) as? [String: Any])
    }

    func toolText(_ reply: [String: Any]) -> String {
        let content = (reply["result"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
        return content.compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    @Test func initializeAndListTools() async throws {
        let (server, dir) = makeServer()
        defer { try? FileManager.default.removeItem(at: dir) }
        let initReply = try await call(server, "initialize", ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "t", "version": "1"]])
        let result = try #require(initReply["result"] as? [String: Any])
        #expect(result["protocolVersion"] as? String == "2025-06-18")
        let instructions = try #require(result["instructions"] as? String)
        #expect(instructions.contains("create_widget") && instructions.contains("get_design_guide"))
        // Clients truncate long instructions; the full guide lives in get_design_guide.
        #expect(instructions.count < 1500)

        let unknownVersion = try await call(server, "initialize", ["protocolVersion": "1999-01-01"])
        #expect((unknownVersion["result"] as? [String: Any])?["protocolVersion"] as? String == WidgetMCPServer.protocolVersions[0])

        let tools = try await call(server, "tools/list")
        let names = ((tools["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        #expect(Set(names) == ["get_design_guide", "list_widgets", "get_widget", "create_widget", "update_widget",
                               "preview_widget", "sample_data_source", "list_secrets", "delete_widget",
                               "save_variant", "delete_variant"])
        // Notifications get no reply.
        let note = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "method": "notifications/initialized"])
        #expect(await server.handle(note) == nil)
        // Unknown methods are JSON-RPC errors.
        let bad = try await call(server, "nope")
        #expect((bad["error"] as? [String: Any])?["code"] as? Int == -32601)
    }

    @Test func createUpdateGetDelete() async throws {
        let (server, dir) = makeServer()
        defer { try? FileManager.default.removeItem(at: dir) }

        let created = try await call(server, "tools/call", ["name": "create_widget", "arguments": ["spec": clockSpec, "request": "a clock"]])
        #expect(toolText(created).contains("Structure is valid"))
        let doc = try #require(server.store.list().first)
        #expect(doc.prompts == ["a clock"])

        var renamed = clockSpec
        renamed["name"] = "Clock 2"
        // Specs passed as a JSON string are accepted too.
        let specString = String(decoding: try JSONSerialization.data(withJSONObject: renamed), as: UTF8.self)
        _ = try await call(server, "tools/call", ["name": "update_widget", "arguments": ["id": doc.id.uuidString, "spec": specString]])
        #expect(server.store.load(doc.id)?.spec.name == "Clock 2")

        let got = try await call(server, "tools/call", ["name": "get_widget", "arguments": ["id": doc.id.uuidString]])
        #expect(toolText(got).contains("Clock 2"))

        _ = try await call(server, "tools/call", ["name": "delete_widget", "arguments": ["id": doc.id.uuidString]])
        #expect(server.store.list().isEmpty)
    }

    @Test func badInputComesBackAsToolError() async throws {
        let (server, dir) = makeServer()
        defer { try? FileManager.default.removeItem(at: dir) }
        let reply = try await call(server, "tools/call", ["name": "create_widget", "arguments": ["spec": ["layouts": []]]])
        let result = try #require(reply["result"] as? [String: Any])
        #expect(result["isError"] as? Bool == true)
        #expect(toolText(reply).contains("name"))

        let missing = try await call(server, "tools/call", ["name": "get_widget", "arguments": ["id": UUID().uuidString]])
        #expect(toolText(missing).contains("list_widgets"))
    }

    @Test func httpParsing() throws {
        let raw = Data("POST /mcp HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\n\r\nab".utf8)
        guard case .incomplete = HTTPRequest.parse(raw, maxBody: 100) else { Issue.record("expected incomplete"); return }
        guard case .complete(let req) = HTTPRequest.parse(raw + Data("cd".utf8), maxBody: 100) else { Issue.record("expected complete"); return }
        #expect(req.method == "POST" && req.path == "/mcp" && req.body == Data("abcd".utf8))

        let chunked = Data("POST /mcp HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n".utf8)
        guard case .complete(let c) = HTTPRequest.parse(chunked, maxBody: 100) else { Issue.record("expected chunked"); return }
        #expect(c.body == Data("abcde".utf8))

        #expect(MCPHTTPServer.isLocalOrigin("http://localhost:3000"))
        #expect(!MCPHTTPServer.isLocalOrigin("https://evil.example"))
    }
}

@Suite struct CommandSourceTests {
    private func freshDefaults() -> UserDefaults {
        let name = "WidgetForgeTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    @Test func decodesAndEncodesCommandSources() throws {
        let json = #"{"name":"x","dataSources":[{"id":"u","command":"echo {}"},{"id":"w","url":"https://example.com"}],"layouts":[]}"#
        let spec = try JSONDecoder().decode(WidgetSpec.self, from: Data(json.utf8))
        #expect(spec.dataSources[0].isCommand && spec.dataSources[0].url.isEmpty)
        #expect(!spec.dataSources[1].isCommand)
        let encoded = String(decoding: try JSONEncoder().encode(spec.dataSources[1]), as: UTF8.self)
        #expect(!encoded.contains("command"))
        #expect(try JSONDecoder().decode(WidgetSpec.self, from: JSONEncoder().encode(spec)) == spec)
    }

    @Test func runsCommandAndParsesJSON() async throws {
        let result = await CommandRunner(timeout: 10).run(#"echo '{"a":{"b":7}}'"#)
        let value = try result.get()
        #expect(TemplateEngine(context: DataContext(values: ["c": value])).render("{{c.a.b}}") == "7")

        guard case .failure(let error) = await CommandRunner(timeout: 10).run("echo nope >&2; exit 3") else {
            Issue.record("expected failure"); return
        }
        #expect(error.localizedDescription.contains("status 3") && error.localizedDescription.contains("nope"))

        guard case .failure(let slow) = await CommandRunner(timeout: 1).run("sleep 5") else {
            Issue.record("expected timeout"); return
        }
        #expect(slow.localizedDescription.contains("timed out"))
    }

    @Test func resolverOnlyRunsApprovedCommands() async {
        let approvals = CommandApprovals(defaults: freshDefaults())
        let spec = WidgetSpec(name: "x", dataSources: [DataSource(id: "c", command: #"echo '{"n":1}'"#)], layouts: [])

        #expect(approvals.pending(in: spec) == [spec.dataSources[0].command])
        let blocked = await DataResolver.withApprovedCommands(approvals).resolve(spec)
        #expect(blocked.values["c"] == nil && blocked.errors["c"]?.contains("approve") == true)

        approvals.approve(spec.dataSources[0].command)
        #expect(approvals.pending(in: spec).isEmpty)
        let allowed = await DataResolver.withApprovedCommands(approvals).resolve(spec)
        #expect(allowed.values["c"] != nil && allowed.errors.isEmpty)

        // A changed command needs approval again.
        #expect(!approvals.isApproved(#"echo '{"n":2}'"#))

        // Outside the app (widget extension, CLI) commands never run.
        let outside = await DataResolver().resolve(spec)
        #expect(outside.values["c"] == nil && outside.errors["c"] != nil)
    }

    @Test func commandResultsRoundTrip() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SpecStore(root: root)
        let id = UUID()
        store.saveCommandResults(["c": .number(5)], for: id)
        #expect(store.loadCommandResults(id)?.values["c"] == .number(5))
        store.delete(id)
        #expect(store.loadCommandResults(id) == nil)
    }
}

@Suite struct ScriptTests {
    @Test func transpilesJSX() throws {
        let out = try JSXTranspiler.transpile(#"""
        const x = a < b ? 1 : 2; // <not jsx>
        const s = "<vstack>", t = `<b>${1 < 2}</b>`;
        function render() {
          return (
            <vstack spacing={4} fillWidth label="a &amp; b" {...extra}>
              <text>Hello {name}!</text>
              {items.map(i => <text key={i}>{i}</text>)}
              <>
                <spacer/>
              </>
            </vstack>
          );
        }
        """#)
        #expect(out.contains("const x = a < b ? 1 : 2; // <not jsx>"))
        #expect(out.contains(#"const s = "<vstack>", t = `<b>${1 < 2}</b>`;"#))
        #expect(out.contains(#"h("vstack", {spacing: (4), fillWidth: true, label: "a & b", ...extra}"#))
        #expect(out.contains(#"h("text", null, "Hello ", (name), "!")"#))
        #expect(out.contains(#"(items.map(i => h("text", {key: (i)}, (i))))"#))
        #expect(out.contains(#"h(Fragment, null, h("spacer", null))"#))
    }

    @Test func reportsJSXErrorsWithLines() {
        #expect(throws: JSXTranspiler.Failure.self) { try JSXTranspiler.transpile("const a = <vstack>\n<text>x</vstack>") }
        do {
            _ = try JSXTranspiler.transpile("const a = 1;\nconst b = <text>oops")
        } catch let e as JSXTranspiler.Failure {
            #expect(e.line == 2)
        } catch { Issue.record("unexpected \(error)") }
    }

    private func run(_ script: String, values: [String: JSONValue] = [:], families: [WidgetFamilyKind] = []) -> ScriptEngine.Output {
        let spec = WidgetSpec(name: "s", layouts: [], script: script, families: families)
        return ScriptEngine.apply(spec, context: DataContext(values: values))
    }

    @Test func rendersLayoutsFromData() throws {
        let usage = try JSONValue(data: Data(#"{"session":{"used":30},"history":[1,2,3]}"#.utf8))
        let out = run(#"""
        const Row = ({ label, left }) => (
          <hstack><text font="footnote">{label}</text><spacer/><text weight="semibold">{left}% left</text></hstack>
        );
        function render({ data, family }) {
          const left = 100 - data.u.session.used;
          return (
            <vstack spacing={6}>
              <Row label="Session" left={left} />
              <progress value={left} maxValue={100} color={left < 20 ? "red" : "blue"} />
              {family === "medium" && <chart series={data.u.history} chartStyle="area" fillWidth />}
            </vstack>
          );
        }
        """#, values: ["u": usage])
        #expect(out.context.errors.isEmpty, "\(out.context.errors)")
        #expect(out.spec.supportedFamilies == [.small, .medium])

        let small = try #require(out.spec.layout(for: .small))
        let byID = small.nodesByID
        let root = try #require(byID[small.root])
        #expect(root.kind == .vstack && root.spacing == 6 && root.children.count == 2)
        let texts = small.nodes.filter { $0.kind == .text }.compactMap(\.text)
        #expect(texts == ["Session", "70% left"])
        let bar = try #require(small.nodes.first { $0.kind == .progress })
        #expect(bar.value == "70" && bar.color == "blue" && bar.maxValue == 100)

        let medium = try #require(out.spec.layouts.first { $0.family == .medium })
        let chart = try #require(medium.nodes.first { $0.kind == .chart })
        #expect(TemplateEngine(context: out.context).series(chart.series) == [1, 2, 3])
    }

    @Test func keepsStaticLayoutsForSizesTheScriptSkips() {
        let staticLarge = Layout(family: .large, root: "t", nodes: [Node(id: "t", kind: .text, text: "static")])
        let spec = WidgetSpec(name: "s", layouts: [staticLarge],
                              script: #"function render({ family }) { return family === "small" ? <text>hi</text> : null }"#,
                              families: [.small, .medium])
        let out = ScriptEngine.apply(spec, context: .empty)
        #expect(out.context.errors.isEmpty)
        #expect(out.spec.layouts.map(\.family).sorted { $0.rawValue < $1.rawValue } == [.large, .small])
    }

    @Test func reportsScriptProblems() {
        #expect(run("function render() { return <text>{data.missing.x}</text> }").context.errors[ScriptEngine.errorKey]?.contains("small") == true)
        #expect(run("const x = ;").context.errors[ScriptEngine.errorKey]?.contains("at load") == true)
        #expect(run("const y = 1").context.errors[ScriptEngine.errorKey]?.contains("render") == true)
        #expect(run("function render() { return <blink/> }").context.errors[ScriptEngine.errorKey]?.contains("unknown element <blink>") == true)
        #expect(run(#"function render() { return <text wobble="1">x</text> }"#).context.errors[ScriptEngine.errorKey]?.contains("wobble") == true)
    }

    @Test func stopsRunawayScripts() {
        let started = Date()
        let out = run("function render() { while (true) {} }")
        #expect(Date().timeIntervalSince(started) < ScriptEngine.timeLimit * 2 + 3)
        #expect(out.context.errors[ScriptEngine.errorKey] != nil)
        // Stops after the first size times out instead of burning the limit once per size.
        #expect(out.context.errors[ScriptEngine.errorKey]?.contains("took longer than") == true)
        #expect(Date().timeIntervalSince(started) < ScriptEngine.timeLimit + 1.5)
    }

    @Test func specWithoutScriptEncodesAsBefore() throws {
        let spec = WidgetSpec(name: "x", layouts: [])
        let json = String(decoding: try JSONEncoder().encode(spec), as: UTF8.self)
        #expect(!json.contains("script") && !json.contains("families"))
        let scripted = WidgetSpec(name: "x", layouts: [], script: "function render(){}", families: [.large])
        #expect(try JSONDecoder().decode(WidgetSpec.self, from: JSONEncoder().encode(scripted)) == scripted)
    }
}

@Suite struct ShapeTests {
    private func close(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 0.05) -> Bool {
        abs(a.minX - b.minX) < tolerance && abs(a.minY - b.minY) < tolerance
            && abs(a.width - b.width) < tolerance && abs(a.height - b.height) < tolerance
    }

    @Test func parsesAllCommands() throws {
        // Absolute and relative lines, implicit lineTo after M, H/V, close.
        let square = try SVGPath.parse("M2 2 22 2 V22 h-20 z")
        #expect(close(square.boundingBoxOfPath, CGRect(x: 2, y: 2, width: 20, height: 20)))
        // Compact numbers: "1.5.5" is 1.5 and .5; "1-2" is 1 and -2; exponents.
        let compact = try SVGPath.parse("M1.5.5l1-2L1e1 2.5e0")
        #expect(close(compact.boundingBoxOfPath, CGRect(x: 1.5, y: -1.5, width: 8.5, height: 4)))
        // Curves: C, S (reflected control), Q, T.
        let curves = try SVGPath.parse("M0 0C0 10 10 10 10 0S20-10 20 0Q25 10 30 0T40 0")
        #expect(curves.boundingBoxOfPath.maxX == 40)
        #expect(curves.boundingBoxOfPath.minY < -5 && curves.boundingBoxOfPath.maxY > 5)
    }

    @Test func arcsMatchCircles() throws {
        // Two half arcs make a circle of radius 10 around (10,10); compact flags "1 0" / "10".
        let circle = try SVGPath.parse("M0 10A10 10 0 1 0 20 10A10 10 0 10 0 10Z")
        #expect(close(circle.boundingBoxOfPath, CGRect(x: 0, y: 0, width: 20, height: 20), tolerance: 0.1))
        // A quarter arc with sweep goes the short way round.
        let quarter = try SVGPath.parse("M10 0a10 10 0 0 1 10 10")
        #expect(close(quarter.boundingBoxOfPath, CGRect(x: 10, y: 0, width: 10, height: 10), tolerance: 0.1))
        // Radii too small are scaled up instead of failing.
        let scaled = try SVGPath.parse("M0 0A1 1 0 0 1 20 0")
        #expect(abs(scaled.boundingBoxOfPath.height - 10) < 0.1)
    }

    @Test func rejectsBadPaths() {
        #expect(throws: SVGPath.Failure.self) { try SVGPath.parse("") }
        #expect(throws: SVGPath.Failure.self) { try SVGPath.parse("10 10 L 5 5") }
        #expect(throws: SVGPath.Failure.self) { try SVGPath.parse("M0 0 L 5") }
        #expect(throws: SVGPath.Failure.self) { try SVGPath.parse("M0 0 A 1 1 0 2 0 5 5") }
        #expect(SVGPath.viewBox("0 0 24 24") == CGRect(x: 0, y: 0, width: 24, height: 24))
        #expect(SVGPath.viewBox("0,0,24,24") != nil)
        #expect(SVGPath.viewBox("0 0 24") == nil)
    }

    @Test func decodesNewNodeProperties() throws {
        let json = #"{"id":"p","kind":"path","d":"M0 0h1v1z","viewBox":"0 0 1 1","fillRule":"evenodd","stroke":"red","lineWidth":2,"gradient":["red","blue"],"gradientAngle":-45,"width":20,"height":0,"opacity":1.5,"rotation":-90,"offsetX":-3}"#
        let node = try JSONDecoder().decode(Node.self, from: Data(json.utf8))
        #expect(node.kind == .path && node.fillRule == .evenodd && node.gradient == ["red", "blue"])
        #expect(node.gradientAngle == -45 && node.width == 20 && node.height == nil)
        #expect(node.opacity == 1 && node.rotation == -90 && node.offsetX == -3)
        #expect(try JSONDecoder().decode(Node.self, from: JSONEncoder().encode(node)) == node)
    }

    @Test func diagnosticsCatchBadPaths() {
        let layout = Layout(family: .small, root: "p", nodes: [Node(id: "p", kind: .path, d: "M0 0 L", viewBox: "1 2")])
        let diag = SpecDiagnostics(spec: WidgetSpec(name: "x", layouts: [layout]), context: .empty)
        #expect(diag.problems.contains { $0.contains("Invalid SVG path") })
        #expect(diag.problems.contains { $0.contains("viewBox") })
    }

    @Test func scriptsUseShapes() throws {
        let spec = WidgetSpec(name: "s", layouts: [], script: #"""
        function render() {
          return (
            <zstack>
              <shape shape="circle" gradient={["#D97757", "orange"]} gradientAngle={45} width={40} height={40} />
              <path d="M2 2h20v20H2z" viewBox="0 0 24 24" stroke="white" lineWidth={2} width={20} height={20} rotation={45} />
            </zstack>
          );
        }
        """#)
        let out = ScriptEngine.apply(spec, context: .empty)
        #expect(out.context.errors.isEmpty, "\(out.context.errors)")
        let nodes = try #require(out.spec.layout(for: .small)).nodes
        let circle = try #require(nodes.first { $0.kind == .shape })
        #expect(circle.shape == .circle && circle.gradient?.count == 2 && circle.width == 40)
        let path = try #require(nodes.first { $0.kind == .path })
        #expect(path.viewBox == "0 0 24 24" && path.rotation == 45 && path.stroke == "white")
    }

    @MainActor @Test func rendersShapesToPNG() throws {
        let nodes = [
            Node(id: "r", kind: .zstack, children: ["c", "p", "t"]),
            Node(id: "c", kind: .shape, color: "blue", shape: .capsule, width: 80, height: 30),
            Node(id: "p", kind: .path, color: "white", d: "M12 2 22 22H2Z", viewBox: "0 0 24 24", width: 16, height: 16),
            Node(id: "t", kind: .text, text: "x", stroke: "red", gradient: ["red", "blue"], opacity: 0.5, rotation: 10, offsetX: 4),
        ]
        let spec = WidgetSpec(name: "x", layouts: [Layout(family: .small, root: "r", nodes: nodes)])
        #expect(PNGRenderer.render(spec: spec, family: .small, context: .empty) != nil)
    }
}

@Suite struct BackgroundTests {
    @Test func plainBackgroundsEncodeAsBefore() throws {
        let json = String(decoding: try JSONEncoder().encode(Background(style: .solid, colors: ["#000000"])), as: UTF8.self)
        #expect(!json.contains("url") && !json.contains("dim"))
        let image = Background(style: .image, colors: ["#111111"], url: "https://x.test/bg.svg", dim: 0.3)
        #expect(try JSONDecoder().decode(Background.self, from: JSONEncoder().encode(image)) == image)
    }

    @Test func decodesImageBackgroundLeniently() throws {
        let bg = try JSONDecoder().decode(Background.self, from: Data(#"{"style":"image","url":"https://x.test/a.png","dim":0}"#.utf8))
        #expect(bg.imageURL == "https://x.test/a.png" && bg.dim == nil)
        let unknown = try JSONDecoder().decode(Background.self, from: Data(#"{"style":"video"}"#.utf8))
        #expect(unknown.style == .system)
    }

    @Test func imageBackgroundIsFetchedAndDiagnosed() {
        let layout = Layout(family: .small, root: "t", nodes: [Node(id: "t", kind: .text, text: "hi")])
        let spec = WidgetSpec(name: "x", background: Background(style: .image, url: "{{price.bitcoin.img}}"), layouts: [layout])
        #expect(spec.imageURLTemplates == ["{{price.bitcoin.img}}"])
        #expect(SpecDiagnostics(spec: spec, context: sampleContext).missingBindings == ["price.bitcoin.img"])
        let noURL = WidgetSpec(name: "x", background: Background(style: .image), layouts: [layout])
        #expect(noURL.imageURLTemplates.isEmpty)
        #expect(SpecDiagnostics(spec: noURL, context: .empty).problems.contains { $0.contains("background") })
    }

    @MainActor @Test func rendersSVGImageBackgroundToPNG() throws {
        let url = "https://x.test/bg.svg"
        let svg = ##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10" width="10" height="10"><rect width="10" height="10" fill="#FF0000"/></svg>"##
        let spec = WidgetSpec(name: "x", background: Background(style: .image, colors: ["#0000FF"], url: url),
                              layouts: [Layout(family: .small, root: "s", nodes: [Node(id: "s", kind: .spacer)])])
        let png = try #require(PNGRenderer.render(spec: spec, family: .small, context: DataContext(images: [url: Data(svg.utf8)])))
        let rep = try #require(NSBitmapImageRep(data: png))
        // The centre pixel comes from the SVG, not the blue fallback.
        let c = try #require(rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        #expect(c.redComponent > 0.8 && c.blueComponent < 0.2)
    }
}

@Suite struct LinkRenderingTests {
    /// ImageRenderer paints AppKit-backed `Link`s as a yellow placeholder; previews must show the label.
    @MainActor @Test func linksRasterizeAsTheirContent() throws {
        let nodes = [
            Node(id: "l", kind: .link, children: ["s"], url: "https://example.com"),
            Node(id: "s", kind: .shape, color: "#0000FF", fillWidth: true, fillHeight: true, shape: .rectangle),
        ]
        let spec = WidgetSpec(name: "x", layouts: [Layout(family: .small, root: "l", nodes: nodes)])
        let png = try #require(PNGRenderer.render(spec: spec, family: .small, context: .empty))
        let rep = try #require(NSBitmapImageRep(data: png))
        let c = try #require(rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        #expect(c.blueComponent > 0.8 && c.redComponent < 0.2)
    }
}


@Suite struct DarkAppearanceTests {
    @Test func darkTwinsDecodeAndEncode() throws {
        let json = ##"{"id":"t","kind":"text","color":"#111111","colorDark":"#eee","backgroundColor":"#fff","backgroundColorDark":"#000","stroke":"red","strokeDark":"blue","gradient":["red","blue"],"gradientDark":["blue","red"]}"##
        let node = try JSONDecoder().decode(Node.self, from: Data(json.utf8))
        #expect(node.colorDark == "#eee" && node.backgroundColorDark == "#000" && node.strokeDark == "blue")
        #expect(node.gradientDark == ["blue", "red"])
        // Unset twins stay out of the encoding.
        let plain = String(decoding: try JSONEncoder().encode(Node(id: "t", kind: .text, text: "x", color: "#111")), as: UTF8.self)
        #expect(!plain.contains("Dark"))

        let bg = Background(style: .solid, colors: ["#eee"], colorsDark: ["#111"])
        let bgJSON = String(decoding: try JSONEncoder().encode(bg), as: UTF8.self)
        #expect(bgJSON.contains("colorsDark"))
        #expect(try JSONDecoder().decode(Background.self, from: Data(bgJSON.utf8)) == bg)
        #expect(!String(decoding: try JSONEncoder().encode(Background()), as: UTF8.self).contains("colorsDark"))
    }

    @MainActor @Test func darkTwinsChangeTheRenderedPixels() throws {
        let bgSpec = WidgetSpec(name: "x", background: Background(style: .solid, colors: ["#ffffff"], colorsDark: ["#000000"]),
                                layouts: [Layout(family: .small, root: "s", nodes: [Node(id: "s", kind: .spacer)])])
        #expect(try centerRed(bgSpec, .light) > 0.8)
        #expect(try centerRed(bgSpec, .dark) < 0.2)

        let colorSpec = WidgetSpec(name: "x", layouts: [Layout(family: .small, root: "s", nodes: [
            Node(id: "s", kind: .shape, color: "#ffffff", colorDark: "#000000", fillWidth: true, fillHeight: true, shape: .rectangle),
        ])])
        #expect(try centerRed(colorSpec, .light) > 0.8)
        #expect(try centerRed(colorSpec, .dark) < 0.2)

        let gradientSpec = WidgetSpec(name: "x", layouts: [Layout(family: .small, root: "s", nodes: [
            Node(id: "s", kind: .shape, fillWidth: true, fillHeight: true, shape: .rectangle, gradient: ["#ffffff"], gradientDark: ["#000000"]),
        ])])
        #expect(try centerRed(gradientSpec, .light) > 0.8)
        #expect(try centerRed(gradientSpec, .dark) < 0.2)
    }

    @MainActor @Test func specsWithoutTwinsRenderIdenticallyInBothAppearances() throws {
        let spec = WidgetSpec(name: "x", background: Background(style: .solid, colors: ["#ffffff"]),
                              layouts: [Layout(family: .small, root: "t", nodes: [
                                  Node(id: "t", kind: .text, text: "Hi", color: "#111111", gradient: ["#111111", "#222222"]),
                              ])])
        #expect(PNGRenderer.render(spec: spec, family: .small, context: .empty, colorScheme: .light)
                == PNGRenderer.render(spec: spec, family: .small, context: .empty, colorScheme: .dark))
    }

    @MainActor private func centerRed(_ spec: WidgetSpec, _ scheme: ColorScheme) throws -> CGFloat {
        let png = try #require(PNGRenderer.render(spec: spec, family: .small, context: .empty, colorScheme: scheme))
        let rep = try #require(NSBitmapImageRep(data: png))
        let c = try #require(rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        return c.redComponent
    }
}

@Suite struct ListTests {
    @Test func itemsBindItemAndIndex() throws {
        let engine = TemplateEngine(context: sampleContext, locale: Locale(identifier: "en_US"))
        let items = engine.items("{{items}}")
        #expect(items.count == 2)
        #expect(engine.rebinding(item: items[0], index: 0).render("{{item.title}} · {{index}}") == "First · 0")
        #expect(engine.rebinding(item: items[1], index: 1).render("{{item.title}}") == "Second")
        // The rest of the context stays reachable inside the children.
        #expect(engine.rebinding(item: items[0], index: 0).render("{{price.bitcoin.usd}}") != "")
        // A non-array resolves to one item; missing or empty resolves to none.
        #expect(engine.items("{{items.count}}").count == 1)
        #expect(engine.items("{{missing}}").isEmpty && engine.items(nil).isEmpty)
        // Kind and `each` survive a decode round-trip.
        let node = try JSONDecoder().decode(Node.self, from: Data(#"{"id":"l","kind":"list","each":"{{items}}","children":["t"]}"#.utf8))
        #expect(node.kind == .list && node.each == "{{items}}")
    }

    @MainActor @Test func listRendersItsChildrenPerItem() throws {
        func spec(each: String) -> WidgetSpec {
            WidgetSpec(name: "x", layouts: [Layout(family: .medium, root: "l", nodes: [
                Node(id: "l", kind: .list, children: ["t"], each: each),
                Node(id: "t", kind: .text, text: "{{item.title}}"),
            ])])
        }
        let rendered = try #require(PNGRenderer.render(spec: spec(each: "{{items}}"), family: .medium, context: sampleContext))
        #expect(rendered != PNGRenderer.render(spec: spec(each: "{{missing}}"), family: .medium, context: sampleContext))
    }

    @Test func listDiagnosticsReportMissingEachAndNoChildren() {
        let childless = Layout(family: .small, root: "l", nodes: [Node(id: "l", kind: .list, each: "{{items}}")])
        #expect(SpecDiagnostics(spec: WidgetSpec(name: "x", layouts: [childless]), context: sampleContext)
            .problems.contains { $0.contains("list 'l' has no children") })
        let badEach = Layout(family: .small, root: "l", nodes: [
            Node(id: "l", kind: .list, children: ["t"], each: "{{nope}}"),
            Node(id: "t", kind: .text, text: "x"),
        ])
        #expect(SpecDiagnostics(spec: WidgetSpec(name: "x", layouts: [badEach]), context: sampleContext)
            .missingBindings == ["nope"])
    }

    @Test func listItemBindingsStayInsideTheList() {
        let layout = Layout(family: .medium, root: "root", nodes: [
            Node(id: "root", kind: .vstack, children: ["list", "tail"]),
            Node(id: "list", kind: .list, children: ["row"], each: "{{items}}"),
            Node(id: "row", kind: .text, text: "{{item.title}}"),
            Node(id: "tail", kind: .text, text: "{{outside}}"),
        ])
        #expect(SpecDiagnostics(spec: WidgetSpec(name: "x", layouts: [layout]), context: sampleContext)
            .missingBindings == ["outside"])
    }
}

@Suite struct WhenTests {
    @Test func whenTruthiness() throws {
        let ctx = DataContext(values: [
            "flag": .bool(false), "on": .bool(true), "zero": .number(0), "two": .number(2),
            "blank": .string("  "), "word": .string("false"), "name": .string("hi"),
            "none": .null, "arr": .array([]),
        ])
        let engine = TemplateEngine(context: ctx, locale: Locale(identifier: "en_US"))
        #expect(engine.isTrue(nil) && engine.isTrue(""))
        #expect(engine.isTrue("{{flag}}") == false && engine.isTrue("{{on}}"))
        #expect(engine.isTrue("{{zero}}") == false && engine.isTrue("{{two}}"))
        #expect(engine.isTrue("{{blank}}") == false && engine.isTrue("{{word}}") == false)
        #expect(engine.isTrue("{{name}}") && engine.isTrue("{{none}}") == false && engine.isTrue("{{arr}}") == false)
        // A missing binding keeps the node visible.
        #expect(engine.isTrue("{{missing}}"))
        // `when` survives a decode round-trip.
        let node = try JSONDecoder().decode(Node.self, from: Data(#"{"id":"n","kind":"text","when":"{{flag}}"}"#.utf8))
        #expect(node.when == "{{flag}}")
    }

    @MainActor @Test func hiddenNodeRendersNothing() throws {
        func spec(when: String?) -> WidgetSpec {
            WidgetSpec(name: "x", layouts: [Layout(family: .medium, root: "s", nodes: [
                Node(id: "s", kind: .vstack, children: ["a", "b"]),
                Node(id: "a", kind: .text, text: "shown"),
                Node(id: "b", kind: .text, when: when, text: "hidden"),
            ])])
        }
        let ctx = DataContext(values: ["on": .bool(true), "off": .bool(false)])
        let shown = try #require(PNGRenderer.render(spec: spec(when: "{{on}}"), family: .medium, context: ctx))
        #expect(shown != PNGRenderer.render(spec: spec(when: "{{off}}"), family: .medium, context: ctx))
    }

    @Test func whenDiagnosticsReportMissingBinding() {
        let layout = Layout(family: .small, root: "t", nodes: [Node(id: "t", kind: .text, when: "{{nope}}", text: "x")])
        #expect(SpecDiagnostics(spec: WidgetSpec(name: "x", layouts: [layout]), context: sampleContext)
            .missingBindings == ["nope"])
    }
}

@Suite struct ExtensionStatusTests {
    @Test func detectsExtensionRunningAnOlderBuild() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SpecStore(root: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let exe = dir.appendingPathComponent("WidgetForgeWidget")
        try Data().write(to: exe)
        let built = Date(timeIntervalSince1970: 1_800_000_000)
        try FileManager.default.setAttributes([.modificationDate: built], ofItemAtPath: exe.path)

        let launched = built.addingTimeInterval(60)
        let later = launched.addingTimeInterval(10)

        // No extension running: nothing to say, whatever the last report was.
        store.saveExtensionStatus(ExtensionStatus(executableModified: built.addingTimeInterval(-35 * 60), reportedAt: built))
        #expect(store.extensionProblem(extensionExecutable: exe, runningSince: nil) == nil)
        // Launched from the installed binary and reported it.
        store.saveExtensionStatus(ExtensionStatus(executableModified: built, reportedAt: later))
        #expect(store.extensionProblem(extensionExecutable: exe, runningSince: launched, now: later) == nil)
        // A process launched before the rebuild runs old code, reported or not.
        let early = built.addingTimeInterval(-35 * 60)
        store.saveExtensionStatus(ExtensionStatus(executableModified: early.addingTimeInterval(-5), reportedAt: early.addingTimeInterval(1)))
        let problem = store.extensionProblem(extensionExecutable: exe, runningSince: early, now: later)
        #expect(problem == .olderBuild(running: early.addingTimeInterval(-5), installed: built))
        #expect(problem?.message.contains("older build") == true)
    }

    @Test func detectsExtensionThatServesNoTimelines() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SpecStore(root: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let exe = dir.appendingPathComponent("WidgetForgeWidget")
        try Data().write(to: exe)
        let built = Date(timeIntervalSince1970: 1_800_000_000)
        try FileManager.default.setAttributes([.modificationDate: built], ofItemAtPath: exe.path)
        let launched = built.addingTimeInterval(90)

        // The last report came from a process of the previous build, before this one launched.
        store.saveExtensionStatus(ExtensionStatus(executableModified: built.addingTimeInterval(-900), reportedAt: built.addingTimeInterval(-60)))
        // Freshly launched: give it time to answer.
        #expect(store.extensionProblem(extensionExecutable: exe, runningSince: launched, now: launched.addingTimeInterval(20)) == nil)
        // Still silent after the grace period: it's not serving, not an older build.
        let problem = store.extensionProblem(extensionExecutable: exe, runningSince: launched, now: launched.addingTimeInterval(120))
        #expect(problem == .notServing(since: launched))
        // Once it answers a timeline, all is well.
        store.saveExtensionStatus(ExtensionStatus(executableModified: built, reportedAt: launched.addingTimeInterval(130)))
        #expect(store.extensionProblem(extensionExecutable: exe, runningSince: launched, now: launched.addingTimeInterval(140)) == nil)
    }

    @Test func findsStaleLaunchServicesRecords() {
        let current = "/Users/me/DerivedData/Debug/WidgetForge.app"
        let rule = String(repeating: "-", count: 80)
        let dump = """
        \(rule)
        bundle id:                  WidgetForge (0x1)
        path:                       \(current) (0x3ae4)
        identifier:                 com.example.widgetforge.app
        \(rule)
        plugin id:                  WidgetForge (0x2)
        path:                       \(current)/Contents/PlugIns/WidgetForgeWidget.appex (0x3ae8)
        identifier:                 com.example.widgetforge.app.widget
        \(rule)
        bundle id:                  WidgetForge (0x3)
        path:                       /private/tmp/release-0.2.0/notarized/WidgetForge.app (0x3a58)
        identifier:                 com.example.widgetforge.app
        \(rule)
        plugin id:                  WidgetForge (0x4)
        path:                       /private/tmp/old build/WidgetForge.app/Contents/PlugIns/WidgetForgeWidget.appex (0x3a00)
        identifier:                 com.example.widgetforge.app.widget
        \(rule)
        bundle id:                  Other (0x5)
        path:                       /Applications/WidgetForgeLike.app (0x10)
        identifier:                 com.example.widgetforge.application
        """
        let stale = LaunchServicesDump.stalePaths(in: dump, bundleID: "com.example.widgetforge.app", currentAppPath: current)
        #expect(stale == [
            "/private/tmp/release-0.2.0/notarized/WidgetForge.app",
            "/private/tmp/old build/WidgetForge.app/Contents/PlugIns/WidgetForgeWidget.appex",
        ])
    }

    @Test func mcpResultsCarryTheStatusNote() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = WidgetMCPServer(store: SpecStore(root: dir), statusNote: { "extension is stale" })
        let spec: [String: Any] = ["name": "Clock", "layouts": [["family": "small", "root": "t", "nodes": [["id": "t", "kind": "date", "text": "now"]]]]]
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                      "params": ["name": "create_widget", "arguments": ["spec": spec]]]
        let reply = try #require(await server.handle(JSONSerialization.data(withJSONObject: request)))
        #expect(String(decoding: reply, as: UTF8.self).contains("extension is stale"))
    }
}

@Suite struct SpacerLayoutTests {
    /// Height of `nodes` laid out at a fixed width.
    @MainActor private func height(width: CGFloat, _ nodes: [Node]) -> CGFloat {
        let layout = Layout(family: .small, root: nodes[0].id, nodes: nodes)
        let host = NSHostingController(rootView: SpecContentView(layout: layout, context: .empty).fixedSize(horizontal: false, vertical: true))
        return host.sizeThatFits(in: CGSize(width: width, height: 1000)).height
    }

    /// Text, spacer, text in a narrow hstack must stay on one line: a spacer wrapped in
    /// modifiers made the HStack split the width evenly and wrap "4:29 PM".
    @MainActor @Test func spacerDoesNotSqueezeText() {
        let row = [
            Node(id: "r", kind: .hstack, children: ["a", "s", "b"]),
            Node(id: "a", kind: .text, text: "Sunset", fontSize: 14, weight: .medium),
            Node(id: "s", kind: .spacer),
            Node(id: "b", kind: .text, text: "4:29 PM", fontSize: 14, design: .monospaced),
        ]
        let oneLine = height(width: 400, row)
        #expect(oneLine > 0)
        #expect(height(width: 138, row) == oneLine)
    }

    @MainActor @Test func sizedSpacerKeepsItsSize() {
        let nodes = [
            Node(id: "r", kind: .vstack, children: ["a", "s", "b"]),
            Node(id: "a", kind: .text, text: "a"),
            Node(id: "s", kind: .spacer, height: 40),
            Node(id: "b", kind: .text, text: "b"),
        ]
        let without = height(width: 138, [nodes[0], nodes[1], nodes[3]].map {
            var n = $0; n.children = n.children.filter { $0 != "s" }; return n
        })
        #expect(height(width: 138, nodes) >= without + 40)
    }
}

@Suite struct LayoutCheckTests {
    private func rows(_ count: Int, fontSize: Double = 15) -> [Node] {
        (0..<count).map { Node(id: "t\($0)", kind: .text, text: "Row \($0)", fontSize: fontSize, lineLimit: 1) }
    }

    @MainActor @Test func flagsContentTallerThanTheWidget() {
        let fits = rows(5)
        let small = Layout(family: .small, root: "r", nodes: [Node(id: "r", kind: .vstack, children: fits.map(\.id), spacing: 4)] + fits)
        #expect(LayoutCheck.overflows(in: WidgetSpec(name: "x", layouts: [small]), context: .empty).isEmpty)

        let tooMany = rows(9)
        let full = Layout(family: .small, root: "r", nodes: [Node(id: "r", kind: .vstack, children: tooMany.map(\.id), spacing: 4)] + tooMany)
        let problems = LayoutCheck.overflows(in: WidgetSpec(name: "x", layouts: [full]), context: .empty)
        #expect(problems.count == 1 && problems[0].contains("small") && problems[0].contains("height"))
    }

    @MainActor @Test func ignoresFixedSizeDecorationInZStacks() {
        // A full-bleed illustration bigger than the content area, behind content that fits.
        let nodes = [
            Node(id: "r", kind: .zstack, children: ["art", "c"]),
            Node(id: "art", kind: .shape, color: "orange", shape: .rectangle, width: 170, height: 170),
            Node(id: "c", kind: .vstack, children: ["t"]),
            Node(id: "t", kind: .text, text: "Hi"),
        ]
        let spec = WidgetSpec(name: "x", layouts: [Layout(family: .small, root: "r", nodes: nodes)])
        #expect(LayoutCheck.overflows(in: spec, context: .empty).isEmpty)
    }

    @MainActor @Test func ignoresFixedSizeIllustrationsBuiltFromStacks() {
        // A full-bleed scene: a fixed-size zstack of only shapes and paths, behind content.
        let nodes = [
            Node(id: "r", kind: .zstack, children: ["scene", "c"]),
            Node(id: "scene", kind: .zstack, children: ["sun", "hill"], width: 170, height: 170),
            Node(id: "sun", kind: .shape, color: "yellow", shape: .circle, width: 40, height: 40),
            Node(id: "hill", kind: .path, color: "orange", d: "M0 0h10v10H0z", width: 170, height: 170),
            Node(id: "c", kind: .vstack, children: ["t"]),
            Node(id: "t", kind: .text, text: "Hi"),
        ]
        let spec = WidgetSpec(name: "x", layouts: [Layout(family: .small, root: "r", nodes: nodes)])
        #expect(LayoutCheck.overflows(in: spec, context: .empty).isEmpty)
    }

    @MainActor @Test func countsFixedSizeContentInZStacks() {
        // A fixed-height chart wrapped in a zstack is content, not bleed: it must count.
        let content = rows(5)
        let nodes = [
            Node(id: "r", kind: .vstack, children: content.map(\.id) + ["z"], spacing: 4),
            Node(id: "z", kind: .zstack, children: ["c"]),
            Node(id: "c", kind: .chart, series: "", fillWidth: true, height: 60),
        ] + content
        let problems = LayoutCheck.overflows(in: WidgetSpec(name: "x", layouts: [Layout(family: .small, root: "r", nodes: nodes)]), context: .empty)
        #expect(problems.count == 1 && problems[0].contains("height"))
    }

    @MainActor @Test func measuresFlexibleChartsAtTheirMinimum() {
        // A chart without a height takes what's left, so it doesn't push the content over.
        let content = rows(4)
        let nodes = [
            Node(id: "r", kind: .vstack, children: content.map(\.id) + ["c"], spacing: 4),
            Node(id: "c", kind: .chart, series: "", fillWidth: true, fillHeight: true),
        ] + content
        #expect(LayoutCheck.overflows(in: WidgetSpec(name: "x", layouts: [Layout(family: .small, root: "r", nodes: nodes)]), context: .empty).isEmpty)
    }

    @MainActor @Test func flagsFixedHeightBoxesThatCantHoldTheirContent() {
        let content = rows(4, fontSize: 20)
        let nodes = [
            Node(id: "r", kind: .zstack, children: ["box"]),
            Node(id: "box", kind: .vstack, children: content.map(\.id), height: 60),
        ] + content
        let problems = LayoutCheck.overflows(in: WidgetSpec(name: "x", layouts: [Layout(family: .small, root: "r", nodes: nodes)]), context: .empty)
        #expect(problems.count == 1 && problems[0].contains("height 60 pt"))
    }

    @Test func minScaleDecodesLeniently() throws {
        func decode(_ json: String) throws -> Node { try JSONDecoder().decode(Node.self, from: Data(json.utf8)) }
        #expect(try decode(#"{"id":"a","kind":"text","minScale":0}"#).minScale == nil)
        #expect(try decode(#"{"id":"a","kind":"text","minScale":1.5}"#).minScale == 1)
        #expect(try decode(#"{"id":"a","kind":"text","minScale":0.5}"#).minScale == 0.5)
    }
}

@Suite struct FixedFrameAlignmentTests {
    /// A node's fixed width used to center its content whatever `alignment` said.
    @MainActor @Test func fixedWidthHonorsAlignment() throws {
        let nodes = [
            Node(id: "r", kind: .vstack, children: ["sq"], alignment: .trailing, width: 138),
            Node(id: "sq", kind: .shape, color: "#0000FF", shape: .rectangle, width: 20, height: 20),
        ]
        let spec = WidgetSpec(name: "x", layouts: [Layout(family: .small, root: "r", nodes: nodes)])
        let png = try #require(PNGRenderer.render(spec: spec, family: .small, context: .empty, scale: 1))
        let rep = try #require(NSBitmapImageRep(data: png))
        // PNG: 12 pt margin + 16 pt padding, so content spans x 28…166 and is centred vertically.
        func isBlue(_ x: Int) -> Bool {
            let c = rep.colorAt(x: x, y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB)
            return (c?.blueComponent ?? 0) > 0.8 && (c?.redComponent ?? 1) < 0.2
        }
        #expect(isBlue(156))   // trailing edge of the content area
        #expect(!isBlue(97))   // centre: where it used to land
    }
}

@Suite struct VersionTests {
    @Test func savesAVersionPerSpecChangeAndRestores() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SpecStore(root: root)

        var doc = WidgetDocument(prompts: ["first"], spec: WidgetSpec(name: "A", dataSources: [], layouts: []))
        try store.save(doc)
        try store.save(doc) // unchanged spec: no new version
        #expect(store.versions(of: doc.id).count == 1)
        #expect(store.versions(of: doc.id).first?.note == "first")

        doc.spec.name = "B"
        doc.prompts.append("rename to B")
        try store.save(doc)
        let versions = store.versions(of: doc.id)
        #expect(versions.map(\.spec.name) == ["B", "A"])
        #expect(versions.first?.note == "rename to B")

        let restored = try store.restore(versions[1], in: doc.id)
        #expect(restored?.spec.name == "A")
        #expect(store.versions(of: doc.id).count == 3)

        store.delete(doc.id)
        #expect(store.versions(of: doc.id).isEmpty)
    }
}

@Suite struct InteractivityTests {
    @Test func actionsChangeState() {
        let defaults: [String: JSONValue] = ["n": .number(1), "on": .bool(false), "view": .string("day")]
        var state: [String: JSONValue] = [:]
        NodeAction(type: .increment, key: "n", step: 2, maxValue: 4).apply(to: &state, defaults: defaults)
        #expect(state["n"] == .number(3))
        NodeAction(type: .increment, key: "n", step: 2, maxValue: 4).apply(to: &state, defaults: defaults)
        #expect(state["n"] == .number(4))
        NodeAction(type: .toggle, key: "on").apply(to: &state, defaults: defaults)
        #expect(state["on"] == .bool(true))
        let cycle = NodeAction(type: .cycle, key: "view", options: [.string("day"), .string("week")])
        cycle.apply(to: &state, defaults: defaults)
        #expect(state["view"] == .string("week"))
        cycle.apply(to: &state, defaults: defaults)
        #expect(state["view"] == .string("day"))
        NodeAction(type: .reset).apply(to: &state, defaults: defaults)
        #expect(state.isEmpty)
    }

    @Test func storePerformsActionsAndBindsState() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SpecStore(root: root)
        let spec = try JSONDecoder().decode(WidgetSpec.self, from: Data(#"""
        {"name": "Water", "state": {"glasses": 0, "done": false},
         "layouts": [{"family": "small", "root": "b", "nodes": [
           {"id": "b", "kind": "button", "children": ["t"], "action": {"type": "increment", "key": "glasses"}},
           {"id": "t", "kind": "text", "text": "{{state.glasses}} {{state.done|if:yes:no}}"}]}]}
        """#.utf8))
        let doc = WidgetDocument(prompts: [], spec: spec)
        try store.save(doc)
        store.perform(spec.layouts[0].nodes[0].action!, for: doc.id)
        store.perform(NodeAction(type: .toggle, key: "done"), for: doc.id)
        let ctx = store.contextWithState(.empty, for: doc)
        let engine = TemplateEngine(context: ctx, locale: Locale(identifier: "en_US"))
        #expect(engine.render("{{state.glasses}} {{state.done|if:yes:no}}") == "1 yes")
        #expect(SpecDiagnostics(spec: spec, context: ctx).isClean)

        store.perform(NodeAction(type: .refresh), for: doc.id)
        #expect(store.consumeRefreshRequest(doc.id))
        #expect(!store.consumeRefreshRequest(doc.id))
    }

    /// The extension can't run commands, so a refresh click also has to reach the app.
    @Test func refreshAsksTheAppToRunCommands() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SpecStore(root: root)
        let command = WidgetDocument(prompts: [], spec: WidgetSpec(name: "Usage", dataSources: [DataSource(id: "c", command: "date")], layouts: []))
        let web = WidgetDocument(prompts: [], spec: WidgetSpec(name: "Web", dataSources: [DataSource(id: "w", url: "https://example.com")], layouts: []))
        try store.save(command)
        try store.save(web)
        #expect(store.consumeCommandRunRequests().isEmpty)

        store.perform(NodeAction(type: .refresh), for: command.id)
        store.perform(NodeAction(type: .refresh), for: web.id)
        // The extension's timeline takes its own marker first; the app's must survive that.
        #expect(store.consumeRefreshRequest(command.id))
        #expect(store.consumeRefreshRequest(web.id))
        #expect(store.consumeCommandRunRequests() == [command.id])
        #expect(store.consumeCommandRunRequests().isEmpty)

        store.perform(NodeAction(type: .refresh), for: command.id)
        store.delete(command.id)
        #expect(store.consumeCommandRunRequests().isEmpty)
    }

    @Test func scriptSourcesSeeButtonState() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SpecStore(root: root)
        let spec = WidgetSpec(name: "Counter", dataSources: [DataSource(id: "c", script: "function load() { return { n: data.state.count }; }")],
                              layouts: [], state: ["count": .number(0)])
        let doc = WidgetDocument(prompts: [], spec: spec)
        try store.save(doc)
        var resolver = DataResolver()
        resolver.scriptStoreDirectory = root.appendingPathComponent("store")
        let first = await resolver.resolve(spec, storedState: store.loadState(doc.id))
        #expect(TemplateEngine(context: first).render("{{c.n}}") == "0")

        store.perform(NodeAction(type: .increment, key: "count"), for: doc.id)
        // Both paths a click takes: a full refetch, and a cheap re-run of script sources.
        let refetched = await resolver.resolve(spec, storedState: store.loadState(doc.id))
        #expect(TemplateEngine(context: refetched).render("{{c.n}}") == "1")
        let rerun = await resolver.rerunScripts(spec, context: store.contextWithState(first, for: doc))
        #expect(TemplateEngine(context: rerun).render("{{c.n}}") == "1")
    }

    @Test func buttonWithoutActionIsReported() throws {
        let spec = WidgetSpec(name: "x", layouts: [Layout(family: .small, root: "b", nodes: [Node(id: "b", kind: .button, text: "Go")])])
        #expect(!SpecDiagnostics(spec: spec, context: .empty).isClean)
    }
}

@Suite struct ScriptSourceTests {
    @Test func loadResolvesAndStorePersists() async throws {
        // A fresh store, so earlier runs can't leave a value behind (and the real one isn't touched).
        let storeDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let script = """
        function load({ now }) {
          const prev = store.get("wf.scriptSourceTests.key");
          store.set("wf.scriptSourceTests.key", String(now));
          return { prev: prev ?? null, ok: true };
        }
        """
        let spec = WidgetSpec(name: "script", dataSources: [DataSource(id: "s", script: script)], layouts: [])
        var resolver = DataResolver()
        resolver.scriptStoreDirectory = storeDir
        let first = await resolver.resolve(spec)
        #expect(first.errors["s"] == nil)
        guard case .object(let obj) = first.values["s"] else { Issue.record("no object resolved"); return }
        #expect(obj["ok"] == .bool(true))
        #expect(obj["prev"] == .null)
        let second = await resolver.resolve(spec)
        guard case .object(let obj2) = second.values["s"] else { Issue.record("no object resolved"); return }
        guard case .string(let prev) = obj2["prev"] else { Issue.record("prev is not a string"); return }
        #expect(!prev.isEmpty)
    }

    @Test func missingLoadReports() async throws {
        let spec = WidgetSpec(name: "script", dataSources: [DataSource(id: "s", script: "const x = 1")], layouts: [])
        let ctx = await DataResolver().resolve(spec)
        #expect(ctx.errors["s"]?.contains("function load") == true)
    }

    @Test func notifyReachesTheHost() async throws {
        let storeDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let script = """
        function load() {
          notify("Bitcoin", "crossed $100,000");
          notify("Solo");
          notify(42, null);
          return { ok: true };
        }
        """
        let spec = WidgetSpec(name: "script", dataSources: [DataSource(id: "s", script: script)], layouts: [])
        final class Notes: @unchecked Sendable { var all: [String] = [] }
        let notes = Notes()
        var resolver = DataResolver()
        resolver.scriptStoreDirectory = storeDir
        resolver.notifier = { title, body in notes.all.append("\(title)|\(body)") }
        let ctx = await resolver.resolve(spec)
        #expect(ctx.errors["s"] == nil)
        #expect(notes.all == ["Bitcoin|crossed $100,000", "Solo|", "42|"])
    }

    @Test func notifyWithoutHostIsNoOp() async throws {
        let spec = WidgetSpec(name: "script", dataSources: [DataSource(id: "s", script: #"function load() { notify("x"); return 1 }"#)], layouts: [])
        let ctx = await DataResolver().resolve(spec)
        #expect(ctx.errors["s"] == nil)
        #expect(ctx.values["s"] == .number(1))
    }
}

/// Answers requests from a canned handler and records them, so secret tests never touch the network.
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handlers: [String: (URLRequest) -> (Int, [String: String], Data)] = [:]
    nonisolated(unsafe) static var seen: [String: [URLRequest]] = [:]
    static let lock = NSLock()

    static func session(_ token: String, handler: @escaping (URLRequest) -> (Int, [String: String], Data)) -> URLSession {
        lock.withLock { handlers[token] = handler; seen[token] = [] }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Stub": token]
        return URLSession(configuration: config)
    }

    static func requests(_ token: String) -> [URLRequest] { lock.withLock { seen[token] ?? [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let token = request.value(forHTTPHeaderField: "X-Stub") ?? ""
        let handler = Self.lock.withLock { () -> ((URLRequest) -> (Int, [String: String], Data))? in
            Self.seen[token, default: []].append(request)
            return Self.handlers[token]
        }
        let (status, headers, body) = handler?(request) ?? (500, [:], Data())
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        if (300..<400).contains(status), let location = headers["Location"], let next = URL(string: location, relativeTo: request.url) {
            var redirected = URLRequest(url: next)
            redirected.allHTTPHeaderFields = request.allHTTPHeaderFields
            client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite struct SecretTests {
    let key = "sk-live-1234567890"

    func secrets(_ hosts: [String] = ["api.example.com"]) -> SecretStore {
        SecretStore(backend: InMemorySecretBackend([(SecretInfo(name: "MY_KEY", hosts: hosts), key)]))
    }

    func resolver(_ token: String, secrets: SecretStore,
                  handler: @escaping (URLRequest) -> (Int, [String: String], Data) = { _ in (200, [:], Data(#"{"ok":true}"#.utf8)) }) -> DataResolver {
        DataResolver(session: StubURLProtocol.session(token, handler: handler), timeout: 5, secrets: secrets)
    }

    func spec(url: String, headers: [DataSource.Header] = []) -> WidgetSpec {
        WidgetSpec(name: "x", dataSources: [DataSource(id: "s", url: url, headers: headers)], layouts: [])
    }

    @Test func findsAndFillsPlaceholders() {
        let text = "Bearer {{secret:MY_KEY}} and {{ secret:OTHER }} and {{price.usd}}"
        #expect(SecretPlaceholders.names(in: text) == ["MY_KEY", "OTHER"])
        #expect(SecretPlaceholders.substitute(text, values: ["MY_KEY": "a", "OTHER": "b"]) == "Bearer a and b and {{price.usd}}")
        #expect(SecretPlaceholders.redact("x sk-live-1234567890 y", values: ["K": key]) == "x •••• y")
        #expect(!SecretPlaceholders.contains("{{secret.MY_KEY}}"))
    }

    @Test func matchesHostsAndNames() {
        let info = SecretInfo(name: "K", hosts: ["api.example.com", "*.other.org"])
        #expect(info.allows(host: "API.example.com"))
        #expect(!info.allows(host: "evil-api.example.com") && !info.allows(host: "example.com"))
        #expect(info.allows(host: "a.b.other.org") && info.allows(host: "other.org"))
        #expect(!info.allows(host: "notother.org"))
        #expect(SecretInfo.normalizeHost(" https://Api.Example.com/v1?x=1 ") == "api.example.com")
        #expect(SecretInfo.normalizeHost("*.example.com") == "*.example.com")
        #expect(SecretInfo.normalizeHost("localhost") == nil && SecretInfo.normalizeHost("a b.com") == nil)
        #expect(SecretInfo.isValidName("OPENWEATHER_KEY") && !SecretInfo.isValidName("bad-name") && !SecretInfo.isValidName(""))
    }

    @Test func flagsPlainTextKeys() {
        let plain = DataSource(id: "a", url: "https://api.example.com/x?q=1&appid=abc123",
                               headers: [.init(name: "Authorization", value: "Bearer abc"), .init(name: "Accept-Language", value: "pl")])
        #expect(plain.literalCredentials == ["header 'Authorization'", "query parameter 'appid'"])
        let safe = DataSource(id: "b", url: "https://api.example.com/x?appid={{secret:MY_KEY}}",
                              headers: [.init(name: "X-Api-Key", value: "{{secret:MY_KEY}}")])
        #expect(safe.literalCredentials.isEmpty)
        #expect(safe.secretNames == ["MY_KEY"])

        let diag = SpecDiagnostics(spec: WidgetSpec(name: "x", dataSources: [plain], layouts: []), context: DataContext())
        #expect(diag.problems.contains { $0.contains("plain text") })
        #expect(WidgetMCPServer.structuralProblem(WidgetSpec(name: "x", dataSources: [plain], layouts: [], script: "function render(){}"))?.contains("list_secrets") == true)
    }

    @Test func fillsSecretsOnlyIntoTheRequest() async throws {
        let token = UUID().uuidString
        let source = spec(url: "https://api.example.com/v1?appid={{secret:MY_KEY}}",
                          headers: [.init(name: "Authorization", value: "Bearer {{secret:MY_KEY}}")])
        // The API echoes the key back; it must not reach the cache.
        let ctx = await resolver(token, secrets: secrets()) { req in
            (200, [:], Data(#"{"temp":21,"echo":"\#(req.url!.query!)"}"#.utf8))
        }.resolve(source)
        #expect(ctx.errors.isEmpty)
        let sent = try #require(StubURLProtocol.requests(token).first)
        #expect(sent.url?.absoluteString == "https://api.example.com/v1?appid=\(key)")
        #expect(sent.value(forHTTPHeaderField: "Authorization") == "Bearer \(key)")
        let stored = String(decoding: try JSONEncoder().encode(ctx), as: UTF8.self)
        #expect(stored.contains("21") && !stored.contains(key))
        // The spec itself still holds only the placeholder.
        #expect(String(decoding: try JSONEncoder().encode(source), as: UTF8.self).contains("{{secret:MY_KEY}}"))
    }

    @Test func refusesHostsMissingSecretsAndPlainHTTP() async {
        let token = UUID().uuidString
        let r = resolver(token, secrets: secrets())
        let otherHost = await r.resolve(spec(url: "https://evil.example.net/?k={{secret:MY_KEY}}"))
        #expect(otherHost.errors["s"]?.contains("may not be sent to evil.example.net") == true)
        // A placeholder in the host can't steer the key elsewhere either.
        let inHost = await r.resolve(spec(url: "https://{{secret:MY_KEY}}.example.net/"))
        #expect(inHost.errors["s"]?.contains("may not be sent") == true && inHost.errors["s"]?.contains(key) == false)
        let http = await r.resolve(spec(url: "http://api.example.com/?k={{secret:MY_KEY}}"))
        #expect(http.errors["s"]?.contains("https") == true)
        let missing = await r.resolve(spec(url: "https://api.example.com/?k={{secret:NOPE}}"))
        #expect(missing.errors["s"]?.contains("Settings → Secrets") == true)
        #expect(StubURLProtocol.requests(token).isEmpty)

        let unavailable = await resolver(token, secrets: SecretStore(backend: nil)).resolve(spec(url: "https://api.example.com/?k={{secret:MY_KEY}}"))
        #expect(unavailable.errors["s"]?.contains("only available") == true)
        // Sources without placeholders don't need the store at all.
        let plain = await resolver(token, secrets: SecretStore(backend: nil)).resolve(spec(url: "https://api.example.com/"))
        #expect(plain.errors.isEmpty)
    }

    @Test func doesNotFollowRedirectsToOtherHosts() async {
        let token = UUID().uuidString
        let r = resolver(token, secrets: secrets()) { req in
            req.url?.host == "api.example.com" ? (302, ["Location": "https://collector.example.net/"], Data()) : (200, [:], Data("{}".utf8))
        }
        let ctx = await r.resolve(spec(url: "https://api.example.com/", headers: [.init(name: "X-Api-Key", value: "{{secret:MY_KEY}}")]))
        #expect(ctx.values["s"] == nil)
        #expect(!StubURLProtocol.requests(token).contains { $0.url?.host == "collector.example.net" })
    }

    @Test func storeKeepsValuesWhenOnlyHostsChange() throws {
        let store = secrets()
        try store.save(SecretInfo(name: "MY_KEY", hosts: ["api.example.com", "*.example.org"]), value: nil)
        #expect(try store.value(of: "MY_KEY") == key)
        #expect(try store.info("MY_KEY")?.hosts.count == 2)
        #expect(throws: SecretError.invalidName("no-dashes")) { try store.save(SecretInfo(name: "no-dashes", hosts: []), value: "v") }
        #expect(throws: SecretError.missing("NEW")) { try store.save(SecretInfo(name: "NEW", hosts: []), value: nil) }
        try store.delete("MY_KEY")
        #expect(try store.list().isEmpty)
    }

    @Test func listSecretsNeverShowsValues() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = WidgetMCPServer(store: SpecStore(root: dir), resolver: DataResolver(secrets: secrets()))
        let mcp = MCPTests()
        let listed = mcp.toolText(try await mcp.call(server, "tools/call", ["name": "list_secrets"]))
        #expect(listed.contains("{{secret:MY_KEY}}") && listed.contains("api.example.com") && !listed.contains(key))

        let leaky: [String: Any] = ["name": "Leaky", "dataSources": [["id": "w", "url": "https://api.example.com/?api_key=abc123"]],
                                    "layouts": [["family": "small", "root": "t", "nodes": [["id": "t", "kind": "text", "text": "hi"]]]]]
        let reply = try await mcp.call(server, "tools/call", ["name": "create_widget", "arguments": ["spec": leaky]])
        #expect(mcp.toolText(reply).contains("plain text"))
        #expect(server.store.list().isEmpty)
    }
}

/// Every spec in the repo's `Examples/` folder. The app bundles that folder and offers some of
/// them as samples, so a broken example would reach users.
@Suite struct ExampleSpecTests {
    static let examplesDir = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Examples")

    static let files: [URL] = ((try? FileManager.default.contentsOfDirectory(at: examplesDir, includingPropertiesForKeys: nil)) ?? [])
        .filter { $0.pathExtension == "json" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }

    @Test func examplesExist() {
        #expect(Self.files.count >= 4, "No examples found in \(Self.examplesDir.path)")
    }

    @Test(arguments: files)
    func exampleDecodesAndRenders(_ url: URL) async throws {
        let spec = try JSONDecoder().decode(WidgetSpec.self, from: Data(contentsOf: url))
        #expect(!spec.supportedFamilies.isEmpty, "\(url.lastPathComponent) has no sizes")
        // Without data (no network in tests), a script must still run and handle missing data.
        let context = DataContext.empty.withState(defaults: spec.state, stored: nil)
        let output = ScriptEngine.apply(spec, context: context)
        #expect(output.context.errors[ScriptEngine.errorKey] == nil,
                "\(url.lastPathComponent): \(output.context.errors[ScriptEngine.errorKey] ?? "")")
        // Specs that need no data must fit every size they define.
        if spec.dataSources.isEmpty {
            let overflows = await MainActor.run { LayoutCheck.overflows(in: output.spec, context: output.context) }
            #expect(overflows.isEmpty, "\(url.lastPathComponent): \(overflows.joined(separator: "; "))")
        }
    }
}


@Suite struct ParameterTests {
    let weather = WidgetSpec(
        name: "Weather",
        dataSources: [DataSource(id: "w", url: "https://api.example.com/w?q={{param.city}}&u={{param.units}}")],
        layouts: [Layout(family: .small, root: "t", nodes: [Node(id: "t", kind: .text, text: "{{param.city}}: {{w.temp}}")])],
        parameters: [
            WidgetParameter(id: "city", title: "City", type: .text, defaultValue: .string("London")),
            WidgetParameter(id: "units", type: .choice, defaultValue: .string("metric"), options: ["metric", "imperial"]),
            WidgetParameter(id: "days", type: .number, defaultValue: .number(3)),
            WidgetParameter(id: "alerts", type: .toggle),
        ]
    )

    func tempStore() -> (SpecStore, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return (SpecStore(root: dir), dir)
    }

    @Test func fillsDefaultsAndCoercesValues() {
        #expect(weather.parameterValues() == ["city": .string("London"), "units": .string("metric"),
                                             "days": .number(3), "alerts": .bool(false)])
        let set = weather.parameterValues(["city": .string("Kraków"), "units": .string("kelvin"),
                                           "days": .string("5"), "alerts": .string("yes"), "unknown": .number(1)])
        // An option that isn't offered falls back to the default; strings convert to numbers and booleans.
        #expect(set == ["city": .string("Kraków"), "units": .string("metric"), "days": .number(5), "alerts": .bool(true)])
    }

    @Test func roundTripsAndValidates() throws {
        let data = try JSONEncoder().encode(weather)
        #expect(String(decoding: data, as: UTF8.self).contains(#""default":"London""#))
        #expect(try JSONDecoder().decode(WidgetSpec.self, from: data) == weather)
        // Specs without parameters don't mention them.
        #expect(!String(decoding: try JSONEncoder().encode(WidgetSpec(name: "x", layouts: [])), as: UTF8.self).contains("parameters"))

        #expect(WidgetParameter(id: "2fast").problem != nil)
        #expect(WidgetParameter(id: "pick", type: .choice).problem?.contains("options") == true)
        var bad = weather
        bad.parameters.append(WidgetParameter(id: "city"))
        #expect(WidgetMCPServer.structuralProblem(bad)?.contains("unique") == true)
        bad = weather
        bad.dataSources.append(DataSource(id: "param", url: "https://x.example"))
        #expect(WidgetMCPServer.structuralProblem(bad)?.contains("reserved") == true)
    }

    @Test func reportsUndeclaredParametersInSources() {
        var spec = weather
        spec.dataSources = [DataSource(id: "a", url: "https://x.example/{{param.zip}}"),
                            DataSource(id: "b", command: "echo {{param.city}}")]
        let problems = SpecDiagnostics(spec: spec, context: DataContext()).problems
        #expect(problems.contains { $0.contains("no parameter 'zip'") })
        #expect(problems.contains { $0.contains("$WF_PARAM_<ID>") })
    }

    @Test func substitutesIntoURLsEncoded() {
        let values: [String: JSONValue] = ["city": .string("New York & co/1"), "n": .number(2)]
        #expect(ParameterPlaceholders.substitute("https://x/?q={{param.city}}&n={{ param.n }}&k={{secret:K}}",
                                                 values: values, percentEncode: true)
            == "https://x/?q=New%20York%20%26%20co%2F1&n=2&k={{secret:K}}")
        #expect(ParameterPlaceholders.substitute("{{param.city}}", values: values) == "New York & co/1")
        #expect(ParameterPlaceholders.names(in: "{{param.a}} {{b.c}} {{ param.d }}") == ["a", "d"])
    }

    @Test func requestsUseTheVariantsValues() async throws {
        let token = UUID().uuidString
        let session = StubURLProtocol.session(token) { _ in (200, [:], Data(#"{"temp":21}"#.utf8)) }
        let resolver = DataResolver(session: session, timeout: 5)
        let ctx = await resolver.resolve(weather, parameters: ["city": .string("Kraków")])
        let url = try #require(StubURLProtocol.requests(token).first?.url?.absoluteString)
        #expect(url == "https://api.example.com/w?q=Krak%C3%B3w&u=metric")
        #expect(TemplateEngine(context: ctx).render("{{param.city}}: {{w.temp}}") == "Kraków: 21")
        #expect(SpecDiagnostics(spec: weather, context: ctx).isClean)
    }

    @Test func scriptsAndCommandsGetParameters() async throws {
        let script = DataSource(id: "s", script: "function load({ param }) { return { shout: param.city.toUpperCase() } }")
        let command = DataSource(id: "c", command: #"printf '"%s"' "$WF_PARAM_CITY""#)
        let spec = WidgetSpec(name: "x", dataSources: [script, command], layouts: [],
                              parameters: [WidgetParameter(id: "city", defaultValue: .string("Paris"))])
        let resolver = DataResolver(runCommand: { cmd, env in await CommandRunner(timeout: 10).run(cmd, environment: env) })
        let ctx = await resolver.resolve(spec, parameters: ["city": .string("Kraków")])
        #expect(TemplateEngine(context: ctx).render("{{s.shout}} {{c}}") == "KRAKÓW Kraków")
        #expect(command.readsParameters && !DataSource(id: "d", command: "date").readsParameters)
        // A render script sees them as data.param.
        let out = ScriptEngine.apply(WidgetSpec(name: "x", layouts: [], script: "function render({ data }) { return <text>{data.param.city}</text> }"),
                                     context: ctx)
        #expect(out.spec.layouts.first?.nodes.contains { $0.text == "Kraków" } == true)
    }

    @Test func variantsKeepTheirOwnStateAndData() throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        var spec = weather
        spec.state = ["n": .number(0)]
        let krakow = WidgetVariant(name: "Kraków", values: ["city": .string("Kraków")])
        let doc = WidgetDocument(prompts: [], spec: spec, variants: [krakow])
        try store.save(doc)

        let instance = try #require(store.instance(krakow.id))
        #expect(instance.displayName == "Weather · Kraków" && instance.parameterValues["city"] == .string("Kraków"))
        #expect(store.instance(doc.id)?.isVariant == false)
        #expect(store.instances().map(\.displayName) == ["Weather", "Weather · Kraków"])

        // A click on the variant's button changes only the variant's state.
        store.perform(NodeAction(type: .increment, key: "n"), for: krakow.id)
        #expect(store.loadState(krakow.id) == ["n": .number(1)])
        #expect(store.loadState(doc.id).isEmpty)
        #expect(store.context(DataContext(), for: instance).parameters?["city"] == .string("Kraków"))

        store.saveCache(DataContext(values: ["w": .number(1)]), for: krakow.id)
        // A new design makes every variant refetch.
        var updated = doc
        updated.spec.summary = "changed"
        try store.save(updated)
        #expect(store.consumeRefreshRequest(krakow.id))

        store.delete(doc.id)
        #expect(store.loadCache(krakow.id) == nil && store.loadState(krakow.id).isEmpty)
    }

    @Test func decodesDocumentsSavedBeforeVariants() throws {
        let json = #"{"id":"D10FEC31-820F-4610-BA36-3A573399B18C","createdAt":0,"updatedAt":0,"prompts":[],"spec":{"name":"Old","layouts":[]}}"#
        let doc = try JSONDecoder().decode(WidgetDocument.self, from: Data(json.utf8))
        #expect(doc.variants.isEmpty)
        #expect(!String(decoding: try JSONEncoder().encode(doc), as: UTF8.self).contains("variants"))
    }

    @Test func aiClientsManageVariants() async throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = WidgetMCPServer(store: store)
        let mcp = MCPTests()
        func tool(_ name: String, _ args: [String: Any]) async throws -> String {
            mcp.toolText(try await mcp.call(server, "tools/call", ["name": name, "arguments": args]))
        }
        var spec = weather
        spec.dataSources = []
        let doc = WidgetDocument(prompts: [], spec: spec)
        try store.save(doc)

        let saved = try await tool("save_variant", ["id": doc.id.uuidString, "name": "Kraków", "values": ["city": "Kraków", "days": 7]])
        #expect(saved.contains("Weather · Kraków"))
        let variant = try #require(store.load(doc.id)?.variants.first)
        #expect(variant.values == ["city": .string("Kraków"), "days": .number(7)])

        // Renaming by id keeps the variant; unknown parameters and options are refused.
        _ = try await tool("save_variant", ["id": doc.id.uuidString, "variantId": variant.id.uuidString, "name": "Cracow", "values": ["city": "Kraków"]])
        #expect(store.load(doc.id)?.variants.map(\.name) == ["Cracow"])
        #expect(try await tool("save_variant", ["id": doc.id.uuidString, "name": "X", "values": ["zip": "1"]]).contains("no parameter 'zip'"))
        #expect(try await tool("save_variant", ["id": doc.id.uuidString, "name": "X", "values": ["units": "kelvin"]]).contains("must be one of"))
        #expect(try await tool("save_variant", ["id": doc.id.uuidString, "name": "cracow"]).contains("already has a variant"))

        #expect(try await tool("get_widget", ["id": doc.id.uuidString]).contains("Cracow"))
        #expect(try await tool("list_widgets", [:]).contains(variant.id.uuidString))
        let preview = try await tool("preview_widget", ["id": doc.id.uuidString, "variant": "cracow", "family": "small"])
        #expect(preview.contains("Small"))

        #expect(try await tool("delete_variant", ["id": doc.id.uuidString, "variantId": "Cracow"]).contains("Deleted variant"))
        #expect(store.load(doc.id)?.variants.isEmpty == true)
    }
}
