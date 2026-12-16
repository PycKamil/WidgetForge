import Foundation
import JavaScriptCore

/// Runs a spec's `script` and turns what it renders into ordinary layouts.
///
/// The script defines `render({ data, family, size, now })` and returns JSX (or `h()` calls)
/// built from the same node kinds and properties as a JSON layout. The result replaces the
/// layout for that family, so the renderer, diagnostics and previews work unchanged.
/// Runs wherever data is resolved: the widget extension on each refresh, the app, MCP and CLI.
public enum ScriptEngine {
    /// Key in `DataContext.errors` (and the data report) for script problems.
    public static let errorKey = "$script"
    /// Source id under which values the script passes directly (e.g. chart arrays) are stored.
    static let valuesKey = "$script"
    /// Longest a script may run per family before it's stopped.
    public static let timeLimit: TimeInterval = 2

    public struct Output: Sendable {
        public var spec: WidgetSpec
        public var context: DataContext
    }

    public static func apply(_ spec: WidgetSpec, context: DataContext) -> Output {
        guard spec.hasScript else { return Output(spec: spec, context: context) }
        var spec = spec
        var context = context
        context.errors[errorKey] = nil

        let compiled: String
        do {
            compiled = try JSXTranspiler.transpile(spec.script)
        } catch {
            context.errors[errorKey] = error.localizedDescription
            return Output(spec: spec, context: context)
        }

        let js = JSContext()!
        limitExecutionTime(of: js)
        var exception: String?
        js.exceptionHandler = { _, value in
            guard exception == nil, let value else { return }
            let line = value.objectForKeyedSubscript("line").flatMap { $0.isUndefined ? nil : $0.toInt32() }
            exception = (line.map { "line \($0): " } ?? "") + (value.toString() ?? "unknown error")
        }
        js.evaluateScript(prelude)
        js.setObject(dataJSON(context), forKeyedSubscript: "__dataJSON" as NSString)
        js.evaluateScript("const data = JSON.parse(__dataJSON);")
        js.evaluateScript(compiled)
        if let exception {
            context.errors[errorKey] = "Script failed at load: \(exception)"
            return Output(spec: spec, context: context)
        }
        guard let render = js.objectForKeyedSubscript("render"), render.isObject else {
            context.errors[errorKey] = "The script must define `function render({ data, family })`."
            return Output(spec: spec, context: context)
        }

        var builder = LayoutBuilder()
        var problems: [String] = []
        for family in spec.scriptFamilies {
            exception = nil
            let size = family.previewSize
            let arg: [String: Any] = [
                "family": family.rawValue,
                "size": ["width": size.width - 32, "height": size.height - 32],
                "now": Date().timeIntervalSince1970 * 1000,
            ]
            js.setObject(arg, forKeyedSubscript: "__arg" as NSString)
            let result = js.evaluateScript("JSON.stringify(render(Object.assign({ data }, __arg)) ?? null)")
            if let exception {
                if exception.contains("execution terminated") {
                    problems.append("render() took longer than \(Int(timeLimit)) s and was stopped (an endless loop?)")
                    break
                }
                problems.append("\(family.rawValue): \(exception)")
                continue
            }
            guard let json = result?.toString(), json != "null", json != "undefined",
                  let tree = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed]) else {
                continue // nothing rendered for this size: the nearest other layout is used
            }
            do {
                let layout = try builder.layout(family: family, tree: tree)
                spec.layouts.removeAll { $0.family == family }
                spec.layouts.append(layout)
            } catch {
                problems.append("\(family.rawValue): \(error.localizedDescription)")
            }
        }
        if !builder.values.isEmpty {
            context.values[valuesKey] = .object(builder.values)
        }
        problems += builder.warnings
        if !problems.isEmpty { context.errors[errorKey] = problems.joined(separator: "\n") }
        return Output(spec: spec, context: context)
    }

    private static let prelude = """
    const Fragment = "__fragment";
    function h(type, props, ...children) {
      props = props || {};
      if (typeof type === "function") {
        return type(Object.assign({}, props, { children: children.length === 1 ? children[0] : children }));
      }
      return { type, props, children };
    }
    const console = { log() {}, warn() {}, error() {} };
    """

    private static func dataJSON(_ context: DataContext) -> String {
        let encoder = JSONEncoder()
        return (try? encoder.encode(context.values)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    /// JavaScriptCore has no public execution time limit, but the C function ships in the
    /// framework; look it up so a runaway loop can't hang the widget extension.
    static func limitExecutionTime(of js: JSContext, limit: TimeInterval = timeLimit) {
        typealias SetLimit = @convention(c) (JSContextGroupRef?, Double, UnsafeRawPointer?, UnsafeMutableRawPointer?) -> Void
        guard let handle = dlopen(nil, RTLD_NOW),
              let symbol = dlsym(handle, "JSContextGroupSetExecutionTimeLimit") else { return }
        let setLimit = unsafeBitCast(symbol, to: SetLimit.self)
        setLimit(JSContextGetGroup(js.jsGlobalContextRef), limit, nil, nil)
    }
}

// MARK: - Element tree → flat layout

struct ScriptError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

/// Converts `{ type, props, children }` trees into the flat, id-referenced node list layouts use.
struct LayoutBuilder {
    private(set) var values: [String: JSONValue] = [:]
    private(set) var warnings: [String] = []
    private var counter = 0
    private var nodes: [Node] = []

    private static let knownProps: Set<String> = [
        "text", "symbol", "url", "value", "minValue", "maxValue", "series", "chartStyle", "dateStyle",
        "font", "fontSize", "weight", "design", "color", "backgroundColor", "alignment", "spacing",
        "padding", "cornerRadius", "lineLimit", "minScale", "fillWidth", "fillHeight",
        "shape", "d", "viewBox", "fillRule", "stroke", "lineWidth", "gradient", "gradientAngle",
        "width", "height", "opacity", "rotation", "offsetX", "offsetY", "action",
    ]
    private static let stringProps: Set<String> = ["text", "symbol", "url", "value", "color", "backgroundColor", "d", "viewBox", "stroke"]

    mutating func layout(family: WidgetFamilyKind, tree: Any) throws -> Layout {
        nodes = []
        let roots = try build(tree)
        let root: String
        switch roots.count {
        case 0: throw ScriptError(message: "render() returned nothing to draw")
        case 1: root = roots[0]
        default: root = add(Node(id: "", kind: .vstack, children: roots, alignment: .leading))
        }
        return Layout(family: family, root: root, nodes: nodes)
    }

    private mutating func add(_ node: Node) -> String {
        counter += 1
        var node = node
        node.id = "s\(counter)"
        nodes.append(node)
        return node.id
    }

    /// Returns the ids of the nodes `value` produced (none, one, or several for arrays/fragments).
    private mutating func build(_ value: Any) throws -> [String] {
        switch value {
        case is NSNull:
            return []
        case let n as NSNumber where CFGetTypeID(n) == CFBooleanGetTypeID():
            return [] // `{cond && <x/>}` yields false: render nothing, like React
        case let n as NSNumber:
            return [add(Node(id: "", kind: .text, text: n.stringValue))]
        case let s as String:
            // Whitespace between elements in a stack is layout noise, not text.
            if s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [] }
            return [add(Node(id: "", kind: .text, text: s))]
        case let array as [Any]:
            return try array.flatMap { try build($0) }
        case let element as [String: Any]:
            return try buildElement(element)
        default:
            throw ScriptError(message: "render() returned something that isn't an element: \(value)")
        }
    }

    private mutating func buildElement(_ element: [String: Any]) throws -> [String] {
        guard let type = element["type"] as? String else {
            throw ScriptError(message: "found an object that isn't an element; return JSX or h() calls")
        }
        let children = element["children"] as? [Any] ?? []
        if type == "__fragment" { return try children.flatMap { try build($0) } }
        guard let kind = Node.Kind(rawValue: type) else {
            throw ScriptError(message: "unknown element <\(type)>; use one of: \(Node.Kind.allCases.map(\.rawValue).joined(separator: ", "))")
        }

        var props = element["props"] as? [String: Any] ?? [:]
        props["children"] = nil
        props["key"] = nil
        for key in props.keys where !Self.knownProps.contains(key) {
            warnings.append("<\(type)> ignores unknown prop `\(key)`")
            props[key] = nil
        }
        for key in Self.stringProps {
            if let n = props[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { props[key] = n.stringValue }
        }
        // A literal array for `series` goes into the context so the chart can bind to it.
        if let series = props["series"], !(series is String) {
            let data = try JSONSerialization.data(withJSONObject: series, options: [.fragmentsAllowed])
            counter += 1
            let key = "series\(counter)"
            values[key] = try JSONValue(data: data)
            props["series"] = "{{\(ScriptEngine.valuesKey).\(key)}}"
        }

        var childIDs: [String] = []
        if kind == .text {
            // <text>Hello {name}</text>: children are the text.
            if props["text"] == nil {
                props["text"] = children.map(Self.textValue).joined()
            }
        } else {
            childIDs = try children.flatMap { try build($0) }
        }

        props["id"] = ""
        props["kind"] = type
        props["children"] = childIDs
        let data = try JSONSerialization.data(withJSONObject: props)
        do {
            return [add(try JSONDecoder().decode(Node.self, from: data))]
        } catch {
            throw ScriptError(message: "<\(type)> has an invalid prop: \(Self.describe(error))")
        }
    }

    private static func textValue(_ value: Any) -> String {
        switch value {
        case is NSNull: ""
        case let n as NSNumber where CFGetTypeID(n) == CFBooleanGetTypeID(): ""
        case let n as NSNumber: n.stringValue
        case let s as String: s
        case let a as [Any]: a.map(textValue).joined()
        default: ""
        }
    }

    private static func describe(_ error: Error) -> String {
        guard let e = error as? DecodingError else { return error.localizedDescription }
        switch e {
        case .typeMismatch(_, let c), .valueNotFound(_, let c), .dataCorrupted(let c):
            return "`\(c.codingPath.map(\.stringValue).joined(separator: "."))` \(c.debugDescription)"
        case .keyNotFound(let k, _):
            return "missing `\(k.stringValue)`"
        @unknown default:
            return error.localizedDescription
        }
    }
}
