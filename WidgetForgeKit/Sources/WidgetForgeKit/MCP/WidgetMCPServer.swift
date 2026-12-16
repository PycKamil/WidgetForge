import Foundation
import SwiftUI

/// MCP (Model Context Protocol) server that lets any AI client design widgets.
///
/// WidgetForge doesn't call a model itself. The client's model writes the WidgetSpec;
/// this server saves it, fetches its data, and reports unresolved bindings together
/// with real response samples, so the model can repair the spec on its own.
///
/// Transport-agnostic: `handle(_:)` takes one JSON-RPC message (or batch) and returns
/// the reply. `MCPHTTPServer` serves it over Streamable HTTP; the CLI serves it over stdio.
public final class WidgetMCPServer: Sendable {
    public static let protocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    public static let version = "0.1.0"

    public let store: SpecStore
    let resolver: DataResolver
    var secrets: SecretStore { resolver.secrets }
    /// Called after a widget is created, updated or deleted, with the affected id.
    let onChange: @Sendable (UUID?) async -> Void
    /// A warning about the environment (such as a stale widget extension) appended to results
    /// that render or save widgets, so the client knows the desktop may not match.
    let statusNote: @Sendable () async -> String?

    public init(store: SpecStore, resolver: DataResolver = DataResolver(),
                statusNote: @escaping @Sendable () async -> String? = { nil },
                onChange: @escaping @Sendable (UUID?) async -> Void = { _ in }) {
        self.store = store
        self.resolver = resolver
        self.statusNote = statusNote
        self.onChange = onChange
    }

    // MARK: - JSON-RPC

    struct RPCError: Error {
        var code: Int
        var message: String
    }

    /// Handles a JSON-RPC message or batch. Returns nil when there's nothing to send back
    /// (notifications and client responses).
    public func handle(_ data: Data) async -> Data? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) else {
            return Self.encode(Self.errorResponse(id: NSNull(), code: -32700, message: "Parse error"))
        }
        if let batch = obj as? [Any] {
            var replies: [Any] = []
            for message in batch {
                if let reply = await handleMessage(message) { replies.append(reply) }
            }
            return replies.isEmpty ? nil : Self.encode(replies)
        }
        return await handleMessage(obj).map(Self.encode)
    }

    func handleMessage(_ obj: Any) async -> [String: Any]? {
        guard let msg = obj as? [String: Any] else {
            return Self.errorResponse(id: NSNull(), code: -32600, message: "Invalid Request")
        }
        guard let method = msg["method"] as? String else {
            // A response to a server request (we never send any): nothing to do.
            if msg["result"] != nil || msg["error"] != nil { return nil }
            return Self.errorResponse(id: msg["id"] ?? NSNull(), code: -32600, message: "Invalid Request")
        }
        // Notifications (initialized, cancelled, …) carry no id and get no reply.
        guard let id = msg["id"], !(id is NSNull) else { return nil }
        let params = msg["params"] as? [String: Any] ?? [:]
        do {
            return ["jsonrpc": "2.0", "id": id, "result": try await dispatch(method: method, params: params)]
        } catch let e as RPCError {
            return Self.errorResponse(id: id, code: e.code, message: e.message)
        } catch {
            return Self.errorResponse(id: id, code: -32603, message: error.localizedDescription)
        }
    }

    func dispatch(method: String, params: [String: Any]) async throws -> [String: Any] {
        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String ?? ""
            return [
                "protocolVersion": Self.protocolVersions.contains(requested) ? requested : Self.protocolVersions[0],
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "widgetforge", "title": "WidgetForge", "version": Self.version],
                "instructions": DesignGuide.instructions,
            ]
        case "ping":
            return [:]
        case "tools/list":
            return ["tools": Self.tools]
        case "tools/call":
            guard let name = params["name"] as? String else { throw RPCError(code: -32602, message: "Missing tool name") }
            guard Self.tools.contains(where: { $0["name"] as? String == name }) else {
                throw RPCError(code: -32602, message: "Unknown tool: \(name)")
            }
            let args = params["arguments"] as? [String: Any] ?? [:]
            do {
                return try await callTool(name, args).json
            } catch {
                // Tool failures go back to the model as results it can act on.
                return ToolResult.text(error.localizedDescription, isError: true).json
            }
        default:
            throw RPCError(code: -32601, message: "Method not found: \(method)")
        }
    }

    static func errorResponse(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    static func encode(_ obj: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
    }

    // MARK: - Tools

    struct ToolResult {
        var content: [[String: Any]]
        var isError = false

        static func text(_ s: String, isError: Bool = false) -> ToolResult {
            ToolResult(content: [["type": "text", "text": s]], isError: isError)
        }

        var json: [String: Any] { ["content": content, "isError": isError] }
    }

    struct ToolError: LocalizedError {
        var errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static let idProperty: [String: Any] = ["type": "string", "description": "Widget id from create_widget or list_widgets."]
    static let requestProperty: [String: Any] = [
        "type": "string",
        "description": "The user's request in their own words. Kept as the widget's history.",
    ]
    static let variantProperty: [String: Any] = [
        "type": "string",
        "description": "Variant id (from get_widget or save_variant) or its exact name.",
    ]
    static let familyProperty: [String: Any] = [
        "type": "string",
        "enum": WidgetFamilyKind.allCases.map(\.rawValue) + ["all"],
        "description": "Size to render. Default: all sizes the spec defines.",
    ]

    static var tools: [[String: Any]] {
        func tool(_ name: String, _ title: String, _ description: String, _ properties: [String: Any] = [:], required: [String] = [],
                  readOnly: Bool = false, destructive: Bool = false) -> [String: Any] {
            [
                "name": name,
                "title": title,
                "description": description,
                "inputSchema": ["type": "object", "properties": properties, "required": required],
                "annotations": ["readOnlyHint": readOnly, "destructiveHint": destructive],
            ]
        }
        let spec = SpecSchema.json
        return [
            tool("get_design_guide", "Get design guide",
                 "How to write a WidgetSpec: layout model, node kinds, data bindings and filters, design rules, and the workflow. Read it before creating your first widget.",
                 readOnly: true),
            tool("list_widgets", "List widgets", "Lists the widgets saved in WidgetForge.", readOnly: true),
            tool("get_widget", "Get widget", "Returns a widget's full spec and request history.",
                 ["id": idProperty], required: ["id"], readOnly: true),
            tool("create_widget", "Create widget",
                 "Saves a new macOS desktop widget from a WidgetSpec, fetches its data sources, and reports any bindings that didn't resolve together with samples of the real API responses. If it reports problems, fix the spec and call update_widget.",
                 ["spec": spec, "request": requestProperty], required: ["spec"]),
            tool("update_widget", "Update widget",
                 "Replaces a widget's spec with a full updated spec, then validates its data like create_widget does. Desktop widgets showing it update automatically.",
                 ["id": idProperty, "spec": spec, "request": requestProperty], required: ["id", "spec"]),
            tool("preview_widget", "Preview widget",
                 "Renders a widget to PNG with live data, exactly as it appears on the desktop. Pass `id` for a saved widget, or `spec` to try an unsaved one. Use `appearance` dark to check the widget in dark mode.",
                 ["id": idProperty, "spec": spec, "family": familyProperty,
                  "variant": ["type": "string", "description": "With `id`: render this variant (id or name) instead of the widget's default parameters."],
                  "appearance": ["type": "string", "enum": ["light", "dark"], "description": "Light (default) or dark mode."]],
                 readOnly: true),
            tool("sample_data_source", "Sample data source",
                 "Fetches a JSON API the way a widget data source would and returns a truncated sample of the response, so you can write correct binding paths.",
                 [
                     "url": ["type": "string", "description": "HTTPS URL of a JSON API. May contain {{secret:NAME}} placeholders."],
                     "command": ["type": "string", "description": "Instead of url: an approved shell command to run, as a command data source would."],
                     "method": ["type": "string", "enum": ["GET", "POST"]],
                     "headers": ["type": "object", "additionalProperties": ["type": "string"], "description": "Request headers; put API keys in as {{secret:NAME}}."],
                     "body": ["type": "string"],
                 ]),
            tool("list_secrets", "List secrets",
                 "Lists the API keys the user stored in WidgetForge (names and the hosts each may be sent to, never the values). Use one in a data source's url, headers or body as {{secret:NAME}}. If the API needs a key that isn't listed, ask the user to add it in WidgetForge → Settings → Secrets; never put a key in the spec.",
                 readOnly: true),
            tool("delete_widget", "Delete widget", "Deletes a widget. Desktop widgets showing it go blank.",
                 ["id": idProperty], required: ["id"], destructive: true),
            tool("save_variant", "Save variant",
                 "Adds or changes a variant of a widget that declares `parameters`: a name plus values, e.g. name \"Kraków\" with {\"city\": \"Kraków\"}. Each variant appears in the desktop widget picker as \"<widget> · <variant>\" and keeps its own data. Then fetches the variant's data and reports problems like create_widget. Pass `variantId` to change an existing variant.",
                 ["id": idProperty,
                  "name": ["type": "string", "description": "Variant name shown after the widget's name, e.g. \"Kraków\"."],
                  "values": ["type": "object", "additionalProperties": true, "description": "Values by parameter id. Parameters left out use their defaults."],
                  "variantId": variantProperty],
                 required: ["id", "name"]),
            tool("delete_variant", "Delete variant", "Deletes a variant of a widget. Desktop widgets showing it go blank.",
                 ["id": idProperty, "variantId": variantProperty], required: ["id", "variantId"], destructive: true),
        ]
    }

    func callTool(_ name: String, _ args: [String: Any]) async throws -> ToolResult {
        switch name {
        case "get_design_guide":
            return .text(DesignGuide.text)

        case "list_widgets":
            let docs = store.list()
            guard !docs.isEmpty else { return .text("No widgets yet. Create one with create_widget.") }
            let rows: [[String: Any]] = docs.map {
                var row: [String: Any] = [
                    "id": $0.id.uuidString,
                    "name": $0.spec.name,
                    "summary": $0.spec.summary,
                    "sizes": $0.spec.supportedFamilies.map(\.rawValue),
                    "updatedAt": ISO8601DateFormatter().string(from: $0.updatedAt),
                ]
                if !$0.variants.isEmpty { row["variants"] = $0.variants.map { ["id": $0.id.uuidString, "name": $0.name] } }
                return row
            }
            return .text(Self.pretty(rows))

        case "get_widget":
            let doc = try loadDocument(args)
            let specObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(doc.spec))
            var result: [String: Any] = ["id": doc.id.uuidString, "requests": doc.prompts, "spec": specObject]
            if !doc.variants.isEmpty {
                result["variants"] = try doc.variants.map { variant in
                    ["id": variant.id.uuidString, "name": variant.name,
                     "values": try JSONSerialization.jsonObject(with: JSONEncoder().encode(doc.spec.parameterValues(variant.values)))]
                }
            }
            return .text(Self.pretty(result))

        case "create_widget":
            let spec = try Self.decodeSpec(args["spec"])
            var doc = WidgetDocument(prompts: [], spec: spec)
            if let request = Self.nonEmpty(args["request"]) { doc.prompts.append(request) }
            return try await saveAndValidate(doc, verb: "Created")

        case "update_widget":
            var doc = try loadDocument(args)
            doc.spec = try Self.decodeSpec(args["spec"])
            if let request = Self.nonEmpty(args["request"]) { doc.prompts.append(request) }
            return try await saveAndValidate(doc, verb: "Updated")

        case "preview_widget":
            let spec: WidgetSpec
            var cached: DataContext?
            var instance: WidgetInstance?
            if args["spec"] != nil {
                spec = try Self.decodeSpec(args["spec"])
            } else {
                let doc = try loadDocument(args)
                let variant = try Self.nonEmpty(args["variant"]).map { try findVariant($0, in: doc) }
                instance = WidgetInstance(document: doc, variant: variant)
                spec = doc.spec
                cached = store.loadCache(instance!.id)
            }
            let families: [WidgetFamilyKind]
            switch args["family"] as? String ?? "all" {
            case "all": families = spec.supportedFamilies
            case let raw:
                guard let f = WidgetFamilyKind(rawValue: raw) else { throw ToolError("Unknown family '\(raw)'.") }
                families = [f]
            }
            guard !families.isEmpty else { throw ToolError("The spec has no layouts to render.") }
            let scheme: ColorScheme = (args["appearance"] as? String) == "dark" ? .dark : .light
            var resolved = await resolver.resolve(spec, storedState: instance.map { store.loadState($0.id) },
                                                  parameters: instance?.parameterValues)
                .merged(withFallback: cached)
            if let instance {
                resolved = store.context(resolved, for: instance)
            }
            let rendered = await resolver.render(spec, context: resolved)
            let ctx = rendered.context
            var content: [[String: Any]] = []
            for family in families {
                let png = await MainActor.run { PNGRenderer.render(spec: rendered.spec, family: family, context: ctx, colorScheme: scheme) }
                guard let png else { throw ToolError("Rendering the \(family.rawValue) size failed.") }
                content.append(["type": "text", "text": "\(family.displayName) (\(family.rawValue)):"])
                content.append(["type": "image", "data": png.base64EncodedString(), "mimeType": "image/png"])
            }
            let overflows = await MainActor.run { LayoutCheck.overflows(in: rendered.spec, context: ctx) }
            content.append(["type": "text", "text": Self.dataReport(spec: rendered.spec, context: ctx, layoutProblems: overflows)])
            if let note = await statusNote() { content.append(["type": "text", "text": "⚠️ \(note)"]) }
            return ToolResult(content: content)

        case "sample_data_source":
            let url = Self.nonEmpty(args["url"]) ?? ""
            let command = Self.nonEmpty(args["command"]) ?? ""
            guard url.isEmpty != command.isEmpty else { throw ToolError("Pass exactly one of `url` or `command`.") }
            let headers = (args["headers"] as? [String: String] ?? [:]).sorted { $0.key < $1.key }
                .map { DataSource.Header(name: $0.key, value: $0.value) }
            let source = DataSource(id: "sample", url: url, method: args["method"] as? String ?? "GET",
                                    headers: headers, body: args["body"] as? String ?? "", command: command)
            let creds = source.literalCredentials
            if !creds.isEmpty { throw ToolError(Self.literalCredentialMessage(creds)) }
            let ctx = await resolver.resolve(WidgetSpec(name: "sample", dataSources: [source], layouts: []))
            if let error = ctx.errors["sample"] { throw ToolError("Request failed: \(error)") }
            guard let value = ctx.values["sample"] else { throw ToolError("No response.") }
            return .text("Response (arrays truncated to their first 3 items):\n\(value.sample(limit: 8000))")

        case "list_secrets":
            guard secrets.isAvailable else { throw ToolError(SecretError.unavailable.localizedDescription) }
            let list = try secrets.list()
            guard !list.isEmpty else {
                return .text("No secrets yet. If an API needs a key, ask the user to add it in WidgetForge → Settings → Secrets (a name such as OPENWEATHER_KEY, the key, and the API's host), then use {{secret:NAME}}.")
            }
            return .text(Self.pretty(list.map { ["name": $0.name, "placeholder": "{{secret:\($0.name)}}", "hosts": $0.hosts] }))

        case "save_variant":
            var doc = try loadDocument(args)
            guard !doc.spec.parameters.isEmpty else {
                throw ToolError("\"\(doc.spec.name)\" declares no `parameters`. Add them to the spec with update_widget first, e.g. {\"id\": \"city\", \"title\": \"City\", \"type\": \"text\", \"default\": \"London\"}, and read them as {{param.city}}.")
            }
            guard let name = Self.nonEmpty(args["name"]) else { throw ToolError("`name` is required.") }
            let values = try Self.variantValues(args["values"], for: doc.spec)
            var variant: WidgetVariant
            if let ref = Self.nonEmpty(args["variantId"]) {
                variant = try findVariant(ref, in: doc)
                variant.name = name
                variant.values = values
            } else {
                variant = WidgetVariant(name: name, values: values)
            }
            if doc.variants.contains(where: { $0.id != variant.id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                throw ToolError("\"\(doc.spec.name)\" already has a variant named \"\(name)\". Pass its `variantId` to change it, or pick another name.")
            }
            if let index = doc.variants.firstIndex(where: { $0.id == variant.id }) {
                doc.variants[index] = variant
            } else {
                doc.variants.append(variant)
            }
            try store.save(doc)
            let instance = WidgetInstance(document: doc, variant: variant)
            // New values mean different data: drop what was fetched for the old ones.
            store.removeCachedData(for: variant.id)
            let fetched = await resolver.resolve(doc.spec, storedState: store.loadState(variant.id), parameters: instance.parameterValues)
            store.saveCache(fetched, for: variant.id)
            let rendered = await resolver.render(doc.spec, context: store.context(fetched, for: instance))
            await onChange(doc.id)
            let note = await statusNote().map { "\n\n⚠️ \($0)" } ?? ""
            let shown = Self.pretty(try JSONSerialization.jsonObject(with: JSONEncoder().encode(instance.parameterValues)))
            return .text("""
            Saved variant "\(variant.name)" of "\(doc.spec.name)" (variant id: \(variant.id.uuidString)). On the desktop, \
            pick "\(instance.displayName)" in the widget's Edit menu.

            Values: \(shown)

            \(Self.dataReport(spec: rendered.spec, context: rendered.context, id: doc.id))\(note)
            """)

        case "delete_variant":
            var doc = try loadDocument(args)
            guard let ref = Self.nonEmpty(args["variantId"]) else { throw ToolError("`variantId` is required.") }
            let variant = try findVariant(ref, in: doc)
            doc.variants.removeAll { $0.id == variant.id }
            try store.save(doc)
            store.deleteInstanceData(variant.id)
            await onChange(doc.id)
            return .text("Deleted variant \"\(variant.name)\" of \"\(doc.spec.name)\".")

        case "delete_widget":
            let doc = try loadDocument(args)
            store.delete(doc.id)
            await onChange(nil)
            return .text("Deleted \"\(doc.spec.name)\".")

        default:
            throw ToolError("Unknown tool \(name).")
        }
    }

    // MARK: - Helpers

    func saveAndValidate(_ doc: WidgetDocument, verb: String) async throws -> ToolResult {
        if let problem = Self.structuralProblem(doc.spec) { throw ToolError("Invalid spec: \(problem)") }
        let fetched = await resolver.resolve(doc.spec, storedState: store.loadState(doc.id))
        try store.save(doc)
        store.saveCache(fetched, for: doc.id)
        let rendered = await resolver.render(doc.spec, context: fetched)
        let ctx = rendered.context
        await onChange(doc.id)
        let sizes = doc.spec.supportedFamilies.map(\.rawValue).joined(separator: ", ")
        let note = await statusNote().map { "\n\n⚠️ \($0)" } ?? ""
        let overflows = await MainActor.run { LayoutCheck.overflows(in: rendered.spec, context: ctx) }
        return .text("""
        \(verb) widget "\(doc.spec.name)" (id: \(doc.id.uuidString)). Sizes: \(sizes).

        \(Self.dataReport(spec: rendered.spec, context: ctx, id: doc.id, layoutProblems: overflows))\(note)
        """)
    }

    static func dataReport(spec: WidgetSpec, context: DataContext, id: UUID? = nil, layoutProblems: [String] = []) -> String {
        let diag = SpecDiagnostics(spec: spec, context: context)
        let next = id.map { "then call update_widget with id \($0.uuidString)" } ?? "then try again"
        let layout = layoutProblems.isEmpty ? "" : """


        Layout doesn't fit:
        \(layoutProblems.map { "- \($0)" }.joined(separator: "\n"))
        Adjust the sizes so everything fits, \(next).
        """
        if diag.isClean {
            return (spec.dataSources.isEmpty
                ? "✓ Structure is valid (no data sources)."
                : "✓ All \(spec.dataSources.count) data source(s) loaded and every binding resolves.") + layout
        }
        let samples = context.values.filter { $0.key != ScriptEngine.errorKey }.sorted { $0.key < $1.key }.map { id, value in
            "<response source=\"\(id)\">\n\(value.sample())\n</response>"
        }.joined(separator: "\n")
        return """
        Problems found:
        \(diag.report)

        Actual responses (arrays truncated to their first 3 items):
        \(samples.isEmpty ? "(no successful responses)" : samples)

        Fix the binding paths (and the script, if it reported problems) so they match the real \
        response shapes; in a script, data arrives as `data.<sourceId>`. If a source failed because a \
        secret is missing or not allowed for that host, tell the user what to add in WidgetForge → \
        Settings → Secrets instead of changing the spec. If it failed otherwise, switch to a different \
        API that serves the same data. Send the full corrected spec, \(next).\(layout)
        """
    }

    static func structuralProblem(_ spec: WidgetSpec) -> String? {
        if spec.name.trimmingCharacters(in: .whitespaces).isEmpty { return "`name` is empty." }
        if spec.layouts.isEmpty && !spec.hasScript { return "`layouts` is empty; provide at least small and medium, or a `script`." }
        let ids = spec.dataSources.map(\.id)
        if ids.contains(DataContext.stateKey) { return "the data source id 'state' is reserved for the widget's state." }
        if ids.contains(DataContext.parameterKey) { return "the data source id 'param' is reserved for the widget's parameters." }
        let paramIDs = spec.parameters.map(\.id)
        if Set(paramIDs).count != paramIDs.count { return "parameter ids must be unique." }
        if let problem = spec.parameters.lazy.compactMap(\.problem).first { return problem + "." }
        if Set(ids).count != ids.count { return "data source ids must be unique." }
        for source in spec.dataSources {
            let creds = source.literalCredentials
            if !creds.isEmpty { return "data source '\(source.id)': \(literalCredentialMessage(creds))" }
            let kinds = [!source.url.trimmingCharacters(in: .whitespaces).isEmpty, source.isCommand, source.isScript].filter { $0 }.count
            if kinds != 1 { return "data source '\(source.id)' needs exactly one of `url`, `command` or `script`." }
        }
        return nil
    }

    /// Specs are saved with every version, so keys must never be written into them.
    static func literalCredentialMessage(_ found: [String]) -> String {
        "it contains an API key in plain text (\(found.joined(separator: ", "))). Keys are kept out of specs: call list_secrets and use {{secret:NAME}} instead; if the key isn't stored yet, ask the user to add it in WidgetForge → Settings → Secrets."
    }

    func loadDocument(_ args: [String: Any]) throws -> WidgetDocument {
        guard let raw = Self.nonEmpty(args["id"]) else { throw ToolError("`id` is required.") }
        guard let id = UUID(uuidString: raw), let doc = store.load(id) else {
            throw ToolError("No widget with id \(raw). Call list_widgets to see the ids.")
        }
        return doc
    }

    /// A variant of `doc` by id or exact (case-insensitive) name.
    func findVariant(_ ref: String, in doc: WidgetDocument) throws -> WidgetVariant {
        if let id = UUID(uuidString: ref), let v = doc.variants.first(where: { $0.id == id }) { return v }
        if let v = doc.variants.first(where: { $0.name.caseInsensitiveCompare(ref) == .orderedSame }) { return v }
        let known = doc.variants.map { "\"\($0.name)\" (\($0.id.uuidString))" }.joined(separator: ", ")
        throw ToolError("\"\(doc.spec.name)\" has no variant \"\(ref)\". " + (known.isEmpty ? "It has no variants yet." : "Its variants: \(known)."))
    }

    /// Checks a `save_variant` `values` object against the spec's parameters.
    static func variantValues(_ value: Any?, for spec: WidgetSpec) throws -> [String: JSONValue] {
        guard let value, !(value is NSNull) else { return [:] }
        let object: [String: Any]
        switch value {
        case let o as [String: Any]: object = o
        case let s as String:
            guard let o = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] else {
                throw ToolError("`values` must be an object of parameter values.")
            }
            object = o
        default: throw ToolError("`values` must be an object of parameter values.")
        }
        var out: [String: JSONValue] = [:]
        let params = Dictionary(uniqueKeysWithValues: spec.parameters.map { ($0.id, $0) })
        for (key, raw) in object {
            guard let param = params[key] else {
                throw ToolError("\"\(spec.name)\" has no parameter '\(key)'. Its parameters: \(spec.parameters.map(\.id).joined(separator: ", ")).")
            }
            let json = JSONValue(any: raw)
            if param.type == .choice, !param.options.contains(json.plainText) {
                throw ToolError("'\(key)' must be one of: \(param.options.joined(separator: ", ")).")
            }
            if param.type == .number, json.doubleValue == nil,
               Double(json.plainText.trimmingCharacters(in: .whitespaces)) == nil {
                throw ToolError("'\(key)' must be a number.")
            }
            out[key] = param.coerce(json)
        }
        return out
    }

    /// Decodes a spec passed as a JSON object, or as a JSON string (some clients stringify nested objects).
    static func decodeSpec(_ value: Any?) throws -> WidgetSpec {
        let data: Data
        switch value {
        case let s as String: data = Data(s.utf8)
        case let obj? where JSONSerialization.isValidJSONObject(obj): data = try JSONSerialization.data(withJSONObject: obj)
        default: throw ToolError("`spec` is required and must be a WidgetSpec object.")
        }
        do {
            return try JSONDecoder().decode(WidgetSpec.self, from: data)
        } catch let DecodingError.keyNotFound(key, ctx) {
            throw ToolError("Invalid spec: missing '\(key.stringValue)' at \(path(ctx.codingPath)).")
        } catch let DecodingError.typeMismatch(_, ctx), let DecodingError.valueNotFound(_, ctx) {
            throw ToolError("Invalid spec at \(path(ctx.codingPath)): \(ctx.debugDescription)")
        } catch let DecodingError.dataCorrupted(ctx) {
            throw ToolError("Invalid spec at \(path(ctx.codingPath)): \(ctx.debugDescription)")
        }
    }

    static func path(_ keys: [CodingKey]) -> String {
        keys.isEmpty ? "the top level" : keys.map { $0.intValue.map { "[\($0)]" } ?? ".\($0.stringValue)" }.joined()
    }

    static func nonEmpty(_ value: Any?) -> String? {
        guard let s = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    static func pretty(_ obj: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
