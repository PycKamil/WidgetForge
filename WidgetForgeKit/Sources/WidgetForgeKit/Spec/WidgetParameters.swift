import Foundation

// MARK: - Parameters

/// A setting a widget declares so one design can be placed several times with different
/// values, such as a city or a stock ticker. Values come from the widget's variants
/// (`WidgetVariant`); the widget itself uses the defaults.
///
/// Read as `{{param.<id>}}` in layouts and in a URL source's `url`, `headers` and `body`,
/// as `data.param.<id>` in scripts, and as `$WF_PARAM_<ID>` in command sources.
public struct WidgetParameter: Codable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case text, number, choice, toggle
    }

    /// Letters, digits and underscores.
    public var id: String
    /// Label in the app's variant form, e.g. "City".
    public var title: String
    public var type: Kind
    /// Used by the widget itself and by variants that don't set this parameter.
    public var defaultValue: JSONValue?
    /// `choice` only: the values offered.
    public var options: [String]
    /// Hint shown in an empty text field, e.g. "Kraków".
    public var placeholder: String

    public init(id: String, title: String = "", type: Kind = .text, defaultValue: JSONValue? = nil,
                options: [String] = [], placeholder: String = "") {
        self.id = id
        self.title = title
        self.type = type
        self.defaultValue = defaultValue
        self.options = options
        self.placeholder = placeholder
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, type, defaultValue = "default", options, placeholder
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        // An unknown type falls back to text rather than rejecting the spec.
        type = (try? c.decodeIfPresent(Kind.self, forKey: .type)) ?? .text
        defaultValue = try c.decodeIfPresent(JSONValue.self, forKey: .defaultValue).flatMap { $0 == .null ? nil : $0 }
        options = try c.decodeIfPresent([String].self, forKey: .options) ?? []
        placeholder = try c.decodeIfPresent(String.self, forKey: .placeholder) ?? ""
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        if !title.isEmpty { try c.encode(title, forKey: .title) }
        try c.encode(type, forKey: .type)
        try c.encodeIfPresent(defaultValue, forKey: .defaultValue)
        if !options.isEmpty { try c.encode(options, forKey: .options) }
        if !placeholder.isEmpty { try c.encode(placeholder, forKey: .placeholder) }
    }

    /// The title, or the id when the spec gives none.
    public var label: String { title.isEmpty ? id : title }

    /// `value` converted to this parameter's type, or the default when it can't be.
    public func coerce(_ value: JSONValue?) -> JSONValue {
        if let value, let converted = convert(value) { return converted }
        if let defaultValue, let converted = convert(defaultValue) { return converted }
        switch type {
        case .text: return .string("")
        case .number: return .number(0)
        case .choice: return .string(options.first ?? "")
        case .toggle: return .bool(false)
        }
    }

    private func convert(_ value: JSONValue) -> JSONValue? {
        switch type {
        case .text:
            return .string(value.plainText)
        case .number:
            if let d = value.doubleValue { return .number(d) }
            if case .string(let s) = value, let d = Double(s.trimmingCharacters(in: .whitespaces)) { return .number(d) }
            return nil
        case .choice:
            let text = value.plainText
            return options.isEmpty || options.contains(text) ? .string(text) : nil
        case .toggle:
            if case .bool(let b) = value { return .bool(b) }
            if case .string(let s) = value { return ["true", "yes", "1", "on"].contains(s.lowercased()) ? .bool(true) : .bool(false) }
            return value.doubleValue.map { .bool($0 != 0) }
        }
    }

    /// Environment variable that carries this parameter to command sources.
    public var environmentName: String { "WF_PARAM_" + id.uppercased() }

    static let idPattern = try! NSRegularExpression(pattern: "^[A-Za-z_][A-Za-z0-9_]*$")

    /// Why this parameter can't work, or nil.
    public var problem: String? {
        let range = NSRange(location: 0, length: (id as NSString).length)
        if Self.idPattern.firstMatch(in: id, range: range) == nil {
            return "parameter id '\(id)' must be letters, digits and underscores, starting with a letter"
        }
        if type == .choice, options.isEmpty { return "choice parameter '\(id)' needs `options`" }
        if type == .choice, let d = defaultValue, !options.contains(d.plainText) {
            return "parameter '\(id)': default '\(d.plainText)' isn't one of its options"
        }
        return nil
    }
}

public extension WidgetSpec {
    /// Every declared parameter's value: `overrides` where set and valid, else the default.
    func parameterValues(_ overrides: [String: JSONValue]? = nil) -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        for p in parameters { out[p.id] = p.coerce(overrides?[p.id]) }
        return out
    }
}

extension JSONValue {
    /// The value as text for templates and URLs: strings as they are, whole numbers without ".0".
    var plainText: String {
        switch self {
        case .string(let s): s
        case .number(let n): n.rounded() == n && abs(n) < 1e15 ? String(Int64(n)) : String(n)
        case .bool(let b): b ? "true" : "false"
        case .null: ""
        case .array, .object:
            (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
    }
}

// MARK: - Variants

/// A named set of parameter values, offered on the desktop as "Widget · Name".
public struct WidgetVariant: Codable, Hashable, Sendable, Identifiable {
    /// Also the id the desktop picker stores, and the key of this variant's cache and state.
    public var id: UUID
    public var name: String
    /// Values by parameter id. Missing or invalid values fall back to the defaults.
    public var values: [String: JSONValue]

    public init(id: UUID = UUID(), name: String, values: [String: JSONValue] = [:]) {
        self.id = id
        self.name = name
        self.values = values
    }
}

/// What a desktop widget shows: a widget with its default parameters, or one of its variants.
/// Cache, button state and command output are kept per instance, so two variants never
/// share data.
public struct WidgetInstance: Hashable, Sendable, Identifiable {
    public var document: WidgetDocument
    public var variant: WidgetVariant?

    public init(document: WidgetDocument, variant: WidgetVariant? = nil) {
        self.document = document
        self.variant = variant
    }

    public var id: UUID { variant?.id ?? document.id }
    public var spec: WidgetSpec { document.spec }
    public var isVariant: Bool { variant != nil }

    /// "Weather" or "Weather · Kraków".
    public var displayName: String {
        guard let variant else { return document.spec.name }
        return "\(document.spec.name) · \(variant.name)"
    }

    public var parameterValues: [String: JSONValue] { document.spec.parameterValues(variant?.values) }

    /// Command sources this instance runs itself. A variant only runs the ones that read its
    /// parameters (`$WF_PARAM_…`); it shares the others' output with the widget.
    public func ownCommandSources(in sources: [DataSource]) -> [DataSource] {
        let commands = sources.filter(\.isCommand)
        return isVariant ? commands.filter(\.readsParameters) : commands
    }
}

public extension WidgetDocument {
    /// The widget itself, then each variant.
    var instances: [WidgetInstance] {
        [WidgetInstance(document: self)] + variants.map { WidgetInstance(document: self, variant: $0) }
    }
}

public extension DataSource {
    /// A command source that reads parameter environment variables.
    var readsParameters: Bool { isCommand && command.contains("WF_PARAM_") }
}

// MARK: - Binding

public extension DataContext {
    /// Source id under which parameter values are bound.
    static let parameterKey = "param"

    var parameters: [String: JSONValue]? {
        if case .object(let object)? = values[Self.parameterKey] { object } else { nil }
    }

    /// The context with `param` bound to `values` (unbound when there are none).
    func withParameters(_ values: [String: JSONValue]) -> DataContext {
        var out = self
        out.values[Self.parameterKey] = values.isEmpty ? nil : .object(values)
        return out
    }
}

/// `{{param.<id>}}` in a data source's `url`, `headers` and `body`. Filled in before the
/// request, so different variants fetch different data. Filters aren't supported there.
public enum ParameterPlaceholders {
    static let pattern = try! NSRegularExpression(pattern: #"\{\{\s*param\.([A-Za-z0-9_]+)\s*\}\}"#)

    /// Parameter ids referenced in `text`.
    public static func names(in text: String) -> [String] {
        let ns = text as NSString
        return pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }
    }

    /// `text` with each placeholder replaced by its value; `percentEncode` for URLs, so a value
    /// like "New York" or "a&b" can't break the query. Unknown parameters become empty.
    public static func substitute(_ text: String, values: [String: JSONValue], percentEncode: Bool = false) -> String {
        guard text.contains("{{") else { return text }
        let ns = text as NSString
        var out = ""
        var cursor = 0
        for m in pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            let raw = values[ns.substring(with: m.range(at: 1))]?.plainText ?? ""
            out += percentEncode ? (raw.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "") : raw
            cursor = m.range.location + m.range.length
        }
        return out + ns.substring(from: cursor)
    }

    /// RFC 3986 unreserved characters: everything else in a value is percent-encoded.
    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
}

// MARK: - Storage

public extension SpecStore {
    /// The widget or variant with `id`, as the desktop picker stores it.
    func instance(_ id: UUID) -> WidgetInstance? {
        if let doc = load(id) { return WidgetInstance(document: doc) }
        for doc in list() {
            if let variant = doc.variants.first(where: { $0.id == id }) { return WidgetInstance(document: doc, variant: variant) }
        }
        return nil
    }

    /// Every widget and variant, for the desktop picker.
    func instances() -> [WidgetInstance] {
        list().flatMap(\.instances)
    }

    /// `context` with the instance's button state and parameter values bound.
    func context(_ context: DataContext, for instance: WidgetInstance) -> DataContext {
        context
            .withState(defaults: instance.spec.state, stored: loadState(instance.id))
            .withParameters(instance.parameterValues)
    }

    /// Removes a variant's cached data, state and command output (its widget keeps its own).
    func deleteInstanceData(_ id: UUID) {
        removeCachedData(for: id)
        deleteState(id)
    }
}
