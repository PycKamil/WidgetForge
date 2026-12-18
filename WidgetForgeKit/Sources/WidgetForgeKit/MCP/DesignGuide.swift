import Foundation

/// How to design a WidgetSpec.
public enum DesignGuide {
    /// Sent as the MCP `initialize` instructions. Kept short on purpose: clients truncate
    /// long instructions (Claude Code cut the full guide off mid-sentence), so this only
    /// orients the model and points it at `get_design_guide` for everything else.
    public static let instructions = """
    WidgetForge turns a WidgetSpec (JSON) into a native macOS desktop widget, drawn by a fixed \
    SwiftUI renderer from building blocks only (no HTML or custom views).

    Before creating or changing your first widget in a conversation, call `get_design_guide`: it \
    holds the node kinds, backgrounds (colors, gradients or an image), data bindings and filters, \
    JavaScript scripts, and design rules, none of which are repeated here.

    Workflow: `sample_data_source` (when unsure of an API's shape) → `create_widget` → fix any \
    reported problems with `update_widget` until every binding resolves → `preview_widget` to check \
    the rendering and polish. To change a widget: `list_widgets` / `get_widget`, then \
    `update_widget` with the full spec, keeping everything the user didn't ask to change.
    """

    /// The full guide, returned by the `get_design_guide` tool.
    public static let text = """
    WidgetForge turns a WidgetSpec (JSON) into a native macOS desktop widget. A fixed SwiftUI \
    renderer inside a WidgetKit extension draws the spec, so you can only use the building blocks \
    below: no HTML or custom views. Layouts are either JSON node lists or produced by a JavaScript \
    `script` (see Scripts). The spec's JSON schema is the `spec` parameter of `create_widget`.

    ## Workflow
    1. If the widget needs live data and you're unsure of an API's response shape, call \
    `sample_data_source` with the URL to see a real response.
    2. Call `create_widget` with the spec and the user's request. It saves the widget, fetches its \
    data, and reports any bindings that didn't resolve (with samples of the real responses) and any \
    size whose content doesn't fit.
    3. If problems are reported, fix the spec and call `update_widget` with the same id. Repeat \
    until it reports that all bindings resolve and nothing overflows.
    4. Call `preview_widget` to look at the rendered widget and polish the design. With the system \
    background or semantic colors, also check it with `appearance: "dark"`.
    5. To change an existing widget, call `list_widgets` / `get_widget`, then `update_widget` with \
    the full updated spec. Keep everything the user didn't ask to change.
    The user adds the widget from the desktop: right-click → Edit Widgets → WidgetForge, then \
    right-click the widget → Edit "WidgetForge" to pick it.

    ## Layout model
    Each entry in `layouts` targets one size: small (~170×170 pt), medium (~364×170), \
    large (~364×382), extraLarge (~760×382). The widget already has ~16 pt of outer padding. \
    Nodes are a flat list; containers list their children by id, and `root` names the top node. \
    Always provide small and medium. Give each size a layout designed for that size rather than \
    scaling one design: small shows one key fact, medium adds context or a chart, large shows lists \
    or detail.

    Node kinds:
    - vstack / hstack / zstack: containers. `spacing` sets the gap, `alignment` aligns children \
    (vstack: horizontal alignment; zstack: overlay alignment).
    - spacer: flexible space; divider: a hairline.
    - list: repeats its children once per item of an array. `each` is a binding resolving to an \
    array of objects or strings; inside the children `{{item.field}}` is the current item, \
    `{{item}}` a scalar item, and `{{index}}` the position, 0-based. Items keep binding into \
    other sources. At most 100 items render. Use for news lists, watchlists, checklists: a vstack \
    of rows, each row an hstack of a text "{{item.title}}" and a date node on "{{item.when}}".
    - when (on any node): a condition template. The node hides when the condition resolves to \
    false, 0, an empty string or an empty array; a missing binding keeps it visible. Use to show \
    a row only while a threshold is crossed or a field exists.
    - text: `text` is a template string.
    - symbol: an SF Symbol name in `symbol` (for example "sun.max.fill", "bitcoinsign.circle.fill", \
    "arrow.up.right"). Size it with font/fontSize and color it with `color`.
    - image: a remote image at `url`: PNG, JPEG, WebP or SVG, at most 2 MB, downloaded ahead of \
    rendering. It scales to fill its frame and is cropped to it, so give it width/height (or \
    fillWidth/fillHeight). It sits inside the outer padding; for an edge-to-edge picture use an \
    image background instead. For a single-color icon, a `path` or SF Symbol is sharper and tintable.
    - gauge: circular gauge for `value` within minValue…maxValue, with `text` as its label.
    - progress: a linear bar for `value` within minValue…maxValue.
    - chart: sparkline for `series` (a binding resolving to an array of numbers, or of \
    [x, y] pairs, where the last element is used), with chartStyle line, area or bar. Give it \
    fillWidth/fillHeight or place it in a stack with room.
    - date: a live-updating date. `text` is "now", or a binding to an ISO-8601 or epoch value. \
    dateStyle time, date, relative ("in 2 hr"), timer (counts up or down, live), or offset. These \
    tick without any refresh, so use them for clocks and countdowns.
    - link: makes its children (or its `text`) clickable and opens `url`.
    - button: makes its children (or its `text`) clickable and runs `action` (see Interactivity).
    - shape: `shape` rectangle, roundedRectangle (uses cornerRadius), circle, capsule or ellipse, \
    filled with `color` or `gradient`, outlined with `stroke`/`lineWidth` (stroke alone draws an \
    outline). Give it width/height or fillWidth/fillHeight. Use it for dots, badges, rings, bars.
    - path: any vector icon or logo, drawn natively. `d` is SVG path data (all commands, e.g. \
    "M12 2 L22 22 H2 Z"); copy `viewBox` from the SVG ("0 0 24 24") so it scales correctly; \
    `fillRule` evenodd cuts holes. Filled with `color`/`gradient`, outlined with `stroke`. Set \
    width/height (it keeps its aspect ratio). For multi-color logos, layer several paths with the \
    same viewBox in a zstack. Prefer an SF Symbol when one fits.

    Styling on any node: font (text styles) or fontSize, weight, design (rounded and monospaced \
    suit numbers), color, backgroundColor with cornerRadius (cards and pills), padding, lineLimit, \
    fillWidth, fillHeight, width/height (fixed size), stroke + lineWidth (a border following \
    cornerRadius), gradient (2+ colors; a background, or a shape's fill) with gradientAngle \
    (0 = left→right, 90 = top→bottom), opacity, rotation (degrees), offsetX/offsetY. A chart \
    also takes minValue/maxValue to fix its vertical range. Colors are hex (#RRGGBB or #RRGGBBAA) or semantic names: primary, \
    secondary, accent, red, orange, yellow, green, mint, teal, cyan, blue, indigo, purple, pink, \
    brown, gray, white, black. With the system background, prefer semantic colors so the widget \
    works in light and dark mode. With a custom background, choose explicit foreground colors with \
    good contrast. Every color field has a dark twin — colorDark, backgroundColorDark, strokeDark, \
    gradientDark — used when the widget renders in dark mode; add one when light and dark need \
    different colors.

    Omit fields you don't use.

    ## Interactivity
    Widgets can have buttons. A `button` node runs its `action` when clicked, right on the desktop, \
    without opening the app. Actions:
    - {"type": "refresh"}: refetch the data now.
    - {"type": "toggle", "key": "done_milk"}: flip a boolean.
    - {"type": "increment", "key": "glasses", "step": 1, "maxValue": 8} and "decrement": change a number, \
    clamped to minValue…maxValue.
    - {"type": "set", "key": "coin", "value": "eth"}: store a value (string, number or boolean).
    - {"type": "cycle", "key": "view", "options": ["day", "week", "month"]}: step through values.
    - {"type": "reset", "key": "glasses"}: back to the initial value (omit `key` to reset everything).
    The values live in the widget's state. Give their initial values in the spec's top-level \
    `state` object ({"glasses": 0, "done_milk": false}) and read them like data: {{state.glasses}}, \
    or `data.state.glasses` in a script. Each widget keeps its own state; it survives refreshes and \
    design updates. Use state to build trackers (water, habits), counters, checklists, and tabs or \
    pages that switch what the widget shows (a script picks the content by `data.state.view`). \
    A button is plain content plus a click target: style its label like any node (a symbol in a \
    tinted circle, a capsule with text), and keep targets at least ~28 pt. For a checklist, give each \
    item a stable key ("done_milk") and show it with the `if` filter: \
    symbol "{{state.done_milk|if:checkmark.circle.fill:circle}}", color "{{state.done_milk|if:green:secondary}}".
    Example (a water tracker):
    "state": {"glasses": 0}, nodes: a text "{{state.glasses}} / 8", a progress with value \
    "{{state.glasses}}" and maxValue 8, and a button whose child is a symbol "plus.circle.fill" with \
    action {"type": "increment", "key": "glasses", "maxValue": 8}.
    Buttons work on the desktop and in the WidgetForge app's preview; `preview_widget` shows \
    their labels only.

    ## Parameters and variants
    When the user may want the same widget for different things (cities, tickers, repos, \
    currencies), don't hard-code them: declare `parameters` and read them as {{param.<id>}}. \
    Each parameter has an `id` (letters, digits, underscores), a `title` shown in the app's form, \
    a `type` (text, number, choice with `options`, toggle) and a `default`:
    "parameters": [{"id": "city", "title": "City", "type": "text", "default": "London"}, \
    {"id": "units", "title": "Units", "type": "choice", "options": ["metric", "imperial"], "default": "metric"}]
    - Layouts and image URLs: {{param.city}}, with filters like any binding.
    - URL sources: {{param.city}} in `url` (the value is URL-encoded for you), `headers` and `body`; \
    no filters there. Example: "https://api.example.com/weather?q={{param.city}}&units={{param.units}}".
    - Scripts: `data.param.city` in render() and in a script source's load({ now, param }).
    - Command sources: $WF_PARAM_CITY (the id in capitals); never put {{param.…}} in a command.
    The widget itself uses the defaults. Each variant (a name plus values, saved with \
    `save_variant` or by the user in the app) appears in the desktop widget picker as \
    "<widget> · <variant>" and keeps its own data and state. When the user asks for the same widget \
    for several cities, make one widget with a parameter and one variant per city, not copies.
    For an API that needs coordinates, take the place as a parameter and look it up in a script \
    source (a geocoding API), or ask for latitude and longitude as number parameters.

    ## Background
    `background` is optional and fills the whole widget edge to edge, behind the padding. Omit it \
    (or use style "system") for the standard widget background, which adapts to light and dark mode; \
    most widgets should. Otherwise set `style`:
    - solid: `colors[0]`.
    - linear: a gradient through `colors` (2+), top-left → bottom-right.
    - radial: a gradient through `colors` (2+), from the center outward.
    - image: a picture at `url` (PNG, JPEG, WebP or SVG, at most 2 MB; may contain bindings), \
    scaled to cover the widget and cropped. `colors[0]` shows until it loads or if it fails. \
    `dim` (0…1) lays black over it so white text stays legible; 0.2–0.4 suits photos. Example: \
    {"style": "image", "url": "https://example.com/bg.svg", "colors": ["#1E293B"], "dim": 0.3}
    `colorsDark` replaces `colors` when the widget renders in dark mode (empty: both appearances \
    share `colors`).
    The background belongs to the spec, not to a script's output, and is the same for every size. \
    For a background on just part of the layout, use backgroundColor/gradient on a node, or a \
    zstack whose first child is a shape or image.

    Desktop widgets aren't always shown in full color: unless the user chose full-color widgets in \
    System Settings, macOS draws them in a tinted, monochrome style (without the background) while \
    other windows are in front. Keep content readable on its own: rely on text weight, size and hierarchy rather \
    than on background contrast or color alone.

    ## Data
    `dataSources` are HTTP requests fetched on every refresh. Prefer well-known, free, public JSON \
    APIs that need no API key and allow anonymous access (for example: Open-Meteo for weather and \
    geocoding, CoinGecko's simple/price and market_chart for crypto, Frankfurter for exchange rates, \
    the Hacker News Firebase API, GitHub's public REST API, wttr.in with ?format=j1, sunrise-sunset.org). \
    Use exact endpoint URLs and response shapes you are confident about. If the request needs a \
    location and the user didn't give one, pick a sensible default city and say so in `summary`.

    APIs that need a key work through secrets the user stores in WidgetForge (Keychain). Call \
    `list_secrets` to see their names, then write `{{secret:NAME}}` where the key goes in the \
    source's `url`, `headers` or `body`, for example header `{"name": "Authorization", "value": \
    "Bearer {{secret:OPENAI_KEY}}"}` or `?appid={{secret:OPENWEATHER_KEY}}`. The value is filled \
    in only for https requests to the hosts the user allowed for that secret. Never put a key in \
    the spec itself: specs with plain-text keys are rejected. If the needed secret isn't listed, \
    build the widget with the placeholder anyway and ask the user to add it in WidgetForge → \
    Settings → Secrets (name, key, and the API's host). Prefer keyless APIs when they serve the \
    same data. Secrets don't work in `command` or `script` sources.

    A data source can instead be a local `command` (no `url`): the WidgetForge app runs it on \
    this Mac through a zsh login shell on every refresh and uses its stdout (JSON preferred; \
    other output becomes a string). Use it only when the user asks for data from their own Mac \
    or a local CLI, and prefer a command that prints JSON. The user must approve each new or \
    changed command in the WidgetForge app before it runs; until then the widget reports it as \
    waiting for approval, which is not a spec error. Commands only refresh while the app is open. \
    `sample_data_source` also accepts `command` once it is approved.

    For live system stats (free RAM, CPU load, network speed) set `liveSeconds` (1–60): while the \
    app is open it re-runs the command sources that often and pushes each result to the desktop \
    widget right away. Keep live commands fast (well under a second) and cheap, such as `vm_stat` \
    or `sysctl`. macOS may still redraw the widget less often than asked. When the app is closed \
    the widget keeps its last value.

    A data source can also be a `script` (no `url`, no `command`): JavaScript defining \
    `function load({ now })` that returns JSON. The script gets `fetch(url)` (synchronous \
    HTTPS GET, body as text or undefined), `store.get(key)` / `store.set(key, value)` \
    (persistent key-value storage shared by the app and the widget extension), \
    `notify(title, body)` (posts a macOS notification; use it for thresholds and finished \
    timers — posting the same message again replaces it instead of stacking) and `now` \
    (epoch milliseconds). Unlike commands it needs no approval and runs everywhere the \
    resolver runs — app, widget extension, MCP, CLI — so it refreshes on the desktop too. \
    Use it for APIs that need a header or a small computation, and for keeping history \
    between refreshes.

    Bind data into any template field with {{sourceId.path}}. Paths are dot-separated: object keys, \
    numeric array indexes (negative counts from the end), `first`, `last`, `count`, and `*` to map \
    over an array (for example {{chart.prices.*.1}} for a chart series). Filters follow a pipe:
    - number:N (N decimals), currency:USD, percent:N (appends %; does not multiply), compact (1.2K)
    - signed or signed:N (+1.2 / −1.2), abs, round, upper, lower
    - date:short|medium|long, time, relative (for ISO or epoch values)
    - if:A:B outputs A when the value is true (or a non-zero number / non-empty text), else B; \
    made for state booleans.
    - sign:A:B outputs A when the value is ≥ 0, else B. Use it for conditional colors or symbols, \
    for example color "{{btc.change|sign:green:red}}" and symbol \
    "{{btc.change|sign:arrow.up.right:arrow.down.right}}".
    - default:TEXT gives a fallback when the value is missing.
    {{now}} is the current time as an epoch value.

    A widget may also need no data at all (a clock, a countdown to a fixed date, a quote, a \
    checklist). In that case leave dataSources empty.

    ## Scripts
    For anything beyond simple bindings (arithmetic, conditions, thresholds, loops over lists, \
    reusable pieces, formatting), give the spec a `script` instead of hand-written `layouts`. It is \
    JavaScript (ES2020, no imports, no network: data still comes from `dataSources`) with JSX, and \
    must define `render({ data, family, size, now })`:
    - `data` holds each data source's response by id (`data.weather.current.temperature_2m`).
    - `family` is "small", "medium", "large" or "extraLarge"; `size` is the content area in points \
    ({ width, height }); `now` is epoch milliseconds.
    - Return one element (several are wrapped in a vstack), or null to fall back to another size's layout.
    - Elements are the node kinds (`<vstack>`, `<text>`, `<symbol>`, `<progress>`, `<chart>`, `<date>`, \
    `<link>`…) with the node properties as props, minus `id`, `kind` and `children`: nest elements \
    instead. Text goes between tags: `<text font="caption">{n} left</text>`. A `<chart>` takes \
    `series` as an array of numbers. Template strings with {{bindings}} still work.
    - Capitalized functions are components: `const Row = ({ label, value }) => <hstack>…</hstack>`.
    - `{cond && <x/>}`, `.map()` and fragments `<>…</>` work like React; `null`/`false` render nothing.
    - `families` lists the sizes to render (default small and medium). A script may also coexist \
    with JSON `layouts`, which it overrides for the sizes it renders.
    Example:
    ```
    const Limit = ({ label, used, resetsAt }) => (
      <vstack spacing={4}>
        <hstack><text font="footnote">{label}</text><spacer/><text font="footnote" weight="semibold">{100 - used}% left</text></hstack>
        <progress value={100 - used} maxValue={100} color={used > 80 ? "red" : "blue"} />
        <date text={resetsAt} dateStyle="relative" font="caption2" color="secondary" />
      </vstack>
    );
    function render({ data, family }) {
      const u = data.usage;
      return (
        <vstack spacing={10} fillWidth>
          <Limit label="Session" used={u.session.usedPercent} resetsAt={u.session.resetsAt} />
          {family !== "small" && <Limit label="Weekly" used={u.week.usedPercent} resetsAt={u.week.resetsAt} />}
        </vstack>
      );
    }
    ```
    Script errors (exceptions with line numbers, unknown elements or props) come back in the data \
    report like binding problems. A script must finish within 2 seconds.

    ## Design
    Aim for the polish of Apple's own widgets: one clear focal number or headline, secondary text in \
    .secondary color and a smaller font, rounded or monospaced design for numbers, generous spacing, \
    and nothing crammed. Don't add a title that repeats what the content already says. Use \
    refreshMinutes 15–30 for fast-changing data, and 60 or more otherwise.

    Fitting text: text with `lineLimit` is truncated with … at full size, so lists keep one font size; \
    don't truncate strings yourself. Text without a lineLimit wraps, and shrinks to 60% if it still \
    doesn't fit. `minScale` (0…1) lets text shrink to fit before truncating: use it on a big focal \
    number with lineLimit 1, which should shrink rather than show "…".

    Fitting the layout: content taller than the widget doesn't fail, it gets squeezed (text shrinks, \
    the first rows compress), so the create/update/preview reports flag it as "Layout doesn't fit" \
    with the height needed. Budget the height: a line of text takes about 1.2× its font size, plus \
    stack spacing between items. Fixed-size shapes, paths and images in a zstack, or stacks made \
    only of them (backgrounds, illustrations), may be larger than the content area on purpose and \
    aren't counted; fixed-size text, charts and other content in a zstack are. A chart without a \
    `height` takes the space left over (counted as 24 pt), so prefer that to a fixed chart height \
    that pushes the layout over.
    """
}
