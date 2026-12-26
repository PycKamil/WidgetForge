# <img src="docs/icon.png" alt="" width="44" align="center"> WidgetForge

![WidgetForge: the app next to a desktop full of widgets it made](docs/promo.png)

Ask any AI for a macOS desktop widget. WidgetForge renders it natively with WidgetKit.

WidgetForge has no AI built in and needs no API key. It runs an **MCP server**, so whichever assistant you already use (Claude Code, Claude Desktop, Cursor, Codex, VS Code, a local model…) can create and edit widgets through it.

macOS widgets can't load new code at runtime, so the AI doesn't write Swift. It writes a **WidgetSpec**: JSON that describes the layout, styling, and live data sources. One generic widget extension renders any spec.

```
AI client ── MCP (create_widget, update_widget, preview_widget…) ──▶ WidgetForge app
   ▲                                                                    │
   └──── unresolved bindings + real API response samples ◀── fetch data ┤
                                                                        ▼
                                                 App Group container (specs + data cache)
                                                                        ▼
                         Widget extension: pick a spec (AppIntent) → fetch data → SwiftUI renderer
```

## Install

Download `WidgetForge-0.3.0.zip` from the [latest release](https://github.com/PycKamil/WidgetForge/releases/latest), unzip it, and move `WidgetForge.app` to Applications. It's signed with Developer ID and notarized by Apple, so it opens without Gatekeeper warnings. Requires macOS 14 or later.

Open the app once, then connect your AI client ([Connecting an AI](#connecting-an-ai)) and add the widget from the desktop: right-click → Edit Widgets → WidgetForge.

WidgetForge checks for app updates with Sparkle. Use **WidgetForge → Check for Updates…** to check manually, or change automatic checking and downloading in Settings → General. Existing installations must install the first Sparkle-enabled release manually; updates after that can install through the app.

## Layout

| Path | What |
|---|---|
| `WidgetForgeKit/` | Swift package with all the logic. Builds and tests without Xcode. |
| `…/Spec/WidgetSpec.swift` | Spec model. Nodes are a flat list referencing children by id, because structured outputs reject recursive schemas. |
| `…/MCP/` | MCP server (tools, JSON-RPC), its localhost HTTP transport, the spec JSON schema, and the design guide sent to clients. |
| `…/Data/` | `{{source.path\|filter}}` templating, data fetching (HTTP, command and script sources), and binding diagnostics. |
| `…/Script/` | Widget scripts: a small JSX→`h()` transpiler and the JavaScriptCore runner that turns `render()` output into layouts. |
| `…/Rendering/` | SwiftUI renderer shared by the widget, the in-app preview, and the CLI. |
| `…/Store/` | File store in the App Group container. |
| `WidgetForgeKit/Sources/widgetforge` | CLI: `mcp` (stdio server/bridge), `serve`, `check`, `render` (to PNG). Bundled in the app as `Contents/Helpers/widgetforge-mcp`. |
| `App/` | Host app: hosts the MCP server, shows connection snippets, previews widgets, and edits spec JSON. |
| `WidgetExtension/` | The one widget: `AppIntentConfiguration` with a picker over saved specs. |
| `Examples/` | Hand-written specs (Bitcoin, air quality, countdown, a USD→PLN script, an interactive water tracker, a Pomodoro timer, an ISS tracker, Hacker News, golden hour, a shapes demo, Claude Code usage from a command source). The app bundles this folder and offers some of them as samples on its start screen. |
| `project.yml` | XcodeGen spec for the app and extension targets. |

## Scripts

When a widget needs logic (maths, thresholds, loops, reusable pieces), its spec can carry a `script` instead of hand-written layouts: JavaScript with JSX that defines `render({ data, family, size, now })` and returns the same building blocks as JSON layouts.

```jsx
function render({ data, family }) {
  const rates = data.fx.rates.map(r => r.mid);
  const change = (rates.at(-1) / rates[0] - 1) * 100;
  return (
    <vstack spacing={4}>
      <text fontSize={34} weight="bold" design="rounded">{rates.at(-1).toFixed(4)} zł</text>
      <text font="caption" color={change >= 0 ? "green" : "red"}>{change.toFixed(1)}% in 30 days</text>
      {family !== "small" && <chart series={rates} chartStyle="area" fillWidth fillHeight />}
    </vstack>
  );
}
```

The script runs in JavaScriptCore on every refresh (in the widget extension, the app, MCP and the CLI), has a 2-second limit, and its output is rendered natively by the same SwiftUI renderer. See `Examples/usd-pln-script.json`, and `Examples/iss-tracker.json` for a bigger one: it draws a dot-matrix world map as a `path` from a compact bitmask and computes the station's ground track.

## Buttons and state

A `button` node runs an `action` when clicked, on the desktop (through an App Intent, without opening the app) and in the app's preview: `refresh` refetches data; `toggle`, `increment`/`decrement`, `set`, `cycle` and `reset` change a key of the widget's state. The spec's top-level `state` gives the initial values; templates read them as `{{state.key}}` (the `if:A:B` filter suits booleans) and scripts as `data.state.key`. Each widget keeps its own state across refreshes and design updates.

When a button changes state, the widget's **script data sources re-run right away** — without refetching network or command data — so a widget whose script reads `data.state` (a timer, a tracker) updates on the click, on the desktop and in the preview. See `Examples/pomodoro.json`, whose play/pause, skip and reset buttons drive a timer kept in `store`, and `Examples/water-tracker.json` for a simpler tracker that reads state through bindings.

## Parameters and variants

A widget can declare `parameters`, so one design can be placed several times with different settings: a weather widget for two cities, a price widget for several tickers.

```json
"parameters": [
  { "id": "city", "title": "City", "type": "text", "default": "London" },
  { "id": "units", "title": "Units", "type": "choice", "options": ["metric", "imperial"], "default": "metric" }
]
```

- **Types:** `text`, `number`, `choice` (with `options`) and `toggle`. Each has a `default`, which the widget itself uses.
- **Reading them:** `{{param.city}}` in layouts and in a URL source's `url` (URL-encoded for you), `headers` and `body`; `data.param.city` in scripts and in a script source's `load({ now, param })`; `$WF_PARAM_CITY` in command sources. Commands get environment variables rather than the value pasted into the command text, so a value can't run shell code and the approved command is exactly what runs.
- **Variants:** a name plus values. Add them in the app (the widget's Details pane → Variants) or have the AI call `save_variant`. Each variant appears in the desktop's widget picker as "Weather · Kraków".
- **Separate data:** each variant has its own data cache and button state. A variant runs only the command sources that read `$WF_PARAM_…`; it shares the others' output with the widget.
- **Updates:** variants belong to the widget, not the spec, so design updates and restored versions keep them. After a design change, each variant refetches its data.

## Data sources

Most widgets read public JSON APIs: a data source with a `url` (optionally with `method`, `headers` and `body`), bound as `{{id.path}}`. A source can instead be a local command or a script.

**Command** (`command`, no `url`): a shell command run on your Mac through a zsh login shell, so your `PATH` from `.zprofile` applies. Its stdout becomes the data: JSON is parsed, and any other output becomes a string. Use it for things only your Mac knows, such as a local CLI, a file, or system stats.

```json
{ "id": "usage", "command": "claude -p /usage" }
```

- **Approval:** a command never runs until you approve it in the app. A banner on the widget lists pending commands. Approval is tied to the exact command text, so if the AI changes the command, it needs approval again.
- **Where it runs:** only in the app, because the widget extension is sandboxed. While the app is open, it reruns each command on the widget's refresh interval, or right away when you click a `refresh` button, and passes the output to the desktop widget. When the app is closed, the widget shows the last result.
- **Failures:** a non-zero exit, a timeout (90 s) or output over 1 MB counts as a failure. The widget then keeps the previous value.

A command doesn't have to print JSON. `Examples/claude-usage.json` runs `claude -p /usage`, gets its plain text as a string, and parses it in the widget's script, so no helper program is needed.

**Script** (`script`, no `url` or `command`): JavaScript that defines `load({ now })` and returns JSON. It can use:
- `fetch(url)`: a synchronous HTTPS GET that returns the body as text, or `undefined`.
- `store.get(key)` / `store.set(key, value)`: storage that persists between refreshes and is shared by the app and the widget.
- `notify(title, body)`: posts a macOS notification, so a widget can alert on its own — a price crossing a threshold, a finished timer. It works from the app and the widget extension; the first call asks macOS for permission, so that first notification may be dropped while you answer — a condition that still holds re-fires on the next refresh. Posting the same message again replaces the earlier notification instead of stacking copies.
- `now`: the current time in epoch milliseconds.

Use a script source for APIs that need a small computation, or to keep history, such as a sparkline built over time.

```js
function load({ now }) {
  const price = JSON.parse(fetch("https://api.coingecko.com/api/v3/simple/price?ids=bitcoin&vs_currencies=usd")).bitcoin.usd;
  const history = [...(store.get("history") ?? []), price].slice(-48);
  store.set("history", history);
  return { price, history };
}
```

Unlike commands, script sources need no approval. They run everywhere the data resolver runs: in the widget extension, the app, MCP and the CLI. That means they keep refreshing on the desktop while the app is closed, and they re-run whenever a button changes the widget's state (see [Buttons and state](#buttons-and-state)). Each run has a 10-second limit.

Manage widget notification delivery in **Settings → Notifications**. You can turn notifications or their sound off, check macOS permission, review the 200 most recent notification requests, and remove entries from both WidgetForge's history and Notification Center. The history records requests made by widget scripts; macOS permission settings still determine whether a notification is delivered.

This is separate from the spec's top-level `script` ([Scripts](#scripts)): a script *source* loads data, while the top-level script *draws* the widget from that data.

### API keys

APIs that need a key work through **secrets**. Add one in Settings → Secrets (⌘,): a name, the key, and the hosts it may be sent to. Specs refer to it by name:

```jsonc
{ "id": "weather",
  "url": "https://api.openweathermap.org/data/2.5/weather?q=Krakow&appid={{secret:OPENWEATHER_KEY}}" }
// or in a header: { "name": "Authorization", "value": "Bearer {{secret:MY_TOKEN}}" }
```

- **Storage:** the key lives in a Keychain group shared by the app and the widget. Specs, saved versions, the data cache and MCP traffic only ever contain the placeholder.
- **Sending:** the key is filled in at request time, only over HTTPS and only for the allowed hosts (`*.example.com` covers subdomains). Redirects to other hosts are refused. Responses or errors that echo the key are masked before they're cached or reported.
- **AI clients** see secret names and hosts (`list_secrets`), never values. `create_widget` and `update_widget` reject specs that contain a key in plain text, such as an `Authorization` header or an `appid=` parameter.
- **Scope:** placeholders work in a URL source's `url`, `headers` and `body`. They don't work in `command` or `script` sources.

## Connecting an AI

Open WidgetForge. The MCP server starts automatically at `http://127.0.0.1:7337/mcp` (toggle and port in Settings, ⌘,). The app's start screen has copy-paste setup for each client:

```sh
# Claude Code
claude mcp add --transport http widgetforge http://127.0.0.1:7337/mcp
```

```jsonc
// Cursor, Windsurf and other clients that take a URL
{ "mcpServers": { "widgetforge": { "url": "http://127.0.0.1:7337/mcp" } } }

// Claude Desktop and other stdio-only clients: the bridge bundled in the app
{ "mcpServers": { "widgetforge": {
    "command": "/Applications/WidgetForge.app/Contents/Helpers/widgetforge-mcp", "args": ["mcp"] } } }
```

Then ask: *"Make me a WidgetForge widget with the weather in Kraków and an hourly chart."*

### Tools

| Tool | What it does |
|---|---|
| `get_design_guide` | The layout model, node kinds, binding filters, and design rules. Also sent as the server's `instructions`. |
| `sample_data_source` | Fetches a JSON API and returns a truncated sample, so the AI can write correct binding paths. |
| `save_variant` / `delete_variant` | Adds, changes or removes a variant of a widget that declares `parameters`. |
| `create_widget` / `update_widget` | Saves a spec, fetches its data, and reports unresolved `{{bindings}}` with real response samples. The AI repairs and calls `update_widget` until it's clean. |
| `preview_widget` | Renders the widget to PNG with live data, so the AI can see what it made. |
| `list_secrets` | Names of the API keys stored in WidgetForge and the hosts each may be sent to. Never the values. |
| `list_widgets` / `get_widget` / `delete_widget` | Manage saved widgets. |

The server listens on 127.0.0.1 only, rejects browser requests from non-local origins, and runs only while the app is open. Widgets on the desktop keep refreshing without it: they only fetch data.

## Building

```sh
# Package, CLI and tests: Command Line Tools are enough
cd WidgetForgeKit
swift build
swift test   # with only the Command Line Tools installed, add:
             # -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
.build/debug/widgetforge render ../Examples/bitcoin.json --out /tmp/renders
.build/debug/widgetforge serve          # HTTP MCP server without the app (widgets go to Application Support)
.build/debug/widgetforge mcp --local    # same, over stdio

# App and widget: needs Xcode
brew install xcodegen   # already installed here
xcodegen generate
open WidgetForge.xcodeproj
```

### Signing (a free Apple ID is enough)

Widgets have to be code-signed, but you don't need a paid developer account to build and run WidgetForge yourself:

1. Sign in to Xcode with any Apple ID (Xcode → Settings → Accounts). Xcode creates a free "Personal Team".
2. `cp Config/Local.xcconfig.example Config/Local.xcconfig`, then set:
   - `DEVELOPMENT_TEAM`: your team ID, shown in the Accounts pane.
   - `BUNDLE_ID_PREFIX`: anything unique to you, e.g. `io.github.yourname.widgetforge`. Bundle IDs must be unique per team.
3. `xcodegen generate`, then build and run the `WidgetForge` scheme.

`Config/Local.xcconfig` is git-ignored, so your team ID never ends up in a commit. The app and widget share data through the team-prefixed App Group `$(TeamIdentifierPrefix)$(BUNDLE_ID_PREFIX).shared`, and [secrets](#api-keys) through the Keychain access group of the same name. The Keychain group needs a provisioning profile. Xcode's automatic signing creates one (a Personal Team's wildcard profile is enough), so building from Xcode, or with `xcodebuild -allowProvisioningUpdates`, needs no extra steps. The code reads both groups from the signed entitlements, so nothing is hard-coded. The CLI has no Keychain access, so sources that use secrets only load in the app and the widget.

Then run the app, connect your AI client (see above), ask it for a widget, and add the widget from the desktop: right-click → Edit Widgets → WidgetForge.

You only need to build from source to change WidgetForge. To just use it, download the signed and notarized app from [Releases](#install).

### Automatic app updates

Sparkle reads the appcast attached to the latest published GitHub release. The tag release workflow builds a monotonically increasing `CFBundleVersion`, signs the update archive with Sparkle's EdDSA key, and attaches both `appcast.xml` and the notarized ZIP to a draft release. Publish the draft to make it available to installed apps. Manual workflow runs still produce build artifacts but do not publish an appcast.

Before the first tagged release with updater support, generate a Sparkle keypair once on a trusted Mac using Sparkle's `generate_keys` tool (`generate_keys -x /secure/path/sparkle-private-key` exports the private key). Put the printed base64 public key in the GitHub repository variable `SPARKLE_PUBLIC_ED_KEY`, and save the exported private key in the Actions secret `SPARKLE_PRIVATE_ED_KEY`. Keep the private key out of the repository. The release workflow needs both values to produce updates. Sparkle verifies update archives with the EdDSA signature as well as the app's Developer ID signature.

## License

MIT. See [LICENSE](LICENSE).

## Limits

- **Secrets:** only in URL sources (`url`, `headers`, `body`), and only in the app and the widget, not the CLI. A `script` source can't use them; for an API that needs a key plus logic, fetch it with a URL source and compute in the widget's `render()` script.
- **Interactivity:** links, plus buttons that refresh data or change the widget's state (see [Buttons and state](#buttons-and-state)). Buttons run fixed actions through an App Intent. They can't run arbitrary code or open the app on a given screen. Text input isn't possible, because WidgetKit has no text fields.
- **Command sources:** run only while the WidgetForge app is open. When the app is closed, the desktop widget keeps showing the last output. Each command must be approved in the app first, and has a 90-second limit and a 1 MB output cap.
- **Script sources and widget scripts:** no imports and no Node or browser APIs. Script sources can only make HTTPS GET requests, and they have a 10-second limit. `notify()` posts from the app and the widget; from the CLI it does nothing. Widget `render()` scripts can't reach the network and have a 2-second limit.
- **Refresh rate:** limited by WidgetKit's budget, so `refreshMinutes` is clamped to 15 or more. Clocks and countdowns use `date` nodes, which tick without refreshing.
- **Gauges and progress bars:** drawn with shapes, because `ImageRenderer` can't rasterize the AppKit-backed `Gauge`/`ProgressView`. This keeps the PNG renders, the preview, and the widget identical.

## Live reload

The app refreshes the desktop widget immediately — no waiting for WidgetKit's budget:

- **`WidgetCenter.reloadTimelines`** queues a reload through WidgetKit.
- **`ChronoReloader`** asks chronod directly through the private `CHSToolServiceConnection` API, so the widget updates the moment you save. It degrades to a no-op if the class disappears on a future macOS.

**Dev-time note:** every rebuild changes the widget extension's UUID, but LaunchServices keeps the old records, and chronod can resolve the extension to a stale path — the extension fails to launch and RBS rejects it ("Client not authorized"). The app repairs this at launch: it unregisters every WidgetForge app except the running one, garbage-collects the database, and restarts chronod. You can also do it manually:

```
LSR=/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister
"$LSR" -u /path/to/old/WidgetForge.app
"$LSR" -gc
killall chronod
```
