import AppKit
import SwiftUI
import WidgetForgeKit

/// Getting started: connect an AI client to WidgetForge's MCP server, then ask it for a widget.
struct ConnectView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("connectClient") private var clientID = ClientSetup.claudeCodeID

    private let examples = [
        "Make me a WidgetForge widget with Bitcoin and Ethereum prices, 24h change and a 7-day sparkline",
        "Create a WidgetForge widget for the weather in Warsaw: temperature, conditions icon, today's high/low",
        "Add a WidgetForge countdown to my vacation on 2027-02-14, with a fun gradient",
        "Build a WidgetForge widget with the top 5 Hacker News stories",
    ]

    var body: some View {
        let setups = ClientSetup.all(model: model)
        let setup = setups.first { $0.id == clientID } ?? setups[0]

        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                hero

                StepCard(number: 1, title: "Connect your AI client") {
                    VStack(alignment: .leading, spacing: 12) {
                        MCPStatusRow()
                            .font(.callout)
                        Picker("Client", selection: $clientID.animation(.snappy)) {
                            ForEach(setups) { Text($0.shortTitle).tag($0.id) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        if let note = setup.note {
                            Text(note)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        SnippetView(text: setup.snippet)
                            .id(setup.id)
                            .transition(.opacity)
                    }
                }

                StepCard(number: 2, title: "Ask for a widget") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(examples, id: \.self) { ExamplePrompt(text: $0) }
                    }
                }

                if !SampleWidget.all.isEmpty {
                    SamplesCard()
                }

                StepCard(number: 3, title: "Put it on your desktop") {
                    Text("New widgets appear in the sidebar. Right-click the desktop → Edit Widgets → WidgetForge, then right-click the widget → Edit “WidgetForge” to choose which one it shows.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                StepCard(number: 4, title: "Keep your widgets updating") {
                    KeepRunningCard()
                }
            }
            .padding(.horizontal, 40)
            .padding(.vertical, 36)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle("Home")
    }

    private var hero: some View {
        HStack(alignment: .center, spacing: 18) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 72, height: 72)
                .shadow(color: .black.opacity(0.15), radius: 6, y: 3)
            VStack(alignment: .leading, spacing: 6) {
                Text("Design widgets with any AI")
                    .font(.system(size: 26, weight: .bold))
                Text("WidgetForge has no AI of its own. Connect the assistant you already use (Claude, ChatGPT, Cursor, Codex, a local model…), ask it for a widget, and WidgetForge renders it natively on your desktop.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Explains the menu bar mode and offers launch at login.
struct KeepRunningCard: View {
    @Environment(LaunchAtLogin.self) private var launchAtLogin

    var body: some View {
        @Bindable var launchAtLogin = launchAtLogin
        VStack(alignment: .leading, spacing: 12) {
            Text("Web data refreshes on its own. Widgets that run commands or update live need WidgetForge running, so closing this window leaves it in the menu bar instead of quitting.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Image(systemName: "power")
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Launch at login")
                    Text(statusText)
                        .font(.caption)
                        .foregroundStyle(launchAtLogin.errorMessage == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if launchAtLogin.needsApproval {
                    Button("Open Login Items…") { launchAtLogin.openLoginItemsSettings() }
                }
                Toggle("Launch at login", isOn: $launchAtLogin.isEnabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
            }
            .padding(12)
            .background(.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.separator.opacity(0.5)))
        }
        .onAppear { launchAtLogin.refresh() }
        // The user can change it in System Settings while the app runs.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            launchAtLogin.refresh()
        }
    }

    private var statusText: String {
        if let error = launchAtLogin.errorMessage { return error }
        if launchAtLogin.needsApproval { return "Allow WidgetForge in Login Items to finish turning this on." }
        return launchAtLogin.isEnabled
            ? "WidgetForge starts in the menu bar when you log in."
            : "Off: after a restart, command and live widgets wait until you open WidgetForge."
    }
}

struct StepCard<Content: View>: View {
    let number: Int
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Text("\(number)")
                    .font(.callout.weight(.bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(.tint, in: Circle())
                Text(title).font(.title3.weight(.semibold))
            }
            content
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.separator.opacity(0.5)))
    }
}

/// An example request; clicking copies it.
struct ExamplePrompt: View {
    let text: String
    @State private var hovered = false
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            withAnimation(.snappy) { copied = true }
            Task {
                try? await Task.sleep(for: .seconds(1.4))
                withAnimation(.snappy) { copied = false }
            }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "text.bubble")
                    .foregroundStyle(.tint)
                Text("“\(text)”")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .contentTransition(.symbolEffect(.replace))
                    .foregroundStyle(copied ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                    .opacity(hovered || copied ? 1 : 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(hovered ? AnyShapeStyle(.fill.tertiary) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hovered = h } }
        .help("Copy")
    }
}

struct ClientSetup: Identifiable {
    static let claudeCodeID = "claude-code"

    var id: String
    var shortTitle: String
    var note: String?
    var snippet: String

    @MainActor
    static func all(model: AppModel) -> [ClientSetup] {
        let url = model.mcpEndpoint
        var setups = [
            ClientSetup(id: claudeCodeID, shortTitle: "Claude Code", note: "Run in a terminal:",
                        snippet: "claude mcp add --transport http widgetforge \(url)"),
            ClientSetup(id: "http", shortTitle: "Cursor · VS Code · others",
                        note: "Add to the client's MCP config (VS Code uses \"servers\" and \"type\": \"http\"):",
                        snippet: """
                        {
                          "mcpServers": {
                            "widgetforge": { "url": "\(url)" }
                          }
                        }
                        """),
        ]
        let port = model.mcpPort == Int(MCPHTTPServer.defaultPort) ? "" : ", \"--port\", \"\(model.mcpPort)\""
        if let helper = helperPath {
            setups.append(ClientSetup(
                id: "stdio", shortTitle: "Claude Desktop",
                note: "Add to the client's MCP config (Claude Desktop: Settings → Developer → Edit Config). Works with any stdio-only client; WidgetForge must be running.",
                snippet: """
                {
                  "mcpServers": {
                    "widgetforge": {
                      "command": "\(helper)",
                      "args": ["mcp"\(port)]
                    }
                  }
                }
                """))
        } else {
            setups.append(ClientSetup(
                id: "stdio", shortTitle: "Claude Desktop",
                note: "Bridge with mcp-remote (needs Node.js). Works with any stdio-only client; WidgetForge must be running.",
                snippet: """
                {
                  "mcpServers": {
                    "widgetforge": {
                      "command": "npx",
                      "args": ["-y", "mcp-remote", "\(url)"]
                    }
                  }
                }
                """))
        }
        return setups
    }

    /// The stdio bridge bundled in the app (Contents/Helpers/widgetforge-mcp).
    static var helperPath: String? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/widgetforge-mcp")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url.path : nil
    }
}

struct SnippetView: View {
    let text: String
    @State private var copied = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text(text)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                withAnimation(.snappy) { copied = true }
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    withAnimation(.snappy) { copied = false }
                }
            } label: {
                Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                    .contentTransition(.symbolEffect(.replace))
            }
            .controlSize(.small)
        }
        .padding(12)
        .background(.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.separator.opacity(0.5)))
    }
}

/// Bundled widgets the user can add with one click, without connecting an AI client first.
struct SamplesCard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "square.grid.2x2.fill")
                    .font(.callout.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(.tint, in: Circle())
                Text("Or start from a sample").font(.title3.weight(.semibold))
            }
            Text("Add a ready-made widget to try WidgetForge now. Change it later by asking your AI client, e.g. “Make my Water widget track 10 glasses”.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 12)], spacing: 12) {
                ForEach(SampleWidget.all) { SampleTile(sample: $0) }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.separator.opacity(0.5)))
    }
}

/// One sample: a live preview, what it does, and a button that adds a copy to the user's widgets.
struct SampleTile: View {
    @Environment(AppModel.self) private var model
    let sample: SampleWidget
    @State private var rendered: ScriptEngine.Output?
    @State private var hovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            WidgetThumbnail(output: rendered, background: sample.spec.background, side: 96)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            VStack(alignment: .leading, spacing: 2) {
                Text(sample.spec.name).font(.headline).lineLimit(1)
                Text(sample.blurb)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button {
                withAnimation(.snappy) { _ = model.addSample(sample) }
            } label: {
                Label("Add", systemImage: "plus")
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.regular)
        }
        .padding(12)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(hovered ? AnyShapeStyle(.tint.opacity(0.6)) : AnyShapeStyle(.separator.opacity(0.5)))
        )
        .onHover { hovered = $0 }
        .animation(.snappy(duration: 0.15), value: hovered)
        .task(id: sample) {
            // Draw right away, then again once any live data has arrived.
            let offline = DataContext.empty.withState(defaults: sample.spec.state, stored: nil)
            rendered = await model.resolver.render(sample.spec, context: offline)
            guard !sample.spec.dataSources.isEmpty else { return }
            let fresh = await model.resolver.resolve(sample.spec)
            let output = await model.resolver.render(sample.spec, context: fresh.withState(defaults: sample.spec.state, stored: nil))
            withAnimation(.easeOut(duration: 0.2)) { rendered = output }
        }
    }
}
