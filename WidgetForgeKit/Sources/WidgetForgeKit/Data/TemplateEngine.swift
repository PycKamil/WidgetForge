import Foundation

/// Everything a widget needs at render time: fetched JSON per data source and
/// pre-downloaded images (widgets cannot load images asynchronously).
public struct DataContext: Codable, Hashable, Sendable {
    public var values: [String: JSONValue]
    public var images: [String: Data]
    public var errors: [String: String]
    public var fetchedAt: Date
    /// Per-source refresh history. This survives failed refreshes and is shared with the widget extension.
    public var sourceHealth: [String: DataSourceHealth]

    public init(values: [String: JSONValue] = [:], images: [String: Data] = [:], errors: [String: String] = [:], fetchedAt: Date = Date(), sourceHealth: [String: DataSourceHealth] = [:]) {
        self.values = values
        self.images = images
        self.errors = errors
        self.fetchedAt = fetchedAt
        self.sourceHealth = sourceHealth
    }

    private enum CodingKeys: String, CodingKey { case values, images, errors, fetchedAt, sourceHealth }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        values = try c.decodeIfPresent([String: JSONValue].self, forKey: .values) ?? [:]
        images = try c.decodeIfPresent([String: Data].self, forKey: .images) ?? [:]
        errors = try c.decodeIfPresent([String: String].self, forKey: .errors) ?? [:]
        fetchedAt = try c.decodeIfPresent(Date.self, forKey: .fetchedAt) ?? .distantPast
        sourceHealth = try c.decodeIfPresent([String: DataSourceHealth].self, forKey: .sourceHealth) ?? [:]
    }

    public static let empty = DataContext()
}

/// Refresh timestamps and the most recent error for one data source.
public struct DataSourceHealth: Codable, Hashable, Sendable {
    public var lastSuccessAt: Date?
    public var lastError: String?
    public var lastErrorAt: Date?

    public init(lastSuccessAt: Date? = nil, lastError: String? = nil, lastErrorAt: Date? = nil) {
        self.lastSuccessAt = lastSuccessAt
        self.lastError = lastError
        self.lastErrorAt = lastErrorAt
    }

    func merged(with fallback: DataSourceHealth?) -> DataSourceHealth {
        guard let fallback else { return self }
        let success = [lastSuccessAt, fallback.lastSuccessAt].compactMap { $0 }.max()
        let errorDate = [lastErrorAt, fallback.lastErrorAt].compactMap { $0 }.max()
        let error = lastErrorAt == errorDate ? lastError : fallback.lastError
        return DataSourceHealth(lastSuccessAt: success, lastError: error, lastErrorAt: errorDate)
    }
}

/// Resolves `{{source.path | filter:arg}}` bindings against a `DataContext`.
///
/// Filters: `number:N`, `currency:CODE`, `percent:N`, `compact`, `upper`, `lower`,
/// `abs`, `signed[:N]`, `round`, `date:short|medium|long`, `time`, `relative`,
/// `sign:POS:NEG` (picks a string by the value's sign), `default:TEXT`.
public struct TemplateEngine: Sendable {
    public var context: DataContext
    public var locale: Locale

    public init(context: DataContext, locale: Locale = .current) {
        self.context = context
        self.locale = locale
    }

    private static let binding = try! NSRegularExpression(pattern: #"\{\{\s*(.+?)\s*\}\}"#)
    private static let itemLimit = 100

    /// Render a template string, replacing every binding.
    public func render(_ template: String?) -> String {
        guard let template, template.contains("{{") else { return template ?? "" }
        let ns = template as NSString
        var out = ""
        var cursor = 0
        for m in Self.binding.matches(in: template, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            out += evaluate(ns.substring(with: m.range(at: 1))).text
            cursor = m.range.location + m.range.length
        }
        out += ns.substring(from: cursor)
        return out
    }

    /// Numeric value of a template: a single binding resolving to a number, or a literal.
    public func number(_ template: String?) -> Double? {
        guard let template else { return nil }
        if let raw = singleBindingExpression(template) {
            return evaluate(raw, applyFilters: false).value?.doubleValue
        }
        return Double(render(template).trimmingCharacters(in: .whitespaces))
    }

    /// Array of numbers for charts. `{{prices.*.1}}` maps over arrays.
    public func series(_ template: String?) -> [Double] {
        guard let template else { return [] }
        let raw = singleBindingExpression(template) ?? template
        guard case .array(let items)? = evaluate(raw, applyFilters: false).value else { return [] }
        return items.compactMap { item in
            if let d = item.doubleValue { return d }
            // [[timestamp, value], …] pairs: take the last element.
            if case .array(let pair) = item { return pair.last?.doubleValue }
            return nil
        }
    }

    /// Items of a `list` node: the array `template` resolves to, capped so a runaway payload
    /// cannot stall the renderer. A single value counts as one item.
    public func items(_ template: String?) -> [JSONValue] {
        guard let template, !template.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        guard let value = rawValue(template) else { return [] }
        if case .array(let list) = value { return Array(list.prefix(Self.itemLimit)) }
        return [value]
    }

    /// Truthiness of a `when` condition: `false`, `0`, an empty or "false" string, an empty
    /// array or null hide the node; a missing binding keeps it visible.
    public func isTrue(_ template: String?) -> Bool {
        guard let template, !template.trimmingCharacters(in: .whitespaces).isEmpty else { return true }
        guard let value = rawValue(template) else { return true }
        switch value {
        case .bool(let b): return b
        case .number(let n): return n != 0
        case .string(let s):
            let t = s.trimmingCharacters(in: .whitespaces)
            return !(t.isEmpty || t == "0" || t.lowercased() == "false")
        case .array(let a): return !a.isEmpty
        case .null: return false
        case .object: return true
        }
    }

    /// A copy of the engine with `item` and `index` bound, for one repetition of a `list`
    /// node's children.
    public func rebinding(item: JSONValue, index: Int) -> TemplateEngine {
        var context = context
        context.values["item"] = item
        context.values["index"] = .number(Double(index))
        return TemplateEngine(context: context, locale: locale)
    }

    /// Raw value of a single binding (no filters), used for dates.
    public func rawValue(_ template: String?) -> JSONValue? {
        guard let template else { return nil }
        if let raw = singleBindingExpression(template) { return evaluate(raw, applyFilters: false).value }
        return .string(render(template))
    }

    /// Paths referenced by `template` that do not resolve in the current context.
    public func missingPaths(in template: String?) -> [String] {
        guard let template else { return [] }
        let ns = template as NSString
        return Self.binding.matches(in: template, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            let expr = ns.substring(with: m.range(at: 1))
            let path = Self.split(expr).path
            return resolve(path) == nil ? path : nil
        }
    }

    // MARK: - Evaluation

    private func singleBindingExpression(_ template: String) -> String? {
        let t = template.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("{{"), t.hasSuffix("}}"),
              t.components(separatedBy: "{{").count == 2 else { return nil }
        return String(t.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespaces)
    }

    private static func split(_ expr: String) -> (path: String, filters: [[String]]) {
        let parts = expr.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        let filters = parts.dropFirst().map { $0.split(separator: ":", omittingEmptySubsequences: false).map(String.init) }
        return (parts.first ?? "", Array(filters))
    }

    public func resolve(_ path: String) -> JSONValue? {
        let comps = path.split(separator: ".").map(String.init)
        guard let head = comps.first else { return nil }
        if head == "now" && comps.count == 1 { return .number(Date().timeIntervalSince1970) }
        return context.values[head]?.value(at: comps.dropFirst()[...])
    }

    private func evaluate(_ expr: String, applyFilters: Bool = true) -> (value: JSONValue?, text: String) {
        let (path, filters) = Self.split(expr)
        let value = resolve(path)
        guard applyFilters else { return (value, value?.displayString ?? "") }
        var text: String? = value.map(\.displayString)
        for f in filters {
            text = apply(filter: f, value: value, current: text)
        }
        return (value, text ?? "—")
    }

    private func apply(filter f: [String], value: JSONValue?, current: String?) -> String? {
        let name = f.first?.lowercased() ?? ""
        let arg = f.count > 1 ? f[1] : nil
        let d = value?.doubleValue
        switch name {
        case "default":
            return (current?.isEmpty ?? true) ? f.dropFirst().joined(separator: ":") : current
        case "upper": return current?.uppercased()
        case "lower": return current?.lowercased()
        case "number":
            guard let d else { return current }
            let digits = Int(arg ?? "") ?? 0
            return d.formatted(.number.precision(.fractionLength(digits)).locale(locale))
        case "round":
            guard let d else { return current }
            return String(Int64(d.rounded()))
        case "abs":
            guard let d else { return current }
            return abs(d).formatted(.number.precision(.fractionLength(0...2)).locale(locale))
        case "signed":
            guard let d else { return current }
            let s = if let n = Int(arg ?? "") {
                abs(d).formatted(.number.precision(.fractionLength(n)).locale(locale))
            } else {
                abs(d).formatted(.number.precision(.fractionLength(0...2)).locale(locale))
            }
            return (d >= 0 ? "+" : "−") + s
        case "currency":
            guard let d else { return current }
            let code = (arg?.isEmpty == false ? arg! : "USD").uppercased()
            return d.formatted(.currency(code: code).locale(locale))
        case "percent":
            guard let d else { return current }
            let digits = Int(arg ?? "") ?? 1
            return d.formatted(.number.precision(.fractionLength(digits)).locale(locale)) + "%"
        case "compact":
            guard let d else { return current }
            return d.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)).locale(locale))
        case "if":
            // Booleans and other truthy values (missing counts as false): if:YES:NO.
            return (value?.isTruthy ?? false) ? (arg ?? "") : (f.count > 2 ? f[2] : "")
        case "sign":
            guard let d else { return current }
            return d >= 0 ? (arg ?? "") : (f.count > 2 ? f[2] : "")
        case "date", "time", "relative":
            guard let value, let date = DateParser.date(from: value) else { return current }
            if name == "relative" {
                return date.formatted(.relative(presentation: .named).locale(locale))
            }
            if name == "time" { return date.formatted(date: .omitted, time: .shortened) }
            let style: Date.FormatStyle.DateStyle = switch arg {
            case "long": .long
            case "medium": .abbreviated
            default: .numeric
            }
            return date.formatted(date: style, time: .omitted)
        default:
            return current
        }
    }
}

public enum DateParser {
    /// `now`, ISO-8601 strings, or epoch seconds / milliseconds.
    public static func date(from value: JSONValue) -> Date? {
        switch value {
        case .number(let n):
            return Date(timeIntervalSince1970: n > 1e11 ? n / 1000 : n)
        case .string(let s):
            let t = s.trimmingCharacters(in: .whitespaces)
            if t.lowercased() == "now" { return Date() }
            if let n = Double(t) { return date(from: .number(n)) }
            let iso = ISO8601DateFormatter()
            for opts: ISO8601DateFormatter.Options in [
                [.withInternetDateTime, .withFractionalSeconds], [.withInternetDateTime], [.withFullDate],
            ] {
                iso.formatOptions = opts
                if let d = iso.date(from: t) { return d }
            }
            return nil
        default:
            return nil
        }
    }
}
