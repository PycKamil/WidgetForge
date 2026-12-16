import AppKit
import SwiftUI
import WidgetForgeKit

/// Sidebar entries: Home (connection guide, example prompts and samples), then one row per widget.
enum SidebarItem: Hashable {
    case connect
    case widget(UUID)
}

struct SidebarView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let selection = Binding<SidebarItem?>(
            get: { model.selection.map(SidebarItem.widget) ?? .connect },
            set: { item in
                switch item {
                case .widget(let id): model.selection = id
                case .connect, nil: model.selection = nil
                }
            }
        )

        List(selection: selection) {
            Label("Home", systemImage: "house")
                .tag(SidebarItem.connect)

            Section("Widgets") {
                if model.documents.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("No widgets yet")
                            .foregroundStyle(.tertiary)
                        if !SampleWidget.all.isEmpty {
                            Button {
                                withAnimation(.snappy) { model.addAllSamples() }
                            } label: {
                                Label("Add Sample Widgets", systemImage: "square.grid.2x2")
                            }
                            .buttonStyle(.link)
                            .help("Add a few ready-made widgets to try")
                        }
                    }
                    .padding(.vertical, 2)
                    .selectionDisabled()
                } else if model.filteredDocuments.isEmpty {
                    Text("No matches")
                        .foregroundStyle(.tertiary)
                        .selectionDisabled()
                }
                ForEach(model.filteredDocuments) { doc in
                    WidgetRow(document: doc)
                        .tag(SidebarItem.widget(doc.id))
                        .contextMenu {
                            Button("Reload Data") {
                                model.selection = doc.id
                                NotificationCenter.default.post(name: .reloadWidgetData, object: nil)
                            }
                            Button("Copy Spec JSON") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(EditorView.encode(doc.spec), forType: .string)
                            }
                            Divider()
                            Button("Delete…", role: .destructive) { model.pendingDeletion = doc }
                        }
                }
            }
        }
        .listStyle(.sidebar)
        .animation(.snappy, value: model.filteredDocuments.map(\.id))
        .searchable(text: $model.searchText, placement: .sidebar, prompt: "Search widgets")
        .onDeleteCommand {
            if let doc = model.selectedDocument { model.pendingDeletion = doc }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            SidebarStatusFooter()
        }
    }
}

/// A widget in the sidebar: a live thumbnail, its name and when it last changed.
struct WidgetRow: View {
    @Environment(AppModel.self) private var model
    let document: WidgetDocument
    @State private var rendered: ScriptEngine.Output?

    var body: some View {
        HStack(spacing: 12) {
            WidgetThumbnail(output: rendered, background: document.spec.background)
            VStack(alignment: .leading, spacing: 1) {
                Text(document.spec.name)
                    .lineLimit(1)
                Text(document.updatedAt, format: .relative(presentation: .named))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 5)
        .task(id: document.spec) {
            let cached = model.store.loadCache(document.id) ?? .empty
            rendered = await model.resolver.render(document.spec, context: cached)
        }
    }
}

/// The widget's small layout, shrunk to an icon.
struct WidgetThumbnail: View {
    let output: ScriptEngine.Output?
    let background: Background
    var side: CGFloat = 52

    var body: some View {
        let family: WidgetFamilyKind = {
            guard let spec = output?.spec else { return .small }
            return spec.supportedFamilies.contains(.small) ? .small : (spec.supportedFamilies.first ?? .small)
        }()
        let size = family.previewSize
        let scale = side / max(size.width, size.height)

        ZStack {
            if let output {
                SpecPreview(spec: output.spec, family: family, context: output.context)
                    .scaleEffect(scale)
                    .frame(width: size.width * scale, height: size.height * scale)
                    .allowsHitTesting(false)
            } else {
                SpecBackgroundView(background)
                    .clipShape(RoundedRectangle(cornerRadius: side * 0.22, style: .continuous))
            }
        }
        .frame(width: side, height: side)
        .shadow(color: .black.opacity(0.18), radius: 1.5, y: 0.5)
        .accessibilityHidden(true)
    }
}

/// MCP server status pinned to the bottom of the sidebar.
struct SidebarStatusFooter: View {
    @Environment(AppModel.self) private var model
    @State private var copied = false

    var body: some View {
        HStack(spacing: 8) {
            StatusDot(state: model.mcpState, enabled: model.mcpEnabled)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.caption.weight(.medium))
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 4)
            if case .listening = model.mcpState {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.mcpEndpoint, forType: .string)
                    withAnimation(.snappy) { copied = true }
                    Task {
                        try? await Task.sleep(for: .seconds(1.4))
                        withAnimation(.snappy) { copied = false }
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 16)
                }
                .buttonStyle(.borderless)
                .help("Copy the MCP server URL")
            }
            // Always here, so the AI connection and Secrets settings are one click away.
            SettingsLink {
                Image(systemName: "gearshape")
                    .frame(width: 16)
            }
            .buttonStyle(.borderless)
            .help("Settings: AI connection and secrets (⌘,)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private var title: String {
        switch model.mcpState {
        case .listening: "AI connection ready"
        case .failed: "AI connection failed"
        case .stopped: model.mcpEnabled ? "Starting…" : "AI connection off"
        }
    }

    private var subtitle: String {
        switch model.mcpState {
        case .listening: "127.0.0.1:\(model.mcpPort)/mcp"
        case .failed(let why): why
        case .stopped: model.mcpEnabled ? "Opening port \(model.mcpPort)" : "Turn it on in Settings"
        }
    }
}

struct StatusDot: View {
    let state: MCPHTTPServer.State
    let enabled: Bool
    @State private var pulse = false

    var body: some View {
        ZStack {
            if isListening {
                Circle()
                    .fill(color.opacity(0.35))
                    .frame(width: 14, height: 14)
                    .scaleEffect(pulse ? 1 : 0.5)
                    .opacity(pulse ? 0 : 1)
                    .animation(.easeOut(duration: 1.6).repeatForever(autoreverses: false), value: pulse)
            }
            Circle().fill(color).frame(width: 7, height: 7)
        }
        .frame(width: 14, height: 14)
        .onAppear { pulse = true }
    }

    private var isListening: Bool {
        if case .listening = state { return true }
        return false
    }

    private var color: Color {
        switch state {
        case .listening: .green
        case .failed: .red
        case .stopped: enabled ? .yellow : .gray
        }
    }
}
