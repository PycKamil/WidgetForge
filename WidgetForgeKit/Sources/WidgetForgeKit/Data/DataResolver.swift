import Foundation

/// Fetches a spec's data sources and the images it references (image nodes and an image background).
public struct DataResolver: Sendable {
    public var session: URLSession
    public var timeout: TimeInterval
    public var maxImageBytes: Int
    /// Runs command data sources. Nil everywhere except the WidgetForge app, so the widget
    /// extension and CLI report command sources as unavailable and rely on cached results.
    /// Gets the command and the parameter environment (`WF_PARAM_<ID>` variables).
    public var runCommand: (@Sendable (String, [String: String]) async -> Result<JSONValue, Error>)?
    /// Values for `{{secret:NAME}}` placeholders in requests.
    public var secrets: SecretStore
    /// Where script sources keep `store` values; nil uses the shared App Group store.
    public var scriptStoreDirectory: URL?
    /// Posts what a script data source requests with `notify(title, body)`. Nil — the CLI and a
    /// standalone MCP server — makes `notify` a no-op.
    public var notifier: (@Sendable (String, String) -> Void)?

    public init(session: URLSession = .shared, timeout: TimeInterval = 10, maxImageBytes: Int = 2_000_000,
                secrets: SecretStore = .shared,
                runCommand: (@Sendable (String, [String: String]) async -> Result<JSONValue, Error>)? = nil,
                notifier: (@Sendable (String, String) -> Void)? = nil) {
        self.session = session
        self.timeout = timeout
        self.maxImageBytes = maxImageBytes
        self.secrets = secrets
        self.runCommand = runCommand
        self.notifier = notifier
    }

    /// The app's resolver: runs commands the user approved, and reports the rest as pending.
    public static func withApprovedCommands(_ approvals: CommandApprovals = CommandApprovals(),
                                            runner: CommandRunner = CommandRunner(),
                                            secrets: SecretStore = .shared) -> DataResolver {
        DataResolver(secrets: secrets, runCommand: { command, environment in
            guard approvals.isApproved(command) else { return .failure(CommandError.notApproved) }
            return await runner.run(command, environment: environment)
        }, notifier: WidgetNotifier.system)
    }

    /// `storedState` overlays the spec's initial state (the values buttons have set) before
    /// sources run, so script data sources see it as `data.state`. `parameters` are a
    /// variant's values; missing ones (and all of them when nil) use the spec's defaults.
    public func resolve(_ spec: WidgetSpec, storedState: [String: JSONValue]? = nil,
                        parameters: [String: JSONValue]? = nil) async -> DataContext {
        var ctx = DataContext()
        ctx = ctx.withState(defaults: spec.state, stored: storedState)
            .withParameters(spec.parameterValues(parameters))
        let state = ctx.state
        let params = ctx.parameters ?? [:]
        await withTaskGroup(of: (String, Result<JSONValue, Error>).self) { group in
            for source in spec.dataSources {
                group.addTask { (source.id, await self.fetch(source, state: state, parameters: params)) }
            }
            for await (id, result) in group {
                let completedAt = Date()
                switch result {
                case .success(let v):
                    ctx.values[id] = v
                    ctx.sourceHealth[id] = DataSourceHealth(lastSuccessAt: completedAt)
                case .failure(let e):
                    let message = e.localizedDescription
                    ctx.errors[id] = message
                    ctx.sourceHealth[id] = DataSourceHealth(lastError: message, lastErrorAt: completedAt)
                }
            }
        }
        // Image URLs may themselves contain bindings, so resolve them after the data.
        ctx = await withImages(for: spec, context: ctx)
        ctx.fetchedAt = Date()
        return ctx
    }

    /// Runs the spec's script (if any) against fetched data, then downloads images that only
    /// the script's layouts reference. Use this result for rendering and diagnostics.
    public func render(_ spec: WidgetSpec, context: DataContext) async -> ScriptEngine.Output {
        var out = ScriptEngine.apply(spec, context: context)
        if spec.hasScript { out.context = await withImages(for: out.spec, context: out.context) }
        return out
    }
    /// Re-runs the script data sources against `context` (current state bound), keeping the
    /// other sources' values. Script sources are local and cheap, so a button click can see
    /// fresh state without refetching network or command data.
    public func rerunScripts(_ spec: WidgetSpec, context: DataContext) async -> DataContext {
        var ctx = context
        let state = ctx.state
        let params = ctx.parameters ?? [:]
        for source in spec.dataSources where source.isScript {
            if case let .success(value) = await fetch(source, state: state, parameters: params) {
                ctx.values[source.id] = value
            }
        }
        return ctx
    }

    /// Downloads the images `spec` references that `context` doesn't have yet.
    func withImages(for spec: WidgetSpec, context: DataContext) async -> DataContext {
        var ctx = context
        let engine = TemplateEngine(context: ctx)
        let urls = Set(spec.imageURLTemplates.map { engine.render($0) })
            .filter { $0.hasPrefix("http") && ctx.images[$0] == nil }
        await withTaskGroup(of: (String, Data?).self) { group in
            for url in urls {
                group.addTask { (url, await self.fetchImage(url)) }
            }
            for await (url, data) in group {
                if let data { ctx.images[url] = data } else { ctx.errors["image:\(url)"] = "could not load image" }
            }
        }
        return ctx
    }

    private func fetch(_ source: DataSource, state: [String: JSONValue]? = nil,
                       parameters: [String: JSONValue] = [:]) async -> Result<JSONValue, Error> {
        if source.isScript {
            return ScriptSource.run(script: source.script, timeout: timeout, storeDirectory: scriptStoreDirectory,
                                    state: state, parameters: parameters, notifier: notifier)
        }
        if source.isCommand {
            guard let runCommand else { return .failure(CommandError.unavailable) }
            let environment = Dictionary(uniqueKeysWithValues: parameters.map {
                ("WF_PARAM_" + $0.key.uppercased(), $0.value.plainText)
            })
            return await runCommand(source.command, environment)
        }
        // Fill in `{{secret:NAME}}` placeholders only now, so values never reach the spec or cache.
        let names = source.secretNames
        var used: [SecretInfo] = []
        var values: [String: String] = [:]
        do {
            for name in names {
                guard let info = try secrets.info(name), let value = try secrets.value(of: name) else {
                    throw SecretError.missing(name)
                }
                used.append(info)
                values[name] = value
            }
        } catch {
            return .failure(error)
        }
        // Secrets first: a parameter value is the user's text and must not be able to pull in a secret.
        let fill = { (text: String, encode: Bool) in
            ParameterPlaceholders.substitute(
                names.isEmpty ? text : SecretPlaceholders.substitute(text, values: values),
                values: parameters, percentEncode: encode
            )
        }

        guard let url = URL(string: fill(source.url, true)), url.scheme == "https" || url.scheme == "http" else {
            return .failure(ResolverError.badURL(source.url))
        }
        let redact = { (text: String) in values.isEmpty ? text : SecretPlaceholders.redact(text, values: values) }
        if let info = used.first {
            guard url.scheme == "https" else { return .failure(SecretError.insecure(info.name)) }
            if let denied = used.first(where: { !$0.allows(host: url.host ?? "") }) {
                // The host may itself contain a filled-in placeholder, so mask it in the message.
                return .failure(SecretError.hostNotAllowed(denied.name, redact(url.host ?? "?")))
            }
        }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = source.method.uppercased()
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("WidgetForge/0.1", forHTTPHeaderField: "User-Agent")
        for h in source.headers { req.setValue(fill(h.value, false), forHTTPHeaderField: fill(h.name, false)) }
        if !source.body.isEmpty {
            req.httpBody = Data(fill(source.body, false).utf8)
            if req.value(forHTTPHeaderField: "Content-Type") == nil {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
        }
        do {
            let delegate = used.isEmpty ? nil : SecretRedirectGuard(secrets: used)
            var (data, response) = try await session.data(for: req, delegate: delegate)
            if !values.isEmpty, let text = String(data: data, encoding: .utf8) {
                let masked = redact(text)
                if masked != text { data = Data(masked.utf8) }
            }
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return .failure(ResolverError.http(http.statusCode, String(decoding: data.prefix(300), as: UTF8.self)))
            }
            if let json = try? JSONValue(data: data) { return .success(json) }
            // Non-JSON responses are exposed as a plain string.
            return .success(.string(String(decoding: data, as: UTF8.self)))
        } catch {
            return .failure(ResolverError.other(redact(error.localizedDescription)))
        }
    }

    private func fetchImage(_ urlString: String) async -> Data? {
        guard let url = URL(string: urlString) else { return nil }
        let req = URLRequest(url: url, timeoutInterval: timeout)
        guard let (data, response) = try? await session.data(for: req),
              (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
              data.count <= maxImageBytes else { return nil }
        return data
    }
}

public enum ResolverError: LocalizedError {
    case badURL(String)
    case http(Int, String)
    case other(String)

    public var errorDescription: String? {
        switch self {
        case .badURL(let u): "Invalid URL: \(u)"
        case .http(let code, let body): "HTTP \(code): \(body)"
        case .other(let message): message
        }
    }
}

/// Bindings in a spec that don't resolve against fetched data — the signal used to
/// tell the AI client to repair a spec.
public struct SpecDiagnostics: Sendable {
    public var missingBindings: [String]
    public var sourceErrors: [String: String]
    public var problems: [String]

    public var isClean: Bool { missingBindings.isEmpty && sourceErrors.isEmpty && problems.isEmpty }

    public init(spec: WidgetSpec, context: DataContext) {
        let engine = TemplateEngine(context: context)
        var missing: [String] = []
        var problems: [String] = []
        for layout in spec.layouts {
            let byID = layout.nodesByID
            if byID[layout.root] == nil { problems.append("\(layout.family.rawValue): root '\(layout.root)' is not a node id") }
            // `{{item.…}}` only exists inside a list's subtree, where the renderer binds it per
            // row, so a static scan cannot resolve it there.
            var listItemScope = Set<String>()
            for node in layout.nodes where node.kind == .list {
                var stack = node.children
                while let id = stack.popLast() {
                    if listItemScope.insert(id).inserted, let child = byID[id] { stack.append(contentsOf: child.children) }
                }
            }
            for node in layout.nodes {
                for child in node.children where byID[child] == nil {
                    problems.append("\(layout.family.rawValue): node '\(node.id)' references missing child '\(child)'")
                }
                for t in [node.text, node.symbol, node.url, node.value, node.each, node.when, node.series, node.color, node.colorDark,
                          node.backgroundColor, node.backgroundColorDark, node.d, node.stroke, node.strokeDark] {
                    let paths = engine.missingPaths(in: t)
                    missing += listItemScope.contains(node.id) ? paths.filter { !$0.hasPrefix("item.") } : paths
                }
                if node.kind == .button {
                    if let action = node.action {
                        if let problem = action.problem { problems.append("\(layout.family.rawValue): button '\(node.id)': \(problem)") }
                    } else {
                        problems.append("\(layout.family.rawValue): button '\(node.id)' has no `action`")
                    }
                }
                if node.kind == .list, node.children.isEmpty {
                    problems.append("\(layout.family.rawValue): list '\(node.id)' has no children")
                }
                if node.kind == .path {
                    let d = engine.render(node.d)
                    if d.isEmpty {
                        problems.append("\(layout.family.rawValue): path '\(node.id)' has no `d`")
                    } else {
                        do { _ = try SVGPath.parse(d) } catch {
                            problems.append("\(layout.family.rawValue): path '\(node.id)': \(error.localizedDescription)")
                        }
                    }
                    if let box = node.viewBox, SVGPath.viewBox(box) == nil {
                        problems.append("\(layout.family.rawValue): path '\(node.id)' viewBox must be \"minX minY width height\"")
                    }
                }
            }
        }
        for source in spec.dataSources {
            let creds = source.literalCredentials
            if !creds.isEmpty {
                problems.append("data source '\(source.id)' has an API key in plain text (\(creds.joined(separator: ", "))); use a {{secret:NAME}} placeholder instead")
            }
            if SecretPlaceholders.contains(source.command) || SecretPlaceholders.contains(source.script) {
                problems.append("data source '\(source.id)': {{secret:NAME}} only works in `url`, `headers` and `body`")
            }
            let declared = Set(spec.parameters.map(\.id))
            let referenced = ([source.url, source.body] + source.headers.flatMap { [$0.name, $0.value] })
                .flatMap(ParameterPlaceholders.names(in:))
            for name in Set(referenced).subtracting(declared).sorted() {
                problems.append("data source '\(source.id)' uses {{param.\(name)}}, but the spec declares no parameter '\(name)'")
            }
            if !ParameterPlaceholders.names(in: source.command).isEmpty {
                problems.append("data source '\(source.id)': {{param.…}} doesn't work in commands; read $WF_PARAM_<ID> instead")
            }
        }
        if spec.background.style == .image {
            if let url = spec.background.imageURL {
                missing += engine.missingPaths(in: url)
            } else {
                problems.append("background style 'image' needs a `url`")
            }
        }
        var seen = Set<String>()
        missingBindings = missing.filter { seen.insert($0).inserted }
        sourceErrors = context.errors
        self.problems = problems
    }

    public var report: String {
        var lines: [String] = []
        for p in problems { lines.append("- Structure: \(p)") }
        for (id, e) in sourceErrors.sorted(by: { $0.key < $1.key }) {
            lines.append(id == ScriptEngine.errorKey ? "- Script: \(e)" : "- Data source '\(id)' failed: \(e)")
        }
        for m in missingBindings { lines.append("- Binding '{{\(m)}}' did not resolve") }
        return lines.joined(separator: "\n")
    }
}
