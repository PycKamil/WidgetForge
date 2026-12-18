import CoreGraphics
import Foundation

/// The widget sizes macOS offers. Mirrors `WidgetFamily` without depending on WidgetKit,
/// so the spec model stays usable from the CLI and tests.
public enum WidgetFamilyKind: String, Codable, CaseIterable, Sendable, Identifiable {
    case small, medium, large, extraLarge

    public var id: String { rawValue }

    /// Approximate on-screen point sizes on macOS, used for previews and PNG renders.
    public var previewSize: CGSize {
        switch self {
        case .small: CGSize(width: 170, height: 170)
        case .medium: CGSize(width: 364, height: 170)
        case .large: CGSize(width: 364, height: 382)
        case .extraLarge: CGSize(width: 760, height: 382)
        }
    }

    public var displayName: String {
        switch self {
        case .small: "Small"
        case .medium: "Medium"
        case .large: "Large"
        case .extraLarge: "Extra Large"
        }
    }
}

/// A complete, declarative widget description. This is what AI clients write through the MCP server.
///
/// Decoding is lenient: optional fields may be omitted, and empty strings / sentinel
/// numbers mean "not set", so both terse and fully spelled-out specs from AI clients work.
public struct WidgetSpec: Codable, Hashable, Sendable {
    public var name: String
    public var summary: String
    public var refreshMinutes: Int
    /// Seconds between runs of the widget's command sources while the app is open (1–60).
    /// 0 means off: commands follow `refreshMinutes` like everything else. See `effectiveLiveSeconds`.
    public var liveSeconds: Int
    public var background: Background
    public var dataSources: [DataSource]
    public var layouts: [Layout]
    /// JavaScript (JSX allowed) defining `render({ data, family, size, now })`. Its output
    /// replaces the layout of each family in `scriptFamilies`; see `ScriptEngine`.
    public var script: String
    /// Sizes the script renders. Empty means small and medium.
    public var families: [WidgetFamilyKind]
    /// Initial values of the widget's state, which buttons change and `{{state.key}}` reads.
    public var state: [String: JSONValue]
    /// Settings each variant of the widget can set, read as `{{param.id}}`; see `WidgetParameter`.
    public var parameters: [WidgetParameter]

    public init(
        name: String,
        summary: String = "",
        refreshMinutes: Int = 30,
        liveSeconds: Int = 0,
        background: Background = .init(),
        dataSources: [DataSource] = [],
        layouts: [Layout],
        script: String = "",
        families: [WidgetFamilyKind] = [],
        state: [String: JSONValue] = [:],
        parameters: [WidgetParameter] = []
    ) {
        self.name = name
        self.summary = summary
        self.refreshMinutes = refreshMinutes
        self.liveSeconds = liveSeconds
        self.background = background
        self.dataSources = dataSources
        self.layouts = layouts
        self.script = script
        self.families = families
        self.state = state
        self.parameters = parameters
    }

    public var hasScript: Bool { !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    public var scriptFamilies: [WidgetFamilyKind] {
        guard hasScript else { return [] }
        return families.isEmpty ? [.small, .medium] : families
    }

    private enum CodingKeys: String, CodingKey {
        case name, summary, refreshMinutes, liveSeconds, background, dataSources, layouts, script, families, state, parameters
    }

    // Omit the script fields when unused, keeping JSON-only specs terse.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encode(summary, forKey: .summary)
        try c.encode(refreshMinutes, forKey: .refreshMinutes)
        if liveSeconds > 0 { try c.encode(liveSeconds, forKey: .liveSeconds) }
        try c.encode(background, forKey: .background)
        try c.encode(dataSources, forKey: .dataSources)
        try c.encode(layouts, forKey: .layouts)
        if hasScript { try c.encode(script, forKey: .script) }
        if !families.isEmpty { try c.encode(families, forKey: .families) }
        if !state.isEmpty { try c.encode(state, forKey: .state) }
        if !parameters.isEmpty { try c.encode(parameters, forKey: .parameters) }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        refreshMinutes = try c.decodeIfPresent(Int.self, forKey: .refreshMinutes) ?? 30
        liveSeconds = try c.decodeIfPresent(Int.self, forKey: .liveSeconds) ?? 0
        background = try c.decodeIfPresent(Background.self, forKey: .background) ?? .init()
        dataSources = try c.decodeIfPresent([DataSource].self, forKey: .dataSources) ?? []
        layouts = try c.decodeIfPresent([Layout].self, forKey: .layouts) ?? []
        script = try c.decodeIfPresent(String.self, forKey: .script) ?? ""
        families = try c.decodeIfPresent([WidgetFamilyKind].self, forKey: .families) ?? []
        state = try c.decodeIfPresent([String: JSONValue].self, forKey: .state) ?? [:]
        parameters = try c.decodeIfPresent([WidgetParameter].self, forKey: .parameters) ?? []
    }

    /// Families this spec has a layout for.
    public var supportedFamilies: [WidgetFamilyKind] {
        WidgetFamilyKind.allCases.filter { f in layouts.contains { $0.family == f } || scriptFamilies.contains(f) }
    }

    /// The layout for `family`, falling back to the nearest size the spec does define.
    public func layout(for family: WidgetFamilyKind) -> Layout? {
        if let exact = layouts.first(where: { $0.family == family }) { return exact }
        let order: [WidgetFamilyKind] = switch family {
        case .small: [.medium, .large, .extraLarge]
        case .medium: [.large, .small, .extraLarge]
        case .large: [.extraLarge, .medium, .small]
        case .extraLarge: [.large, .medium, .small]
        }
        for f in order { if let l = layouts.first(where: { $0.family == f }) { return l } }
        return nil
    }

    /// Clamp the refresh interval to something WidgetKit's budget can sustain.
    public var effectiveRefreshMinutes: Int { min(max(refreshMinutes, 15), 24 * 60) }

    /// Live interval in seconds, clamped to 1–60, or nil when the widget isn't live or has no
    /// command sources (only the app runs commands, so only command data can go live).
    public var effectiveLiveSeconds: Int? {
        guard liveSeconds > 0, dataSources.contains(where: \.isCommand) else { return nil }
        return min(max(liveSeconds, 1), 60)
    }
}

public struct Background: Codable, Hashable, Sendable {
    public enum Style: String, Codable, Sendable { case system, solid, linear, radial, image }
    public var style: Style
    /// Hex (`#RRGGBB`, `#RRGGBBAA`) or semantic color names; see `ColorParser`.
    /// For `image`, the first color shows until the image loads (and if it fails).
    public var colors: [String]
    /// Colors for dark appearance; used when the widget renders in dark mode. Empty: `colors`
    /// applies to both appearances.
    public var colorsDark: [String]
    /// Image URL for the `image` style (template): PNG, JPEG, SVG, … up to the resolver's size limit.
    public var url: String
    /// 0…1: a black overlay drawn over an `image` background so light text stays legible.
    public var dim: Double?

    public init(style: Style = .system, colors: [String] = [], colorsDark: [String] = [], url: String = "", dim: Double? = nil) {
        self.style = style
        self.colors = colors
        self.colorsDark = colorsDark
        self.url = url
        self.dim = dim
    }

    private enum CodingKeys: String, CodingKey { case style, colors, colorsDark, url, dim }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        style = (try? c.decodeIfPresent(Style.self, forKey: .style)) ?? .system
        colors = try c.decodeIfPresent([String].self, forKey: .colors) ?? []
        colorsDark = try c.decodeIfPresent([String].self, forKey: .colorsDark) ?? []
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        let d = try c.decodeIfPresent(Double.self, forKey: .dim)
        dim = d.flatMap { $0 > 0 ? min($0, 1) : nil }
    }

    // Omit the image fields when unused, keeping specs terse.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(style, forKey: .style)
        try c.encode(colors, forKey: .colors)
        if !colorsDark.isEmpty { try c.encode(colorsDark, forKey: .colorsDark) }
        if !url.isEmpty { try c.encode(url, forKey: .url) }
        try c.encodeIfPresent(dim, forKey: .dim)
    }

    /// The image URL template, when this background shows an image.
    public var imageURL: String? {
        style == .image && !url.trimmingCharacters(in: .whitespaces).isEmpty ? url : nil
    }
}

extension WidgetSpec {
    /// URL templates of every image the spec draws: image nodes and an image background.
    public var imageURLTemplates: [String] {
        layouts.flatMap(\.nodes).filter { $0.kind == .image }.compactMap(\.url) + [background.imageURL].compactMap { $0 }
    }
}

public struct DataSource: Codable, Hashable, Sendable, Identifiable {
    public struct Header: Codable, Hashable, Sendable {
        public var name: String
        public var value: String
        public init(name: String, value: String) { self.name = name; self.value = value }
    }

    /// Identifier used in bindings: `{{<id>.path.to.value}}`.
    public var id: String
    public var url: String
    public var method: String
    public var headers: [Header]
    public var body: String
    /// Shell command whose stdout is the data, used instead of `url`. Only the WidgetForge
    /// app runs these (the widget extension is sandboxed), and only once the user approves
    /// the exact command; see `CommandRunner` and `CommandApprovals`.
    public var command: String
    /// JavaScript defining `load({ now })` that returns JSON, used instead of `url` or
    /// `command`. Runs wherever the resolver runs with `fetch`, `store` and `now` bridges;
    /// see `ScriptSource`.
    public var script: String

    public var isCommand: Bool { !command.trimmingCharacters(in: .whitespaces).isEmpty }
    public var isScript: Bool { !script.trimmingCharacters(in: .whitespaces).isEmpty }

    private enum CodingKeys: String, CodingKey { case id, url, method, headers, body, command, script }

    public init(id: String, url: String = "", method: String = "GET", headers: [Header] = [], body: String = "", command: String = "", script: String = "") {
        self.id = id
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
        self.command = command
        self.script = script
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        method = try c.decodeIfPresent(String.self, forKey: .method).flatMap { $0.isEmpty ? nil : $0 } ?? "GET"
        headers = try c.decodeIfPresent([Header].self, forKey: .headers) ?? []
        body = try c.decodeIfPresent(String.self, forKey: .body) ?? ""
        command = try c.decodeIfPresent(String.self, forKey: .command) ?? ""
        script = try c.decodeIfPresent(String.self, forKey: .script) ?? ""
    }

    // Omit `command` and `script` when unused, keeping URL sources terse.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(url, forKey: .url)
        try c.encode(method, forKey: .method)
        try c.encode(headers, forKey: .headers)
        try c.encode(body, forKey: .body)
        if isCommand { try c.encode(command, forKey: .command) }
        if isScript { try c.encode(script, forKey: .script) }
    }
}

/// One size variant of the widget. Nodes form a tree through `Node.children`, stored
/// flat because structured outputs do not accept recursive JSON schemas.
public struct Layout: Codable, Hashable, Sendable {
    public var family: WidgetFamilyKind
    public var root: String
    public var nodes: [Node]

    public init(family: WidgetFamilyKind, root: String, nodes: [Node]) {
        self.family = family
        self.root = root
        self.nodes = nodes
    }

    public var nodesByID: [String: Node] {
        Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }
}

public struct Node: Codable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case vstack, hstack, zstack, spacer, divider, list
        case text, symbol, image, gauge, progress, chart, date, link
        case shape, path
        case button
    }
    public enum ShapeKind: String, Codable, Sendable, CaseIterable { case rectangle, roundedRectangle, circle, capsule, ellipse }
    public enum FillRule: String, Codable, Sendable, CaseIterable { case nonzero, evenodd }
    public enum Font: String, Codable, Sendable, CaseIterable {
        case largeTitle, title, title2, title3, headline, subheadline, body, callout, footnote, caption, caption2
    }
    public enum Weight: String, Codable, Sendable, CaseIterable {
        case regular, ultraLight, thin, light, medium, semibold, bold, heavy, black
    }
    public enum Design: String, Codable, Sendable, CaseIterable { case `default`, rounded, monospaced, serif }
    public enum Alignment: String, Codable, Sendable, CaseIterable { case leading, center, trailing }
    public enum ChartStyle: String, Codable, Sendable, CaseIterable { case line, area, bar }
    public enum DateStyle: String, Codable, Sendable, CaseIterable { case time, date, relative, timer, offset }

    public var id: String
    public var kind: Kind
    public var children: [String]
    /// Binding resolving to an array, for `list`: its children render once per item with
    /// `item` and `index` bound. At most 100 items render.
    public var each: String?
    /// Condition template: the node hides when it resolves to false, 0, an empty string or an
    /// empty array. A missing binding keeps the node visible.
    public var when: String?
    /// Text content (template). For `date`: `now`, ISO-8601, or epoch seconds/ms (template).
    public var text: String?
    /// SF Symbol name (template), for `symbol`.
    public var symbol: String?
    /// Image URL for `image`, destination for `link` (template).
    public var url: String?
    /// Numeric value template for `gauge` / `progress`.
    public var value: String?
    public var minValue: Double?
    public var maxValue: Double?
    /// Path template resolving to an array of numbers, for `chart`. Supports `*` wildcards.
    public var series: String?
    public var chartStyle: ChartStyle?
    public var dateStyle: DateStyle?
    public var font: Font?
    public var fontSize: Double?
    public var weight: Weight?
    public var design: Design?
    /// Foreground color (template, so it can depend on data, e.g. `{{x.change|sign:green:red}}`).
    public var color: String?
    /// Dark-appearance foreground; used when the widget renders in dark mode, else `color`.
    public var colorDark: String?
    public var backgroundColor: String?
    /// Dark-appearance background fill; used when the widget renders in dark mode, else `backgroundColor`.
    public var backgroundColorDark: String?
    public var alignment: Alignment?
    public var spacing: Double?
    public var padding: Double?
    public var cornerRadius: Double?
    public var lineLimit: Int?
    /// 0…1: how far text may shrink to fit before truncating. Unset: text with a `lineLimit`
    /// truncates at full size; text without one may shrink to 0.6.
    public var minScale: Double?
    public var fillWidth: Bool
    public var fillHeight: Bool
    /// Which shape a `shape` node draws.
    public var shape: ShapeKind?
    /// SVG path data for `path` nodes (template).
    public var d: String?
    /// The `path` coordinate space, "minX minY width height"; defaults to the path's bounds.
    public var viewBox: String?
    public var fillRule: FillRule?
    /// Outline color: the outline of a shape/path, or a border around any other node.
    public var stroke: String?
    /// Dark-appearance outline/border color; used when the widget renders in dark mode, else `stroke`.
    public var strokeDark: String?
    public var lineWidth: Double?
    /// Gradient colors: the fill of a shape/path, or the background of any other node.
    public var gradient: [String]?
    /// Dark-appearance gradient colors; used when the widget renders in dark mode, else `gradient`.
    public var gradientDark: [String]?
    /// Gradient direction in degrees: 0 runs left→right, 90 top→bottom (the default).
    public var gradientAngle: Double?
    /// Fixed size in points.
    public var width: Double?
    public var height: Double?
    public var opacity: Double?
    /// Rotation in degrees, clockwise.
    public var rotation: Double?
    public var offsetX: Double?
    public var offsetY: Double?
    /// What a `button` does when clicked.
    public var action: NodeAction?

    public init(
        id: String, kind: Kind, children: [String] = [], each: String? = nil, when: String? = nil, text: String? = nil, symbol: String? = nil,
        url: String? = nil, value: String? = nil, minValue: Double? = nil, maxValue: Double? = nil,
        series: String? = nil, chartStyle: ChartStyle? = nil, dateStyle: DateStyle? = nil,
        font: Font? = nil, fontSize: Double? = nil, weight: Weight? = nil, design: Design? = nil,
        color: String? = nil, colorDark: String? = nil,
        backgroundColor: String? = nil, backgroundColorDark: String? = nil, alignment: Alignment? = nil,
        spacing: Double? = nil, padding: Double? = nil, cornerRadius: Double? = nil,
        lineLimit: Int? = nil, minScale: Double? = nil, fillWidth: Bool = false, fillHeight: Bool = false,
        shape: ShapeKind? = nil, d: String? = nil, viewBox: String? = nil, fillRule: FillRule? = nil,
        stroke: String? = nil, strokeDark: String? = nil, lineWidth: Double? = nil,
        gradient: [String]? = nil, gradientDark: [String]? = nil, gradientAngle: Double? = nil,
        width: Double? = nil, height: Double? = nil, opacity: Double? = nil, rotation: Double? = nil,
        offsetX: Double? = nil, offsetY: Double? = nil, action: NodeAction? = nil
    ) {
        self.id = id; self.kind = kind; self.children = children; self.each = each; self.when = when; self.text = text
        self.symbol = symbol; self.url = url; self.value = value; self.minValue = minValue
        self.maxValue = maxValue; self.series = series; self.chartStyle = chartStyle
        self.dateStyle = dateStyle; self.font = font; self.fontSize = fontSize; self.weight = weight
        self.design = design; self.color = color; self.colorDark = colorDark
        self.backgroundColor = backgroundColor; self.backgroundColorDark = backgroundColorDark
        self.alignment = alignment; self.spacing = spacing; self.padding = padding
        self.cornerRadius = cornerRadius; self.lineLimit = lineLimit; self.minScale = minScale
        self.fillWidth = fillWidth; self.fillHeight = fillHeight
        self.shape = shape; self.d = d; self.viewBox = viewBox; self.fillRule = fillRule
        self.stroke = stroke; self.strokeDark = strokeDark; self.lineWidth = lineWidth
        self.gradient = gradient; self.gradientDark = gradientDark
        self.gradientAngle = gradientAngle; self.width = width; self.height = height
        self.opacity = opacity; self.rotation = rotation; self.offsetX = offsetX; self.offsetY = offsetY
        self.action = action
    }

    // Lenient decoding: "", "none" and negative sentinels (-1) mean "not set".
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func str(_ k: CodingKeys) throws -> String? {
            guard let s = try c.decodeIfPresent(String.self, forKey: k) else { return nil }
            return s.isEmpty ? nil : s
        }
        func num(_ k: CodingKeys) throws -> Double? {
            guard let d = try c.decodeIfPresent(Double.self, forKey: k) else { return nil }
            return d < 0 ? nil : d
        }
        func enm<E: RawRepresentable>(_ k: CodingKeys, _: E.Type) throws -> E? where E.RawValue == String {
            guard let s = try str(k), s != "none" else { return nil }
            return E(rawValue: s)
        }
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(Kind.self, forKey: .kind)
        children = try c.decodeIfPresent([String].self, forKey: .children) ?? []
        each = try str(.each)
        when = try str(.when)
        text = try str(.text)
        symbol = try str(.symbol)
        url = try str(.url)
        value = try str(.value)
        // min/max can legitimately be negative, so only nil means unset.
        minValue = try c.decodeIfPresent(Double.self, forKey: .minValue)
        maxValue = try c.decodeIfPresent(Double.self, forKey: .maxValue)
        series = try str(.series)
        chartStyle = try enm(.chartStyle, ChartStyle.self)
        dateStyle = try enm(.dateStyle, DateStyle.self)
        font = try enm(.font, Font.self)
        fontSize = try num(.fontSize).flatMap { $0 == 0 ? nil : $0 }
        weight = try enm(.weight, Weight.self)
        design = try enm(.design, Design.self)
        color = try str(.color)
        colorDark = try str(.colorDark)
        backgroundColor = try str(.backgroundColor)
        backgroundColorDark = try str(.backgroundColorDark)
        alignment = try enm(.alignment, Alignment.self)
        spacing = try num(.spacing)
        padding = try num(.padding)
        cornerRadius = try num(.cornerRadius)
        lineLimit = try c.decodeIfPresent(Int.self, forKey: .lineLimit).flatMap { $0 > 0 ? $0 : nil }
        minScale = try num(.minScale).flatMap { $0 == 0 ? nil : min($0, 1) }
        fillWidth = try c.decodeIfPresent(Bool.self, forKey: .fillWidth) ?? false
        fillHeight = try c.decodeIfPresent(Bool.self, forKey: .fillHeight) ?? false
        shape = try enm(.shape, ShapeKind.self)
        d = try str(.d)
        viewBox = try str(.viewBox)
        fillRule = try enm(.fillRule, FillRule.self)
        stroke = try str(.stroke)
        strokeDark = try str(.strokeDark)
        lineWidth = try num(.lineWidth).flatMap { $0 == 0 ? nil : $0 }
        gradient = try c.decodeIfPresent([String].self, forKey: .gradient).flatMap { $0.isEmpty ? nil : $0 }
        gradientDark = try c.decodeIfPresent([String].self, forKey: .gradientDark).flatMap { $0.isEmpty ? nil : $0 }
        // Angles, rotation and offsets can be negative; only nil means unset.
        gradientAngle = try c.decodeIfPresent(Double.self, forKey: .gradientAngle)
        width = try num(.width).flatMap { $0 == 0 ? nil : $0 }
        height = try num(.height).flatMap { $0 == 0 ? nil : $0 }
        opacity = try c.decodeIfPresent(Double.self, forKey: .opacity).map { min(max($0, 0), 1) }
        rotation = try c.decodeIfPresent(Double.self, forKey: .rotation)
        offsetX = try c.decodeIfPresent(Double.self, forKey: .offsetX)
        offsetY = try c.decodeIfPresent(Double.self, forKey: .offsetY)
        action = try c.decodeIfPresent(NodeAction.self, forKey: .action)
    }
}

/// A saved widget: the spec plus the conversation that produced it.
public struct WidgetDocument: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var createdAt: Date
    public var updatedAt: Date
    /// Every prompt the user sent for this widget, oldest first.
    public var prompts: [String]
    public var spec: WidgetSpec
    /// Named parameter values, each offered on the desktop as its own widget. Kept outside the
    /// spec, so design updates and restored versions keep them.
    public var variants: [WidgetVariant]

    public init(id: UUID = UUID(), prompts: [String], spec: WidgetSpec, variants: [WidgetVariant] = []) {
        self.id = id
        self.createdAt = Date()
        self.updatedAt = Date()
        self.prompts = prompts
        self.spec = spec
        self.variants = variants
    }

    private enum CodingKeys: String, CodingKey { case id, createdAt, updatedAt, prompts, spec, variants }

    // Documents saved before variants existed have none.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        prompts = try c.decodeIfPresent([String].self, forKey: .prompts) ?? []
        spec = try c.decode(WidgetSpec.self, forKey: .spec)
        variants = try c.decodeIfPresent([WidgetVariant].self, forKey: .variants) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(prompts, forKey: .prompts)
        try c.encode(spec, forKey: .spec)
        if !variants.isEmpty { try c.encode(variants, forKey: .variants) }
    }
}
