import Foundation
import Observation
import os
import WidgetForgeKit
import WidgetKit

private let log = Logger(subsystem: "WidgetForge", category: "scheduler")

@MainActor
@Observable
final class AppModel {
    let store = SpecStore()
    /// Runs the command data sources the user approved; the widget extension can't run them itself.
    let approvals = CommandApprovals()
    let resolver = DataResolver.withApprovedCommands()
    /// Bumped when approvals change, so views showing pending commands re-render.
    private(set) var approvalsVersion = 0
    private var lastCommandRun: [UUID: Date] = [:]
    private var runningCommands: Set<UUID> = []
    private var scheduler: Task<Void, Never>?
    private var liveScheduler: Task<Void, Never>?
    var documents: [WidgetDocument] = []
    var selection: UUID? {
        didSet {
            if selection != oldValue {
                previewVersion = nil
                editorOutput = nil
            }
        }
    }
    /// An earlier version the user is looking at on the canvas.
    var previewVersion: WidgetVersion?
    /// The selected widget as the editor last drew it (data and script applied).
    var editorOutput: ScriptEngine.Output?
    /// Sidebar filter.
    var searchText = ""
    /// The widget waiting for the user to confirm its deletion.
    var pendingDeletion: WidgetDocument?
    var errorMessage: String?
    /// Set when the desktop widgets run an older build or the extension serves no timelines.
    private(set) var extensionProblem: ExtensionProblem?
    /// True while stale LaunchServices registrations are being removed.
    private(set) var isRepairingWidgets = false
    /// The first `.notServing` triggers a repair on its own; after that it's the user's call.
    private var autoRepairAttempted = false
    private var extensionMonitor: Task<Void, Never>?

    // MARK: MCP server

    /// Any AI client (Claude, ChatGPT, Cursor, a local model…) designs widgets through this.
    var mcpEnabled: Bool = UserDefaults.standard.object(forKey: "mcpEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(mcpEnabled, forKey: "mcpEnabled")
            restartServer()
        }
    }
    var mcpPort: Int = UserDefaults.standard.object(forKey: "mcpPort") as? Int ?? Int(MCPHTTPServer.defaultPort) {
        didSet {
            UserDefaults.standard.set(mcpPort, forKey: "mcpPort")
            restartServer()
        }
    }
    private(set) var mcpState: MCPHTTPServer.State = .stopped
    private var server: MCPHTTPServer?
    /// Bumped on every restart; a server's state callback carries its generation, so a
    /// callback from a replaced server can't overwrite the state of its successor.
    private var serverGeneration = 0

    var mcpEndpoint: String { "http://127.0.0.1:\(mcpPort)/mcp" }

    init() {
        _ = BuildStamp.launched
        reload()
        restartServer()
        startCommandScheduler()
        startLiveScheduler()
        repairRegistrationsInBackground()
        startExtensionMonitor()
    }

    var filteredDocuments: [WidgetDocument] {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return documents }
        return documents.filter {
            $0.spec.name.localizedCaseInsensitiveContains(query) || $0.spec.summary.localizedCaseInsensitiveContains(query)
        }
    }

    var selectedDocument: WidgetDocument? {
        documents.first { $0.id == selection }
    }

    func reload() {
        documents = store.list()
    }

    func restartServer() {
        serverGeneration += 1
        let generation = serverGeneration
        server?.stop()
        server = nil
        guard mcpEnabled else { mcpState = .stopped; return }
        guard let port = UInt16(exactly: mcpPort), port > 0 else {
            mcpState = .failed("Invalid port \(mcpPort).")
            return
        }
        let store = store, extensionExecutable = Self.extensionExecutable
        let mcp = WidgetMCPServer(store: store, resolver: resolver, statusNote: {
            store.extensionProblem(
                extensionExecutable: extensionExecutable, runningSince: WidgetExtensionProcess.launchDate()
            )?.message
        }) { [weak self] id in
            await self?.widgetsChanged(select: id)
        }
        let server = MCPHTTPServer(mcp: mcp, port: port) { [weak self] state in
            Task { @MainActor in
                guard let self, self.serverGeneration == generation else { return }
                self.mcpState = state
            }
        }
        self.server = server
        server.start()
    }

    /// Called when an AI client created, updated or deleted a widget.
    private func widgetsChanged(select id: UUID?) {
        reload()
        reloadWidgets()
        if let id {
            selection = id
            if let doc = documents.first(where: { $0.id == id }) {
                Task { await refreshCommands(for: doc, force: true) }
            }
        } else if let selection, !documents.contains(where: { $0.id == selection }) {
            self.selection = nil
        }
    }

    /// WidgetKit's reload is enough here: chronod runs the first request while the app is in
    /// the foreground right away. A direct `ChronoReloader` call on top of it was tested and
    /// throttled by the same filter, so only the live scheduler uses that.
    private func reloadWidgets(kindOnly: Bool = false) {
        if kindOnly {
            WidgetCenter.shared.reloadTimelines(ofKind: Self.widgetKind)
            WidgetCenter.shared.reloadTimelines(ofKind: Self.liveWidgetKind)
        } else {
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    /// The extension's widget kinds: every widget, and live widgets (`liveSeconds`) only.
    static let widgetKind = "WidgetForgeWidget"
    static let liveWidgetKind = "WidgetForgeLiveWidget"

    // MARK: Widget extension

    /// The installed widget extension's executable, inside this app's bundle.
    nonisolated static let extensionExecutable: URL? = Bundle.main.builtInPlugInsURL
        .flatMap { Bundle(url: $0.appendingPathComponent("WidgetForgeWidget.appex")) }?.executableURL

    func checkExtension() {
        let problem = store.extensionProblem(
            extensionExecutable: Self.extensionExecutable, runningSince: WidgetExtensionProcess.launchDate()
        )
        // Not serving is almost always stale registrations: repair once on our own.
        if case .notServing = problem, !autoRepairAttempted, !isRepairingWidgets {
            autoRepairAttempted = true
            repairWidgets()
            return
        }
        extensionProblem = problem
    }

    /// Fixes whatever `extensionProblem` reports: an old build only needs the extension
    /// restarted; an extension that serves nothing needs its registrations repaired too.
    func fixWidgetExtension() {
        switch extensionProblem {
        case .notServing: repairWidgets()
        case .olderBuild, nil: restartWidgetExtension()
        }
    }

    /// The extension process survives app rebuilds and keeps running old code; WidgetKit
    /// relaunches it from the installed build on the next timeline request.
    private func restartWidgetExtension() {
        WidgetExtensionProcess.terminate()
        extensionProblem = nil
        reloadWidgets()
        // The relaunched extension reports its build on its first timeline request.
        Task {
            try? await Task.sleep(for: .seconds(5))
            checkExtension()
        }
    }

    /// Removes other WidgetForge copies from LaunchServices (off the main thread: it takes a
    /// few seconds), then restarts the extension so macOS relaunches it from this copy.
    func repairWidgets() {
        guard !isRepairingWidgets else { return }
        isRepairingWidgets = true
        Task {
            await Task.detached(priority: .userInitiated) { WidgetRegistrationRepair.repairIfStale() }.value
            isRepairingWidgets = false
            restartWidgetExtension()
        }
    }

    /// At launch: earlier builds, archives and release copies leave LaunchServices records
    /// that macOS may resolve the widget extension to. Silent when there are none.
    private func repairRegistrationsInBackground() {
        Task {
            let repaired = await Task.detached(priority: .utility) { WidgetRegistrationRepair.repairIfStale() }.value
            if repaired { reloadWidgets() }
        }
    }

    private func startExtensionMonitor() {
        extensionMonitor = Task { [weak self] in
            while !Task.isCancelled {
                self?.checkExtension()
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    func delete(_ id: UUID) {
        store.delete(id)
        if selection == id { selection = nil }
        reload()
        reloadWidgets()
    }

    func saveEdited(_ doc: WidgetDocument, note: String? = nil) {
        do {
            try store.save(doc, note: note)
            reload()
            reloadWidgets()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: Samples

    /// Adds a fresh copy of `sample` to the user's widgets and selects it.
    @discardableResult
    func addSample(_ sample: SampleWidget, select: Bool = true) -> UUID? {
        let doc = WidgetDocument(prompts: [], spec: sample.spec)
        do {
            try store.save(doc, note: "Added from samples")
        } catch {
            errorMessage = "Couldn't add “\(sample.spec.name)”: \(error.localizedDescription)"
            return nil
        }
        reload()
        reloadWidgets()
        if select { selection = doc.id }
        return doc.id
    }

    /// Adds every sample and selects the first.
    func addAllSamples() {
        let ids = SampleWidget.all.compactMap { addSample($0, select: false) }
        if let first = ids.first { selection = first }
    }

    // MARK: Buttons

    /// Bumped when a widget's state changes, so the editor redraws with it.
    private(set) var stateRevision = 0

    /// Runs a widget button clicked in the app's preview, exactly as a click on the desktop would.
    func perform(_ action: NodeAction, for id: UUID) {
        store.perform(action, for: id)
        if action.changesState {
            stateRevision += 1
        } else {
            NotificationCenter.default.post(name: .reloadWidgetData, object: nil)
        }
        reloadWidgets(kindOnly: true)
    }

    // MARK: Versions

    /// Saved versions of a widget, newest first.
    func versions(of id: UUID) -> [WidgetVersion] {
        store.versions(of: id)
    }

    /// Makes `version` the widget's current design again, everywhere (app and desktop).
    func restore(_ version: WidgetVersion, in id: UUID) {
        do {
            try store.restore(version, in: id)
            previewVersion = nil
            reload()
            reloadWidgets()
        } catch {
            errorMessage = "Couldn't restore the version: \(error.localizedDescription)"
        }
    }

    // MARK: Command data sources

    func pendingCommands(for doc: WidgetDocument) -> [String] {
        _ = approvalsVersion
        return approvals.pending(in: doc.spec)
    }

    func approveCommands(_ commands: [String], for doc: WidgetDocument) async {
        commands.forEach(approvals.approve)
        approvalsVersion += 1
        await refreshCommands(for: doc, force: true)
    }

    /// Fetches fresh data for every widget: commands run now, and each widget's next
    /// timeline skips its cache (that's where web and script sources are fetched).
    func refreshAllWidgets() {
        for doc in documents {
            store.requestRefresh(doc.id)
            Task { await refreshCommands(for: doc, force: true) }
        }
        reloadWidgets()
    }

    /// Re-runs each widget's commands once its refresh interval has passed, while the app is open.
    private func startCommandScheduler() {
        scheduler = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                for doc in self.documents where doc.spec.dataSources.contains(where: \.isCommand) {
                    await self.refreshCommands(for: doc)
                }
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    /// Re-runs live widgets' commands (`liveSeconds`) every second or so while the app is open.
    /// `refreshCommands` throttles each widget to its own interval.
    private func startLiveScheduler() {
        liveScheduler = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                for doc in self.documents where doc.spec.effectiveLiveSeconds != nil {
                    Task { await self.refreshCommands(for: doc) }
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    /// Runs a widget's approved commands and hands the output to the widget extension.
    func refreshCommands(for doc: WidgetDocument, force: Bool = false) async {
        let sources = doc.spec.dataSources.filter { $0.isCommand && approvals.isApproved($0.command) }
        guard !sources.isEmpty, !runningCommands.contains(doc.id) else {
            log.debug("skip \(doc.spec.name, privacy: .public): \(sources.isEmpty ? "no approved command sources" : "already running", privacy: .public)")
            return
        }
        let interval = doc.spec.effectiveLiveSeconds.map(Double.init) ?? Double(doc.spec.effectiveRefreshMinutes * 60)
        // A little slack so a 1 s widget doesn't skip a beat to scheduler jitter.
        if !force, let last = lastCommandRun[doc.id], Date().timeIntervalSince(last) < interval - 0.1 {
            if doc.spec.effectiveLiveSeconds != nil { return }
            log.debug("skip \(doc.spec.name, privacy: .public): throttled, \(Int(Date().timeIntervalSince(last)), privacy: .public) s since last run")
            return
        }
        runningCommands.insert(doc.id)
        defer { runningCommands.remove(doc.id) }
        lastCommandRun[doc.id] = Date()
        if doc.spec.effectiveLiveSeconds == nil {
            log.info("running \(sources.count, privacy: .public) command(s) for \(doc.spec.name, privacy: .public)")
        }

        var subset = doc.spec
        subset.dataSources = sources
        subset.layouts = []
        recordCommandResults(await resolver.resolve(subset), for: doc)
    }

    /// Keeps the latest successful command output; failed commands keep their previous value.
    func recordCommandResults(_ ctx: DataContext, for doc: WidgetDocument) {
        let ids = Set(doc.spec.dataSources.filter(\.isCommand).map(\.id))
        let fresh = ctx.values.filter { ids.contains($0.key) }
        guard !fresh.isEmpty else {
            log.error("no values resolved for \(doc.spec.name, privacy: .public): \(ctx.errors, privacy: .public)")
            return
        }
        if !ctx.errors.isEmpty {
            log.warning("errors for \(doc.spec.name, privacy: .public): \(ctx.errors, privacy: .public)")
        }
        var values = store.loadCommandResults(doc.id)?.values ?? [:]
        values.merge(fresh) { _, new in new }
        store.saveCommandResults(values.filter { ids.contains($0.key) }, for: doc.id)
        if doc.spec.effectiveLiveSeconds != nil {
            // WidgetKit's budget would throttle a reload every second, so ask chronod directly,
            // and only for the live kind so the other widgets on the desktop don't redraw too.
            log.debug("live update for \(doc.spec.name, privacy: .public)")
            ChronoReloader.reload(kind: Self.liveWidgetKind)
        } else {
            log.info("saved \(fresh.keys.sorted().joined(separator: ", "), privacy: .public) for \(doc.spec.name, privacy: .public); reloading timelines")
            reloadWidgets(kindOnly: true)
        }
    }
}

extension MCPHTTPServer.State {
    /// Short status for the menu bar item.
    var menuLabel: String {
        switch self {
        case .stopped: "stopped"
        case .listening(let port): "listening on \(port)"
        case .failed: "failed"
        }
    }
}
