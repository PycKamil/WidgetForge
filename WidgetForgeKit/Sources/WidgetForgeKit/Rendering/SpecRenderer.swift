import AppKit
import Charts
import SwiftUI

/// Renders one `Layout` of a spec as SwiftUI. Used identically by the widget
/// extension, the in-app preview and the CLI's PNG renderer.
public struct SpecContentView: View {
    let layout: Layout
    let engine: TemplateEngine
    let nodes: [String: Node]

    public init(layout: Layout, context: DataContext) {
        self.layout = layout
        self.engine = TemplateEngine(context: context)
        self.nodes = layout.nodesByID
    }

    public var body: some View {
        NodeView(id: layout.root, nodes: nodes, engine: engine, depth: 0)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The widget background described by a spec.
public struct SpecBackgroundView: View {
    let background: Background
    let context: DataContext
    @Environment(\.colorScheme) private var colorScheme

    /// `context` supplies the downloaded image for an `image` background (and its URL bindings).
    public init(_ background: Background, context: DataContext = .empty) {
        self.background = background
        self.context = context
    }

    public var body: some View {
        let colors = (colorScheme == .dark && !background.colorsDark.isEmpty ? background.colorsDark : background.colors)
            .compactMap(ColorParser.color)
        switch background.style {
        case .image:
            let fallback = colors.first ?? Color(nsColor: .windowBackgroundColor)
            let url = TemplateEngine(context: context).render(background.imageURL)
            fallback
                .overlay {
                    if let data = context.images[url], let img = NSImage(data: data) {
                        Image(nsImage: img).resizable().scaledToFill()
                    }
                }
                .overlay { if let dim = background.dim { Color.black.opacity(dim) } }
                .clipped()
        case .system:
            Color(nsColor: .windowBackgroundColor)
        case .solid:
            colors.first ?? Color(nsColor: .windowBackgroundColor)
        case .linear:
            LinearGradient(colors: colors.isEmpty ? [.gray] : colors, startPoint: .topLeading, endPoint: .bottomTrailing)
        case .radial:
            RadialGradient(colors: colors.isEmpty ? [.gray] : colors, center: .center, startRadius: 0, endRadius: 260)
        }
    }
}

/// A spec rendered at a fixed widget size with rounded corners — the preview used by
/// the host app and the CLI. The real widget uses `containerBackground` instead.
public struct SpecPreview: View {
    let spec: WidgetSpec
    let family: WidgetFamilyKind
    let context: DataContext
    let showsBackground: Bool

    /// `showsBackground` false draws the content on a translucent material, like macOS's
    /// tinted desktop widgets, which drop the widget's own background.
    public init(spec: WidgetSpec, family: WidgetFamilyKind, context: DataContext, showsBackground: Bool = true) {
        self.spec = spec
        self.family = family
        self.context = context
        self.showsBackground = showsBackground
    }

    public var body: some View {
        Group {
            if let layout = spec.layout(for: family) {
                SpecContentView(layout: layout, context: context).padding(16)
            } else {
                Text("No layout for \(family.displayName)").foregroundStyle(.secondary)
            }
        }
        .frame(width: family.previewSize.width, height: family.previewSize.height)
        .background {
            if showsBackground {
                SpecBackgroundView(spec.background, context: context)
            } else {
                Rectangle().fill(.ultraThinMaterial)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

extension EnvironmentValues {
    /// True while `PNGRenderer` rasterizes a spec. `ImageRenderer` can't draw AppKit-backed
    /// controls such as `Link` (it paints a yellow placeholder), so nodes draw plain content instead.
    @Entry var isRasterizing = false
}

struct NodeView: View {
    let id: String
    let nodes: [String: Node]
    let engine: TemplateEngine
    let depth: Int
    @Environment(\.isRasterizing) private var isRasterizing
    @Environment(\.specActionButton) private var actionButton
    @Environment(\.specLinkButton) private var linkButton
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        // Depth guard stops cycles in generated specs from recursing forever.
        if depth < 32, let node = nodes[id] {
            if node.kind == .spacer {
                // A Spacer wrapped in modifiers stops acting like one: an HStack then splits its
                // width evenly between the spacer and its siblings, squeezing and wrapping text.
                let spacer = Spacer(minLength: node.spacing.map { CGFloat($0) } ?? 0)
                if node.width != nil || node.height != nil {
                    spacer.frame(width: node.width.map { CGFloat($0) }, height: node.height.map { CGFloat($0) })
                } else {
                    spacer
                }
            } else if engine.isTrue(node.when) {
                styled(node, content(node))
            }
        } else {
            EmptyView()
        }
    }

    private func child(_ id: String) -> NodeView {
        NodeView(id: id, nodes: nodes, engine: engine, depth: depth + 1)
    }

    @ViewBuilder
    private func linkLabel(_ node: Node) -> some View {
        if node.children.isEmpty { Text(engine.render(node.text)) } else { children(node) }
    }

    private func children(_ node: Node) -> some View {
        ForEach(Array(node.children.enumerated()), id: \.offset) { _, cid in child(cid) }
    }

    /// Resolves a color template, preferring the dark twin when the widget renders in dark mode.
    private func color(_ template: String?, _ dark: String? = nil) -> Color? {
        ColorParser.color(engine.render(colorScheme == .dark ? dark ?? template : template))
    }

    @ViewBuilder
    private func content(_ node: Node) -> some View {
        let spacing = node.spacing.map { CGFloat($0) }
        switch node.kind {
        case .vstack:
            VStack(alignment: node.alignment?.horizontal ?? .leading, spacing: spacing) { children(node) }
        case .hstack:
            HStack(alignment: .center, spacing: spacing) { children(node) }
        case .zstack:
            ZStack(alignment: node.alignment?.zAlignment ?? .center) { children(node) }
        case .spacer:
            Spacer(minLength: spacing ?? 0)
        case .divider:
            Divider()
        case .list:
            let items = engine.items(node.each)
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                let engine = self.engine.rebinding(item: item, index: index)
                ForEach(node.children, id: \.self) { cid in
                    NodeView(id: cid, nodes: nodes, engine: engine, depth: depth + 1)
                }
            }
        case .text:
            Text(engine.render(node.text))
                .multilineTextAlignment(node.alignment?.text ?? .leading)
                // Truncate (…) at full size when a line limit is set, so rows of text keep one
                // size; otherwise allow shrinking. `minScale` overrides either way.
                .minimumScaleFactor(node.minScale ?? (node.lineLimit == nil ? 0.6 : 1))
        case .symbol:
            Image(systemName: engine.render(node.symbol).isEmpty ? "questionmark.square.dashed" : engine.render(node.symbol))
                .symbolRenderingMode(.monochrome)
        case .image:
            if let url = Optional(engine.render(node.url)), let data = engine.context.images[url], let img = NSImage(data: data) {
                // Fill the proposed frame and crop the overflow (a bare .fill image spills past it).
                Color.clear
                    .overlay { Image(nsImage: img).resizable().scaledToFill() }
                    .clipped()
            } else {
                Image(systemName: "photo").foregroundStyle(.secondary)
            }
        case .gauge:
            let lo = node.minValue ?? 0
            let hi = max(node.maxValue ?? 100, lo + 0.0001)
            let v = min(max(engine.number(node.value) ?? lo, lo), hi)
            RingGauge(fraction: (v - lo) / (hi - lo), value: v, label: engine.render(node.text), tint: color(node.color, node.colorDark) ?? .accentColor)
        case .progress:
            let lo = node.minValue ?? 0
            let hi = max(node.maxValue ?? 1, lo + 0.0001)
            let v = min(max(engine.number(node.value) ?? lo, lo), hi)
            BarGauge(fraction: (v - lo) / (hi - lo), tint: color(node.color, node.colorDark) ?? .accentColor)
        case .chart:
            ChartNode(values: engine.series(node.series), style: node.chartStyle ?? .line, tint: color(node.color, node.colorDark) ?? .accentColor,
                      minValue: node.minValue, maxValue: node.maxValue)
        case .shape:
            let radius = CGFloat(node.cornerRadius ?? 8)
            switch node.shape ?? .rectangle {
            case .rectangle: filled(Rectangle(), node)
            case .roundedRectangle: filled(RoundedRectangle(cornerRadius: radius, style: .continuous), node)
            case .circle: filled(Circle(), node)
            case .capsule: filled(Capsule(), node)
            case .ellipse: filled(Ellipse(), node)
            }
        case .path:
            if let shape = SVGShape(d: engine.render(node.d), viewBox: node.viewBox, evenOdd: node.fillRule == .evenodd) {
                filled(shape, node, evenOdd: shape.evenOdd).aspectRatio(shape.aspectRatio, contentMode: .fit)
            } else {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary)
            }
        case .date:
            DateNode(node: node, engine: engine)
        case .button:
            if !isRasterizing, let action = node.action, let actionButton {
                actionButton.make(action, AnyView(linkLabel(node).contentShape(Rectangle())))
            } else {
                linkLabel(node)
            }
        case .link:
            if !isRasterizing, let url = URL(string: engine.render(node.url)) {
                if let linkButton, ["http", "https"].contains(url.scheme?.lowercased()) {
                    // In a widget, a Link hands its URL to the WidgetForge app, which comes to the
                    // front before passing it to the browser. The host's button opens the browser
                    // directly. (Not OpenURLIntent: chronod refuses it, as no metadata lists it.)
                    linkButton.make(url, AnyView(linkLabel(node).contentShape(Rectangle())))
                } else {
                    Link(destination: url) { linkLabel(node) }
                }
            } else {
                linkLabel(node)
            }
        }
    }

    /// A shape filled with the node's gradient or color, and outlined with its stroke.
    /// With only a stroke set, the shape is drawn as an outline.
    @ViewBuilder
    private func filled(_ shape: some Shape, _ node: Node, evenOdd: Bool = false) -> some View {
        let stroke = color(node.stroke, node.strokeDark)
        let fill = gradient(node) ?? color(node.color, node.colorDark).map(AnyShapeStyle.init)
        let lineWidth = CGFloat(node.lineWidth ?? 1)
        let rule = FillStyle(eoFill: evenOdd)
        if let stroke, fill == nil {
            shape.stroke(stroke, lineWidth: lineWidth)
        } else if let stroke {
            shape.fill(fill ?? AnyShapeStyle(.primary), style: rule).overlay(shape.stroke(stroke, lineWidth: lineWidth))
        } else {
            shape.fill(fill ?? AnyShapeStyle(.primary), style: rule)
        }
    }

    private func gradient(_ node: Node) -> AnyShapeStyle? {
        let templates = colorScheme == .dark ? (node.gradientDark ?? node.gradient) : node.gradient
        let colors = (templates ?? []).compactMap { color($0) }
        guard colors.count >= 2 else { return colors.first.map(AnyShapeStyle.init) }
        let radians = (node.gradientAngle ?? 90) * .pi / 180
        let dx = cos(radians) / 2, dy = sin(radians) / 2
        return AnyShapeStyle(LinearGradient(colors: colors,
                                            startPoint: UnitPoint(x: 0.5 - dx, y: 0.5 - dy),
                                            endPoint: UnitPoint(x: 0.5 + dx, y: 0.5 + dy)))
    }

    @ViewBuilder
    private func styled(_ node: Node, _ view: some View) -> some View {
        let isShape = node.kind == .shape || node.kind == .path
        let radius = CGFloat(node.cornerRadius ?? 0)
        let outline = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let sized = view
            .font(font(node))
            .foregroundStyle(color(node.color, node.colorDark) ?? .primary)
            .lineLimit(node.lineLimit)
            .padding(CGFloat(node.padding ?? 0))
            // A fixed size larger than the content places it by `alignment` (centered when unset).
            .frame(width: node.width.map { CGFloat($0) }, height: node.height.map { CGFloat($0) },
                   alignment: node.alignment?.frame ?? .center)
            .frame(
                maxWidth: node.fillWidth ? .infinity : nil,
                maxHeight: node.fillHeight ? .infinity : nil,
                alignment: node.alignment?.frame ?? .leading
            )
        // Shapes use color/gradient/stroke as their own fill and outline; other nodes get them as background and border.
        let background = isShape ? nil : (gradient(node) ?? color(node.backgroundColor, node.backgroundColorDark).map(AnyShapeStyle.init))
        let border = isShape ? nil : color(node.stroke, node.strokeDark)
        Group {
            if let background {
                sized.background(background, in: outline)
            } else if radius > 0, !isShape {
                sized.clipShape(outline)
            } else {
                sized
            }
        }
        .overlay {
            if let border { outline.strokeBorder(border, lineWidth: CGFloat(node.lineWidth ?? 1)) }
        }
        .opacity(node.opacity ?? 1)
        .rotationEffect(.degrees(node.rotation ?? 0))
        .offset(x: CGFloat(node.offsetX ?? 0), y: CGFloat(node.offsetY ?? 0))
    }

    private func font(_ node: Node) -> Font? {
        let design = node.design?.swiftUI ?? .default
        var f: Font
        if let size = node.fontSize {
            f = .system(size: CGFloat(size), design: design)
        } else if let style = node.font {
            f = .system(style.textStyle, design: design)
        } else if node.design != nil {
            f = .system(.body, design: design)
        } else if node.weight != nil {
            f = .body
        } else {
            return nil
        }
        if let w = node.weight { f = f.weight(w.swiftUI) }
        return f
    }
}

/// Drawn with shapes rather than `Gauge`/`ProgressView`, which are AppKit-backed
/// controls that `ImageRenderer` can't rasterize.
private struct RingGauge: View {
    let fraction: Double
    let value: Double
    let label: String
    let tint: Color

    var body: some View {
        ZStack {
            Circle().stroke(tint.opacity(0.2), lineWidth: 6)
            Circle().trim(from: 0, to: fraction)
                .stroke(tint, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                .rotationEffect(.degrees(-90))
            VStack(spacing: 0) {
                Text(value.formatted(.number.precision(.fractionLength(0)))).font(.system(.title3, design: .rounded).weight(.semibold))
                if !label.isEmpty { Text(label).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
            }
            .minimumScaleFactor(0.5)
            .padding(8)
        }
        .aspectRatio(1, contentMode: .fit)
        .frame(minWidth: 44, minHeight: 44)
    }
}

private struct BarGauge: View {
    let fraction: Double
    let tint: Color

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(tint.opacity(0.2))
                Capsule().fill(tint).frame(width: max(geo.size.height, geo.size.width * fraction))
            }
        }
        .frame(height: 6)
    }
}

/// An SVG path scaled into its frame, preserving the viewBox's aspect ratio.
struct SVGShape: Shape {
    let source: Path
    let box: CGRect
    let evenOdd: Bool

    init?(d: String, viewBox: String?, evenOdd: Bool) {
        guard let cgPath = try? SVGPath.parse(d) else { return nil }
        let bounds = cgPath.boundingBoxOfPath
        guard let box = SVGPath.viewBox(viewBox) ?? (bounds.width > 0 && bounds.height > 0 ? bounds : nil) else { return nil }
        self.source = Path(cgPath)
        self.box = box
        self.evenOdd = evenOdd
    }

    var aspectRatio: CGFloat { box.width / box.height }

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width / box.width, rect.height / box.height)
        let dx = rect.minX + (rect.width - box.width * scale) / 2 - box.minX * scale
        let dy = rect.minY + (rect.height - box.height * scale) / 2 - box.minY * scale
        return source.applying(CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: dx, ty: dy))
    }
}

private struct ChartNode: View {
    let values: [Double]
    let style: Node.ChartStyle
    let tint: Color
    var minValue: Double?
    var maxValue: Double?

    var body: some View {
        let points = Array(values.enumerated())
        let lo = minValue ?? values.min() ?? 0
        let hi = maxValue ?? values.max() ?? 1
        Chart(points, id: \.offset) { p in
            switch style {
            case .line:
                LineMark(x: .value("i", p.offset), y: .value("v", p.element))
                    .interpolationMethod(.catmullRom)
            case .area:
                AreaMark(x: .value("i", p.offset), yStart: .value("min", lo), yEnd: .value("v", p.element))
                    .foregroundStyle(LinearGradient(colors: [tint.opacity(0.5), tint.opacity(0.05)], startPoint: .top, endPoint: .bottom))
                LineMark(x: .value("i", p.offset), y: .value("v", p.element))
                    .interpolationMethod(.catmullRom)
            case .bar:
                BarMark(x: .value("i", p.offset), y: .value("v", p.element))
            }
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartYScale(domain: style == .bar ? min(0, lo)...max(hi, 0.0001) : lo...max(hi, lo + 0.0001))
        .foregroundStyle(tint)
    }
}

private struct DateNode: View {
    let node: Node
    let engine: TemplateEngine

    var body: some View {
        let raw = engine.rawValue(node.text ?? "now") ?? .string("now")
        let date = DateParser.date(from: raw) ?? Date()
        switch node.dateStyle ?? .time {
        case .time: Text(date, style: .time)
        case .date: Text(date, style: .date)
        case .relative: Text(date, style: .relative)
        case .timer:
            // A countdown stops at 0:00 instead of counting up past its end until the next refresh.
            let now = Date()
            if date > now { Text(timerInterval: now...date, countsDown: true) } else { Text(date, style: .timer) }
        case .offset: Text(date, style: .offset)
        }
    }
}

extension Node.Alignment {
    var horizontal: HorizontalAlignment {
        switch self { case .leading: .leading; case .center: .center; case .trailing: .trailing }
    }
    var text: TextAlignment {
        switch self { case .leading: .leading; case .center: .center; case .trailing: .trailing }
    }
    var frame: SwiftUI.Alignment {
        switch self { case .leading: .leading; case .center: .center; case .trailing: .trailing }
    }
    var zAlignment: SwiftUI.Alignment { frame }
}

extension Node.Font {
    var textStyle: Font.TextStyle {
        switch self {
        case .largeTitle: .largeTitle
        case .title: .title
        case .title2: .title2
        case .title3: .title3
        case .headline: .headline
        case .subheadline: .subheadline
        case .body: .body
        case .callout: .callout
        case .footnote: .footnote
        case .caption: .caption
        case .caption2: .caption2
        }
    }
}

extension Node.Weight {
    var swiftUI: Font.Weight {
        switch self {
        case .regular: .regular
        case .ultraLight: .ultraLight
        case .thin: .thin
        case .light: .light
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        case .heavy: .heavy
        case .black: .black
        }
    }
}

extension Node.Design {
    var swiftUI: Font.Design {
        switch self {
        case .default: .default
        case .rounded: .rounded
        case .monospaced: .monospaced
        case .serif: .serif
        }
    }
}
