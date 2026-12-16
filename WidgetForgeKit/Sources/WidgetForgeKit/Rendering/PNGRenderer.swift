import AppKit
import SwiftUI

/// Rasterizes a spec to PNG, for the CLI and the MCP `preview_widget` tool.
public enum PNGRenderer {
    @MainActor
    public static func render(spec: WidgetSpec, family: WidgetFamilyKind, context: DataContext, scale: CGFloat = 2,
                              colorScheme: ColorScheme = .light) -> Data? {
        let view = SpecPreview(spec: spec, family: family, context: context)
            .environment(\.colorScheme, colorScheme)
            .padding(12)
            .background(Color(white: 0.85))
            .environment(\.isRasterizing, true)
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        guard let cg = renderer.cgImage else { return nil }
        return NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
    }
}
