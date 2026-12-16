import AppKit
import SwiftUI

/// Finds layouts whose content is bigger than the space it gets.
///
/// SwiftUI never fails on overflow: it quietly compresses views to fit, shrinking text or
/// squeezing the first rows of a stack, so an overfull layout still renders but looks wrong.
/// This measures each layout's natural (ideal) size at its real width and reports the gaps.
///
/// Two checks:
/// - The root content must fit the widget's content area (the size minus the outer padding).
/// - A container with a fixed `height` must fit its content.
///
/// Fixed-size decoration in a `zstack` (shapes, paths, images, or stacks of only those) is left
/// out of the measurement: backgrounds and illustrations are often deliberately larger than the
/// content area to bleed to the edges. Fixed-size content (charts, text…) still counts.
///
/// Charts without a fixed height stretch or shrink to the space left, so they're measured at
/// `flexibleChartHeight` rather than their (large) ideal height.
public enum LayoutCheck {
    /// Outer padding the widget adds on each side.
    static let padding: CGFloat = 16
    /// Measurement noise (fractional text heights) is not overflow.
    static let tolerance: CGFloat = 1
    /// Height a chart without a fixed height counts for: the least that still reads as a chart.
    static let flexibleChartHeight: Double = 24
    /// Kinds that can be decoration behind a `zstack`'s content.
    static let decorationKinds: Set<Node.Kind> = [.shape, .path, .image]

    @MainActor
    public static func overflows(in spec: WidgetSpec, context: DataContext) -> [String] {
        spec.supportedFamilies.flatMap { family -> [String] in
            guard let layout = spec.layout(for: family), layout.family == family else { return [] }
            let size = family.previewSize
            let available = CGSize(width: size.width - 2 * padding, height: size.height - 2 * padding)
            return overflows(in: layout, available: available, context: context)
        }
    }

    @MainActor
    static func overflows(in layout: Layout, available: CGSize, context: DataContext) -> [String] {
        let nodes = measurementNodes(layout.nodes)
        let byID = Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var problems: [String] = []
        let name = layout.family.rawValue

        if let root = byID[layout.root], root.height == nil {
            let need = idealSize(of: root.id, nodes: nodes, width: available.width, context: context)
            if need.height > available.height + tolerance {
                problems.append("\(name): the content needs \(pt(need.height)) of height but only \(pt(available.height)) fits, so SwiftUI squeezes it (shrinking text or the first rows). Use smaller fonts or spacing, or show fewer rows.")
            }
            if need.width > available.width + tolerance {
                problems.append("\(name): the content needs \(pt(need.width)) of width but only \(pt(available.width)) fits. Reduce fixed widths or font sizes.")
            }
        }

        // Containers with a fixed height must hold their content.
        for node in nodes where [.vstack, .hstack, .zstack].contains(node.kind) {
            guard let height = node.height.map({ CGFloat($0) }) else { continue }
            var inner = node
            inner.height = nil
            inner.width = nil
            let width = node.width.map { CGFloat($0) } ?? available.width
            let all = nodes.map { $0.id == node.id ? inner : $0 }
            let need = idealSize(of: node.id, nodes: all, width: width, context: context)
            if need.height > height + tolerance {
                problems.append("\(name): a \(node.kind.rawValue) with height \(pt(height)) needs \(pt(need.height)) for its content, so SwiftUI squeezes it. Use smaller fonts or spacing, or fewer items.")
            }
        }
        return problems
    }

    /// The layout's nodes as measured: fixed-size decoration removed from `zstack`s (it may
    /// bleed), and height-less charts given their minimum height (they flex at render time).
    static func measurementNodes(_ nodes: [Node]) -> [Node] {
        let byID = Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return nodes.map { node in
            var out = node
            if node.kind == .chart, node.height == nil {
                out.height = flexibleChartHeight
            }
            if node.kind == .zstack {
                out.children = node.children.filter { id in
                    guard let child = byID[id], child.width != nil || child.height != nil else { return true }
                    return !isDecoration(id, byID: byID)
                }
            }
            return out
        }
    }

    /// True when the subtree at `id` draws only shapes, paths and images: an illustration
    /// (possibly built from stacks), not content that has to fit.
    static func isDecoration(_ id: String, byID: [String: Node], depth: Int = 0) -> Bool {
        guard depth < 32, let node = byID[id] else { return false }
        if decorationKinds.contains(node.kind) { return true }
        guard [.vstack, .hstack, .zstack].contains(node.kind), !node.children.isEmpty else { return false }
        return node.children.allSatisfy { isDecoration($0, byID: byID, depth: depth + 1) }
    }

    /// Natural size of the subtree at `id` when given `width`, with height left to its content.
    @MainActor
    static func idealSize(of id: String, nodes: [Node], width: CGFloat, context: DataContext) -> CGSize {
        // NodeView, not SpecContentView: its full-size frame would hide content wider than the widget.
        let byID = Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let view = NodeView(id: id, nodes: byID, engine: TemplateEngine(context: context), depth: 0)
            .fixedSize(horizontal: false, vertical: true)
            .environment(\.isRasterizing, true)
        return NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: width, height: 10_000))
    }

    private static func pt(_ v: CGFloat) -> String { "\(Int(v.rounded())) pt" }
}
