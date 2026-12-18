import Foundation

/// JSON schema for `WidgetSpec`, used as the `spec` argument of the MCP tools.
///
/// Nodes are a flat list that reference children by id, so the schema has no recursion
/// and no `$ref`s (some MCP clients don't resolve them). Only the essential fields are
/// required; `WidgetSpec`'s lenient decoder fills in the rest and also accepts the
/// sentinel "unset" values ("", "none", -1, 0).
public enum SpecSchema {
    public static var json: [String: Any] {
        // Force-try is safe: the literal below is checked by the test suite.
        try! JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
    }

    static func enumList<E: CaseIterable & RawRepresentable>(_: E.Type) -> String
        where E.RawValue == String {
        "[" + E.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ",") + "]"
    }

    static let node = """
    {
      "type": "object",
      "additionalProperties": false,
      "required": ["id", "kind"],
      "properties": {
        "id": {"type": "string"},
        "kind": {"type": "string", "enum": \(enumList(Node.Kind.self))},
        "children": {"type": "array", "items": {"type": "string"}, "description": "Child node ids (stacks, list, link and button)."},
        "each": {"type": "string", "description": "list only: binding resolving to an array of objects or strings; children render once per item with `item` and `index` (0-based) bound."},
        "when": {"type": "string", "description": "Condition template on any node; the node hides when it resolves to false, 0, an empty string or an empty array."},
        "text": {"type": "string", "description": "Text template; label for gauge/progress; date source for date nodes."},
        "symbol": {"type": "string", "description": "SF Symbol name (template) for symbol nodes."},
        "url": {"type": "string", "description": "Image URL for image nodes, destination for link nodes."},
        "value": {"type": "string", "description": "Numeric template for gauge/progress, e.g. '{{battery.level}}'."},
        "minValue": {"type": "number", "description": "Gauge/progress lower bound."},
        "maxValue": {"type": "number", "description": "Gauge/progress upper bound."},
        "series": {"type": "string", "description": "Binding resolving to a number array for chart nodes, e.g. '{{btc.prices.*.1}}'."},
        "chartStyle": {"type": "string", "enum": \(enumList(Node.ChartStyle.self))},
        "dateStyle": {"type": "string", "enum": \(enumList(Node.DateStyle.self))},
        "font": {"type": "string", "enum": \(enumList(Node.Font.self))},
        "fontSize": {"type": "number", "description": "Explicit point size; overrides 'font'."},
        "weight": {"type": "string", "enum": \(enumList(Node.Weight.self))},
        "design": {"type": "string", "enum": \(enumList(Node.Design.self))},
        "color": {"type": "string", "description": "Foreground: hex or semantic name (primary, secondary, green, …); may be a template."},
        "colorDark": {"type": "string", "description": "Dark-appearance foreground; used when the widget renders in dark mode, else `color`."},
        "backgroundColor": {"type": "string", "description": "Fill behind this node (hex/semantic)."},
        "backgroundColorDark": {"type": "string", "description": "Dark-appearance background fill; used when the widget renders in dark mode, else `backgroundColor`."},
        "alignment": {"type": "string", "enum": \(enumList(Node.Alignment.self))},
        "spacing": {"type": "number", "description": "Stack spacing in points."},
        "padding": {"type": "number", "description": "Padding in points."},
        "cornerRadius": {"type": "number", "description": "Corner radius for backgroundColor."},
        "lineLimit": {"type": "integer", "description": "Max text lines. Text that doesn't fit is truncated with … at full size."},
        "minScale": {"type": "number", "description": "0…1: let text shrink to this fraction of its size to fit before truncating (e.g. 0.6 for a big number). Default: none with lineLimit, 0.6 without."},
        "fillWidth": {"type": "boolean", "description": "Expand to the available width."},
        "fillHeight": {"type": "boolean", "description": "Expand to the available height."},
        "shape": {"type": "string", "enum": \(enumList(Node.ShapeKind.self)), "description": "Shape for shape nodes (roundedRectangle uses cornerRadius)."},
        "d": {"type": "string", "description": "SVG path data for path nodes, e.g. 'M2 2h20v20H2z'. Any icon or logo drawn natively."},
        "viewBox": {"type": "string", "description": "Path coordinate space 'minX minY width height' (copy the SVG's viewBox). Default: the path bounds."},
        "fillRule": {"type": "string", "enum": \(enumList(Node.FillRule.self)), "description": "Path fill rule; evenodd cuts holes."},
        "stroke": {"type": "string", "description": "Outline color: shape/path outline, or a border around any other node (follows cornerRadius)."},
        "strokeDark": {"type": "string", "description": "Dark-appearance outline/border color; used when the widget renders in dark mode, else `stroke`."},
        "lineWidth": {"type": "number", "description": "Stroke width in points (default 1)."},
        "gradient": {"type": "array", "items": {"type": "string"}, "description": "Gradient colors: fill of shape/path, background of other nodes."},
        "gradientDark": {"type": "array", "items": {"type": "string"}, "description": "Dark-appearance gradient colors; used when the widget renders in dark mode, else `gradient`."},
        "gradientAngle": {"type": "number", "description": "Gradient direction in degrees: 0 left→right, 90 top→bottom (default)."},
        "width": {"type": "number", "description": "Fixed width in points."},
        "height": {"type": "number", "description": "Fixed height in points."},
        "opacity": {"type": "number", "description": "0…1."},
        "rotation": {"type": "number", "description": "Rotation in degrees, clockwise."},
        "offsetX": {"type": "number", "description": "Shift right in points (negative: left)."},
        "offsetY": {"type": "number", "description": "Shift down in points (negative: up)."},
        "action": {
          "type": "object",
          "additionalProperties": false,
          "required": ["type"],
          "description": "button nodes only: what a click does.",
          "properties": {
            "type": {"type": "string", "enum": \(enumList(NodeAction.Kind.self)), "description": "refresh: refetch data now. toggle: flip a boolean. increment/decrement: add/subtract `step`. set: store `value`. cycle: next of `options`. reset: back to the initial value (all state without `key`)."},
            "key": {"type": "string", "description": "State key the action changes, read as {{state.<key>}}."},
            "value": {"description": "Value for set (string, number or boolean)."},
            "step": {"type": "number", "description": "increment/decrement amount (default 1)."},
            "options": {"type": "array", "description": "cycle: the values to step through."},
            "minValue": {"type": "number", "description": "increment/decrement lower bound."},
            "maxValue": {"type": "number", "description": "increment/decrement upper bound."}
          }
        }
      }
    }
    """

    public static let text = """
    {
      "type": "object",
      "additionalProperties": false,
      "required": ["name"],
      "properties": {
        "name": {"type": "string", "description": "Short widget name shown in the widget picker (max ~24 chars)."},
        "summary": {"type": "string", "description": "One sentence describing what the widget shows."},
        "refreshMinutes": {"type": "integer", "description": "How often to refetch data. 15 minimum; use 60+ for slow-changing data."},
        "liveSeconds": {"type": "integer", "description": "Optional, 1–60. Re-runs the command sources this often while the WidgetForge app is open and pushes each result to the desktop widget. For live system stats (RAM, CPU). Omit otherwise."},
        "script": {"type": "string", "description": "Optional JavaScript with JSX defining render({ data, family, size, now }). It returns elements named after node kinds, with the same props, and replaces the layouts for `families`. Use it when the widget needs logic: computed values, conditions, loops, lists, reusable components."},
        "state": {"type": "object", "description": "Initial values of the widget's state, which button actions change. Read it with {{state.<key>}} or data.state in a script. Keys: letters/digits/underscore.", "additionalProperties": true},
        "families": {"type": "array", "items": {"type": "string", "enum": \(enumList(WidgetFamilyKind.self))}, "description": "Sizes the script renders. Default: small and medium."},
        "parameters": {
          "type": "array",
          "description": "Settings each variant of the widget sets (a city, a ticker), so one design can be placed several times. Read as {{param.<id>}} in layouts and URL sources, data.param in scripts, $WF_PARAM_<ID> in commands. Variants are saved with save_variant.",
          "items": {
            "type": "object",
            "additionalProperties": false,
            "required": ["id", "type"],
            "properties": {
              "id": {"type": "string", "description": "Letters/digits/underscore, e.g. 'city'."},
              "title": {"type": "string", "description": "Label in the app's variant form, e.g. 'City'."},
              "type": {"type": "string", "enum": \(enumList(WidgetParameter.Kind.self))},
              "default": {"description": "Value the widget itself uses (string, number or boolean)."},
              "options": {"type": "array", "items": {"type": "string"}, "description": "choice only: the values offered."},
              "placeholder": {"type": "string", "description": "Hint in an empty text field."}
            }
          }
        },
        "background": {
          "type": "object",
          "additionalProperties": false,
          "description": "Optional; fills the whole widget edge to edge. Default: system (adapts to light/dark mode).",
          "properties": {
            "style": {"type": "string", "enum": ["system", "solid", "linear", "radial", "image"], "description": "system: the standard widget background. solid: colors[0]. linear: gradient top-left→bottom-right. radial: gradient from the center. image: a picture at `url`, scaled to cover the widget and cropped."},
            "colors": {"type": "array", "items": {"type": "string"}, "description": "Hex or semantic colors. solid uses the first; gradients use all (2+). For image, the first is shown until the image loads. Empty for system."},
            "colorsDark": {"type": "array", "items": {"type": "string"}, "description": "Colors for dark appearance; used when the widget renders in dark mode. Empty: `colors` applies to both appearances."},
            "url": {"type": "string", "description": "image style only: HTTPS URL of a PNG, JPEG, WebP or SVG (max 2 MB; may contain bindings)."},
            "dim": {"type": "number", "description": "image style only: 0…1 black overlay that keeps white text legible over busy images (0.2–0.4 is typical)."}
          }
        },
        "dataSources": {
          "type": "array",
          "items": {
            "type": "object",
            "additionalProperties": false,
            "required": ["id"],
            "properties": {
              "id": {"type": "string", "description": "Identifier used in bindings, e.g. 'weather' for {{weather.current.temp}}. Letters/digits/underscore."},
              "url": {"type": "string", "description": "HTTPS URL of a JSON API. Prefer keyless APIs; when the API needs a key, write {{secret:NAME}} where it goes (see list_secrets), never the key itself. Give exactly one of url, command or script."},
              "command": {"type": "string", "description": "Shell command run by the WidgetForge app on this Mac (zsh login shell); its stdout, ideally JSON, is the data. Only when the user asks for local data. The user must approve each new command in the app before it runs."},
              "script": {"type": "string", "description": "JavaScript defining `function load({ now })` that returns JSON. Bridges: fetch(url) (synchronous HTTPS GET), store.get(key)/store.set(key, value) (persistent, shared with the widget extension), notify(title, body) (posts a macOS notification; the same message replaces itself), now (epoch ms). No approval needed; runs everywhere the resolver runs. Give exactly one of url, command or script."},
              "method": {"type": "string", "enum": ["GET", "POST"]},
              "headers": {
                "type": "array",
                "items": {
                  "type": "object",
                  "additionalProperties": false,
                  "required": ["name", "value"],
                  "properties": {"name": {"type": "string"}, "value": {"type": "string", "description": "API keys only as {{secret:NAME}}, e.g. 'Bearer {{secret:MY_KEY}}'."}}
                }
              },
              "body": {"type": "string", "description": "Request body for POST."}
            }
          }
        },
        "layouts": {
          "type": "array",
          "description": "One layout per supported size. Always include small and medium; add large/extraLarge when the content benefits.",
          "items": {
            "type": "object",
            "additionalProperties": false,
            "required": ["family", "root", "nodes"],
            "properties": {
              "family": {"type": "string", "enum": \(enumList(WidgetFamilyKind.self))},
              "root": {"type": "string", "description": "id of the root node."},
              "nodes": {"type": "array", "items": \(node)}
            }
          }
        }
      }
    }
    """
}
