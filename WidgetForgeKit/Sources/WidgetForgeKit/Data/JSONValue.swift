import Foundation

/// A Sendable, Codable JSON tree, used for fetched data and the on-disk data cache.
public enum JSONValue: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(data: Data) throws {
        let any = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        self = JSONValue(any: any)
    }

    public init(any: Any) {
        switch any {
        case let n as NSNumber:
            // NSNumber bridges both Bool and numbers; distinguish via its type encoding.
            if CFGetTypeID(n) == CFBooleanGetTypeID() { self = .bool(n.boolValue) } else { self = .number(n.doubleValue) }
        case let s as String: self = .string(s)
        case let a as [Any]: self = .array(a.map(JSONValue.init(any:)))
        case let o as [String: Any]: self = .object(o.mapValues(JSONValue.init(any:)))
        default: self = .null
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .number(let n): n
        case .string(let s): Double(s.trimmingCharacters(in: .whitespaces))
        case .bool(let b): b ? 1 : 0
        default: nil
        }
    }

    /// Plain-text rendering used when a binding has no formatting filter.
    public var displayString: String {
        switch self {
        case .null: ""
        case .bool(let b): b ? "true" : "false"
        case .number(let n):
            n.rounded() == n && abs(n) < 1e15 ? String(Int64(n)) : String(format: "%.2f", n)
        case .string(let s): s
        case .array(let a): a.map(\.displayString).joined(separator: ", ")
        case .object: "{…}"
        }
    }

    /// Resolve a dot path. Numeric components index arrays, `*` maps over arrays,
    /// `count` on an array returns its length, `last` / `first` pick ends.
    public func value(at path: ArraySlice<String>) -> JSONValue? {
        guard let head = path.first else { return self }
        let rest = path.dropFirst()
        switch self {
        case .object(let o):
            return o[head]?.value(at: rest)
        case .array(let a):
            if head == "*" { return .array(a.compactMap { $0.value(at: rest) }) }
            if head == "count" { return rest.isEmpty ? .number(Double(a.count)) : nil }
            if head == "first" { return a.first?.value(at: rest) }
            if head == "last" { return a.last?.value(at: rest) }
            guard let i = Int(head) else { return nil }
            let idx = i < 0 ? a.count + i : i
            return a.indices.contains(idx) ? a[idx].value(at: rest) : nil
        default:
            return nil
        }
    }

    /// Short, pretty-printed sample of this value for repair prompts.
    public func sample(limit: Int = 3000) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let text = (try? enc.encode(truncated(depth: 0))).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        return text.count > limit ? String(text.prefix(limit)) + "\n…(truncated)" : text
    }

    private func truncated(depth: Int) -> JSONValue {
        switch self {
        case .array(let a):
            guard depth < 6 else { return .string("[\(a.count) items]") }
            return .array(a.prefix(3).map { $0.truncated(depth: depth + 1) })
        case .object(let o):
            guard depth < 6 else { return .string("{…}") }
            return .object(o.mapValues { $0.truncated(depth: depth + 1) })
        default:
            return self
        }
    }
}
