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
/// Fixed-size children of a `zstack` are left out of the measurement: they are backgrounds and
/// illustrations, often deliberately larger than the content area to bleed to the edges.
public enum LayoutCheck {
    /// Outer padding the widget adds on each side.
    static let padding: CGFloat = 16
    /// Measurement noise (fractional text heights) is not overflow.
    static let tolerance: CGFloat = 1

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

    /// The layout's nodes with fixed-size `zstack` children removed (decoration that may bleed).
    static func measurementNodes(_ nodes: [Node]) -> [Node] {
        let byID = Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return nodes.map { node in
            guard node.kind == .zstack else { return node }
            var out = node
            out.children = node.children.filter { id in
                guard let child = byID[id] else { return true }
                return child.width == nil && child.height == nil
            }
            return out
        }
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
