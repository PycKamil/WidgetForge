import SwiftUI
import WidgetForgeKit

@main
struct WidgetForgeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model: AppModel
    @State private var launchAtLogin = LaunchAtLogin.shared

    init() {
        // Before AppModel exists, so a second copy never starts the MCP server or schedulers.
        Self.handOffToRunningInstance()
        // A rebuild changes the appex UUID; LaunchServices keeps the old records and
        // chronod resolves the extension to a stale path. Clean them up when the
        // extension isn't running (i.e. the registration is actually stale). Synchronous
        // so it finishes before AppModel's schedulers relaunch the extension.
        WidgetRegistrationRepair.repairIfStale()
        _model = State(initialValue: AppModel())
    }

    /// Only one WidgetForge runs at a time: a second launch (another build, a second
    /// `open -n`) brings the running one forward and quits.
    private static func handOffToRunningInstance() {
        guard let id = Bundle.main.bundleIdentifier else { return }
        let me = ProcessInfo.processInfo.processIdentifier
        guard let running = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .first(where: { $0.processIdentifier != me && !$0.isTerminated }) else { return }
        running.activate()
        exit(0)
    }

    var body: some Scene {
        WindowGroup(id: Self.mainWindowID) {
            ContentView()
                .environment(model)
                .environment(launchAtLogin)
                .frame(minWidth: 900, minHeight: 600)
                // Taps on a widget's `link` nodes come here: on macOS, WidgetKit opens the
                // widget's app with the URL rather than the browser. Pass every link on —
                // http/https, mailto: and custom schemes alike.
                .onOpenURL { url in
                    NSWorkspace.shared.open(url)
                }
                // Deliver them to the open window instead of creating a new one per tap.
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        }
        .defaultSize(width: 1180, height: 760)
        .windowToolbarStyle(.unified)
        .commands {
            SidebarCommands()
            InspectorCommands()
            WidgetCommands(model: model)
        }

        Settings {
            SettingsView()
                .environment(model)
                .environment(launchAtLogin)
        }

        // Stays after the window closes, so command and live widgets keep updating.
        MenuBarExtra("WidgetForge", systemImage: "square.grid.2x2") {
            StatusMenu()
                .environment(model)
                .environment(launchAtLogin)
        }
    }

    static let mainWindowID = "main"
}

/// The menu bar item's menu.
struct StatusMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(LaunchAtLogin.self) private var launchAtLogin
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var launchAtLogin = launchAtLogin
        Button("Open WidgetForge") {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            if let window = NSApp.windows.first(where: { AppDelegate.isAppWindow($0) && $0.identifier?.rawValue.hasPrefix(WidgetForgeApp.mainWindowID) == true }) {
                window.makeKeyAndOrderFront(nil)
            } else {
                openWindow(id: WidgetForgeApp.mainWindowID)
            }
        }
        Button("Refresh All Widgets") {
            model.refreshAllWidgets()
        }
        .disabled(model.documents.isEmpty)
        Divider()
        Text(model.mcpEnabled ? "MCP server: \(model.mcpState.menuLabel)" : "MCP server: off")
        Toggle("Launch at Login", isOn: $launchAtLogin.isEnabled)
            .onAppear { launchAtLogin.refresh() }
        Divider()
        Button("Quit WidgetForge") {
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}

/// Menu bar commands for the selected widget.
struct WidgetCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandMenu("Widget") {
            Button("Reload Data") {
                NotificationCenter.default.post(name: .reloadWidgetData, object: nil)
            }
            .keyboardShortcut("r")
            .disabled(model.selectedDocument == nil)

            Divider()

            Button("Home") { model.selection = nil }
                .keyboardShortcut("0")

            Menu("Add Sample") {
                ForEach(SampleWidget.all) { sample in
                    Button(sample.spec.name) { model.addSample(sample) }
                }
                Divider()
                Button("All Samples") { model.addAllSamples() }
            }
            .disabled(SampleWidget.all.isEmpty)

            Divider()

            Button("Delete Widget…") {
                model.pendingDeletion = model.selectedDocument
            }
            .disabled(model.selectedDocument == nil)
        }
    }
}

extension Notification.Name {
    static let reloadWidgetData = Notification.Name("WidgetForge.reloadWidgetData")
}

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @State private var columnVisibility = NavigationSplitViewVisibility.all
    @AppStorage("showInspector") private var showInspector = true
    @AppStorage("inspectorTab") private var inspectorTab: InspectorTab = .versions

    var body: some View {
        @Bindable var model = model
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 240, ideal: 270, max: 360)
        } detail: {
            ZStack {
                if let doc = model.selectedDocument {
                    EditorView(document: doc)
                        .id(doc.id)
                        .transition(.opacity)
                } else {
                    ConnectView()
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.18), value: model.selection)
            .safeAreaInset(edge: .top, spacing: 0) {
                if let warning = model.extensionWarning {
                    StaleExtensionBanner(message: warning)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.snappy, value: model.extensionWarning)
            // On the detail column itself: nested deeper, the split view never shows it.
            .inspector(isPresented: Binding(
                get: { showInspector && model.selectedDocument != nil },
                set: { if model.selectedDocument != nil { showInspector = $0 } }
            )) {
                if let doc = model.selectedDocument {
                    // The id resets the inspector's state (JSON pane text, version list)
                    // when the selection moves to another document.
                    InspectorView(document: doc, tab: $inspectorTab)
                        .id(doc.id)
                        .inspectorColumnWidth(min: 270, ideal: 310, max: 440)
                }
            }
        }
        .confirmationDialog(
            "Delete “\(model.pendingDeletion?.spec.name ?? "")”?",
            isPresented: Binding(get: { model.pendingDeletion != nil }, set: { if !$0 { model.pendingDeletion = nil } }),
            titleVisibility: .visible,
            presenting: model.pendingDeletion
        ) { doc in
            Button("Delete", role: .destructive) {
                withAnimation(.snappy) { model.delete(doc.id) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The widget and all its versions are removed. Copies on your desktop stop showing it.")
        }
    }
}

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettingsView()
                .tabItem { Label("General", systemImage: "gearshape") }
            SecretsSettingsView()
                .frame(width: 520, height: 420)
                .tabItem { Label("Secrets", systemImage: "key") }
        }
    }
}

struct GeneralSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(LaunchAtLogin.self) private var launchAtLogin

    var body: some View {
        @Bindable var model = model
        @Bindable var launchAtLogin = launchAtLogin
        Form {
            Section {
                Toggle("Launch at login", isOn: $launchAtLogin.isEnabled)
                if launchAtLogin.needsApproval {
                    LabeledContent("Allow WidgetForge in Login Items to finish turning this on.") {
                        Button("Open Login Items…") { launchAtLogin.openLoginItemsSettings() }
                    }
                }
                if let error = launchAtLogin.errorMessage {
                    Text(error)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text("Background")
            } footer: {
                Text("Closing the window keeps WidgetForge running in the menu bar. Widgets with command data sources or live updates, and the MCP server, need it running; web data keeps refreshing either way.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .onAppear { launchAtLogin.refresh() }
            Section {
                Toggle("Enable MCP server", isOn: $model.mcpEnabled)
                LabeledContent("Port") {
                    TextField("Port", value: $model.mcpPort, format: .number.grouping(.never))
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 90)
                }
                .disabled(!model.mcpEnabled)
            } header: {
                Text("AI Connection")
            } footer: {
                Text("AI clients connect to \(model.mcpEndpoint) to create and edit widgets. The server only listens on this Mac (127.0.0.1), and only while WidgetForge is running.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section("Status") {
                MCPStatusRow(showsSettingsLink: false)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }
}
