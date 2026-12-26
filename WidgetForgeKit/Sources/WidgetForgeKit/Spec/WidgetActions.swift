import Foundation
import SwiftUI

/// What a `button` node does. State actions change one key of the widget's state, which
/// templates read as `{{state.key}}` and scripts as `data.state.key`.
public struct NodeAction: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// Refetch the widget's data now.
        case refresh
        /// Flip a boolean (a missing value counts as false).
        case toggle
        /// Add / subtract `step` (default 1), kept within `minValue`…`maxValue`.
        case increment, decrement
        /// Store `value`.
        case set
        /// Step to the next of `options`, wrapping around.
        case cycle
        /// Back to the spec's initial value: of `key`, or of all state when `key` is unset.
        case reset
    }

    public var type: Kind
    public var key: String?
    public var value: JSONValue?
    public var step: Double?
    public var options: [JSONValue]?
    public var minValue: Double?
    public var maxValue: Double?

    public init(type: Kind, key: String? = nil, value: JSONValue? = nil, step: Double? = nil,
                options: [JSONValue]? = nil, minValue: Double? = nil, maxValue: Double? = nil) {
        self.type = type
        self.key = key
        self.value = value
        self.step = step
        self.options = options
        self.minValue = minValue
        self.maxValue = maxValue
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = try c.decode(Kind.self, forKey: .type)
        key = try c.decodeIfPresent(String.self, forKey: .key).flatMap { $0.isEmpty ? nil : $0 }
        value = try c.decodeIfPresent(JSONValue.self, forKey: .value)
        step = try c.decodeIfPresent(Double.self, forKey: .step)
        options = try c.decodeIfPresent([JSONValue].self, forKey: .options).flatMap { $0.isEmpty ? nil : $0 }
        minValue = try c.decodeIfPresent(Double.self, forKey: .minValue)
        maxValue = try c.decodeIfPresent(Double.self, forKey: .maxValue)
    }

    /// Whether the action changes state (everything but `refresh`).
    public var changesState: Bool { type != .refresh }

    /// Why this action can't work, or nil.
    public var problem: String? {
        switch type {
        case .refresh: nil
        case .reset: nil
        case .toggle, .increment, .decrement: key == nil ? "`\(type.rawValue)` needs a `key`" : nil
        case .set: key == nil ? "`set` needs a `key`" : value == nil ? "`set` needs a `value`" : nil
        case .cycle: key == nil ? "`cycle` needs a `key`" : options == nil ? "`cycle` needs `options`" : nil
        }
    }

    /// Applies the action to `state` (the stored values, without defaults).
    public func apply(to state: inout [String: JSONValue], defaults: [String: JSONValue]) {
        let current = key.flatMap { state[$0] ?? defaults[$0] }
        switch type {
        case .refresh:
            return
        case .reset:
            if let key { state[key] = nil } else { state = [:] }
        case .toggle:
            guard let key else { return }
            state[key] = .bool(!(current?.isTruthy ?? false))
        case .increment, .decrement:
            guard let key else { return }
            let delta = (step ?? 1) * (type == .increment ? 1 : -1)
            var next = (current?.doubleValue ?? 0) + delta
            if let minValue { next = max(next, minValue) }
            if let maxValue { next = min(next, maxValue) }
            state[key] = .number(next)
        case .set:
            guard let key, let value else { return }
            state[key] = value
        case .cycle:
            guard let key, let options, !options.isEmpty else { return }
            let index = current.flatMap { options.firstIndex(of: $0) }.map { ($0 + 1) % options.count } ?? 0
            state[key] = options[index]
        }
    }
}

extension JSONValue {
    var isTruthy: Bool {
        switch self {
        case .null: false
        case .bool(let b): b
        case .number(let n): n != 0
        case .string(let s): !s.isEmpty && s != "false" && s != "0"
        case .array(let a): !a.isEmpty
        case .object(let o): !o.isEmpty
        }
    }
}

public extension DataContext {
    /// Source id under which the widget's state is bound.
    static let stateKey = "state"

    /// The bound state values, as script data sources receive them in `data.state`.
    var state: [String: JSONValue]? {
        if case .object(let object)? = values[Self.stateKey] { object } else { nil }
    }

    /// The context with `state` bound to the spec's initial values overlaid by `stored`.
    func withState(defaults: [String: JSONValue], stored: [String: JSONValue]?) -> DataContext {
        guard !defaults.isEmpty || !(stored ?? [:]).isEmpty else { return self }
        var out = self
        out.values[Self.stateKey] = .object(defaults.merging(stored ?? [:]) { _, new in new })
        return out
    }
}

// MARK: - Storage

public extension SpecStore {
    /// The values buttons have set for a widget (initial values live in the spec).
    func loadState(_ id: UUID) -> [String: JSONValue] {
        (try? JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: stateURL(id)))) ?? [:]
    }

    func saveState(_ state: [String: JSONValue], for id: UUID) {
        try? FileManager.default.createDirectory(at: stateURL(id).deletingLastPathComponent(), withIntermediateDirectories: true)
        if state.isEmpty {
            try? FileManager.default.removeItem(at: stateURL(id))
        } else {
            try? JSONEncoder().encode(state).write(to: stateURL(id), options: .atomic)
        }
    }

    /// Runs a button's action for a widget. Refresh asks the next timeline to refetch, and the
    /// app to run the widget's commands, because the extension can't.
    /// `id` is a widget's or a variant's: each keeps its own state.
    func perform(_ action: NodeAction, for id: UUID) {
        guard action.changesState else {
            requestRefresh(id)
            if instance(id)?.spec.dataSources.contains(where: { $0.isCommand }) == true { requestCommandRun(id) }
            return
        }
        guard let spec = instance(id)?.spec else { return }
        var state = loadState(id)
        action.apply(to: &state, defaults: spec.state)
        // Values equal to the initial ones needn't be stored.
        state = state.filter { spec.state[$0.key] != $0.value }
        saveState(state, for: id)
    }

    /// `context` with the widget's current state bound.
    func contextWithState(_ context: DataContext, for doc: WidgetDocument) -> DataContext {
        context.withState(defaults: doc.spec.state, stored: loadState(doc.id))
    }

    /// Marks that the user asked for fresh data; the widget's next timeline fetches regardless of cache age.
    func requestRefresh(_ id: UUID) {
        try? FileManager.default.createDirectory(at: refreshURL(id).deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data().write(to: refreshURL(id))
    }

    /// True (once) when a refresh was requested since the last call.
    func consumeRefreshRequest(_ id: UUID) -> Bool {
        guard FileManager.default.fileExists(atPath: refreshURL(id).path) else { return false }
        try? FileManager.default.removeItem(at: refreshURL(id))
        return true
    }

    /// Asks the app to run a widget's commands now. Kept apart from the refresh marker, which the
    /// extension's next timeline removes.
    func requestCommandRun(_ id: UUID) {
        try? FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        try? Data().write(to: commandRunURL(id))
    }

    /// The widgets and variants whose commands were requested since the last call.
    func consumeCommandRunRequests() -> Set<UUID> {
        let files = (try? FileManager.default.contentsOfDirectory(at: stateDirectory, includingPropertiesForKeys: nil)) ?? []
        let requests = files.filter { $0.pathExtension == Self.commandRunExtension }
        for file in requests { try? FileManager.default.removeItem(at: file) }
        return Set(requests.compactMap { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) })
    }

    internal func deleteState(_ id: UUID) {
        try? FileManager.default.removeItem(at: stateURL(id))
        try? FileManager.default.removeItem(at: refreshURL(id))
        try? FileManager.default.removeItem(at: commandRunURL(id))
    }

    /// Holds button state and refresh requests. The app watches it for command run requests.
    var stateDirectory: URL { root.appendingPathComponent("state", isDirectory: true) }

    private static var commandRunExtension: String { "run-commands" }

    private func stateURL(_ id: UUID) -> URL {
        stateDirectory.appendingPathComponent("\(id.uuidString).json")
    }

    private func refreshURL(_ id: UUID) -> URL {
        stateDirectory.appendingPathComponent("\(id.uuidString).refresh")
    }

    private func commandRunURL(_ id: UUID) -> URL {
        stateDirectory.appendingPathComponent("\(id.uuidString).\(Self.commandRunExtension)")
    }
}

// MARK: - Rendering

/// Turns a `button` node's label into a working control. Each host supplies its own: the widget
/// extension a `Button(intent:)`, the app a plain button. Without one, buttons draw just their label.
public struct SpecActionButtonMaker: Sendable {
    public let make: @MainActor @Sendable (NodeAction, AnyView) -> AnyView

    public init(_ make: @escaping @MainActor @Sendable (NodeAction, AnyView) -> AnyView) {
        self.make = make
    }
}

/// Turns an http(s) `link` node's label into a control that opens the browser. The widget
/// extension supplies a `Button(intent:)` running its own intent; without one, a `Link` is used.
public struct SpecLinkButtonMaker: Sendable {
    public let make: @MainActor @Sendable (URL, AnyView) -> AnyView

    public init(_ make: @escaping @MainActor @Sendable (URL, AnyView) -> AnyView) {
        self.make = make
    }
}

public extension EnvironmentValues {
    @Entry var specActionButton: SpecActionButtonMaker? = nil
    @Entry var specLinkButton: SpecLinkButtonMaker? = nil
}
