import AppIntents
import OSLog
import SwiftUI
import WidgetForgeKit
import WidgetKit

// MARK: - Configuration: which generated widget this instance shows

/// A widget or one of its variants ("Weather · Kraków"). The id is the widget's or the
/// variant's UUID, so widgets placed before variants existed keep working.
struct WidgetSpecEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Widget"
    static let defaultQuery = WidgetSpecQuery()

    var id: UUID
    var name: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }

    init(_ instance: WidgetInstance) {
        id = instance.id
        name = instance.displayName
    }
}

struct WidgetSpecQuery: EntityQuery {
    func entities(for identifiers: [UUID]) async throws -> [WidgetSpecEntity] {
        let store = SpecStore()
        return identifiers.compactMap { store.instance($0) }.map(WidgetSpecEntity.init)
    }

    func suggestedEntities() async throws -> [WidgetSpecEntity] {
        SpecStore().instances().map(WidgetSpecEntity.init)
    }

    func defaultResult() async -> WidgetSpecEntity? {
        SpecStore().list().first { $0.spec.effectiveLiveSeconds == nil }.map { WidgetSpecEntity(WidgetInstance(document: $0)) }
    }
}

/// Options for the regular kind: live widgets belong to "WidgetForge Live", which the app
/// reloads every second, so they're left out here.
struct RegularWidgetOptions: DynamicOptionsProvider {
    func results() async throws -> [WidgetSpecEntity] {
        SpecStore().instances().filter { $0.spec.effectiveLiveSeconds == nil }.map(WidgetSpecEntity.init)
    }
}

struct SelectWidgetIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Choose Widget"
    static let description = IntentDescription("Pick one of the widgets you designed in WidgetForge.")

    @Parameter(title: "Widget", optionsProvider: RegularWidgetOptions())
    var widget: WidgetSpecEntity?

    @Parameter(title: "Refresh", default: .automatic)
    var refresh: RefreshInterval

    static var parameterSummary: some ParameterSummary {
        Summary {
            \.$widget
            \.$refresh
        }
    }
}

/// How often this placed widget refetches its data. `.automatic` uses the spec's `refreshMinutes`.
enum RefreshInterval: String, AppEnum {
    case automatic, min15, min30, hour1, hour3, hour6, hour12, day1

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Refresh Interval"
    static let caseDisplayRepresentations: [RefreshInterval: DisplayRepresentation] = [
        .automatic: "Widget default",
        .min15: "Every 15 minutes",
        .min30: "Every 30 minutes",
        .hour1: "Every hour",
        .hour3: "Every 3 hours",
        .hour6: "Every 6 hours",
        .hour12: "Every 12 hours",
        .day1: "Once a day",
    ]

    /// Minutes for an explicit choice, or nil to fall back to the spec.
    var minutes: Int? {
        switch self {
        case .automatic: nil
        case .min15: 15
        case .min30: 30
        case .hour1: 60
        case .hour3: 180
        case .hour6: 360
        case .hour12: 720
        case .day1: 1440
        }
    }
}

// MARK: - Buttons

/// Runs a `button` node's action when it's clicked on the desktop. WidgetKit then reloads the widget.
struct WidgetActionIntent: AppIntent {
    static let title: LocalizedStringResource = "Widget Button"
    static let isDiscoverable = false

    @Parameter(title: "Widget") var widgetID: String
    @Parameter(title: "Action") var actionJSON: String

    init() {}

    init(widgetID: UUID, action: NodeAction) {
        self.widgetID = widgetID.uuidString
        self.actionJSON = (try? JSONEncoder().encode(action)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    func perform() async throws -> some IntentResult {
        guard let id = UUID(uuidString: widgetID),
              let action = try? JSONDecoder().decode(NodeAction.self, from: Data(actionJSON.utf8))
        else { return .result() }
        SpecStore().perform(action, for: id)
        return .result()
    }
}

/// Opens a `link` node's http(s) URL in the browser when it's clicked on the desktop. It's
/// declared here, not taken from the system's OpenURLIntent, because chronod only runs intents
/// listed in a bundle's App Intents metadata, and OpenURLIntent never made it into ours.
struct OpenLinkIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Link"
    static let isDiscoverable = false

    @Parameter(title: "URL") var url: URL

    init() {}

    init(url: URL) { self.url = url }

    func perform() async throws -> some IntentResult {
        let opened = await MainActor.run { NSWorkspace.shared.open(url) }
        if !opened { log.error("could not open \(url.absoluteString, privacy: .public)") }
        return .result()
    }
}

// MARK: - Timeline

private let log = Logger(subsystem: "WidgetForge", category: "widget")

struct SpecEntry: TimelineEntry {
    let date: Date
    let document: WidgetDocument?
    let context: DataContext
    /// The widget's or variant's id: buttons change that instance's state.
    var instanceID: UUID?
    /// In the widget gallery: show what WidgetForge does, not one of the user's widgets.
    var isGalleryPreview = false

    static let gallery = SpecEntry(date: .now, document: nil, context: .empty, isGalleryPreview: true)
}

struct SpecProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> SpecEntry {
        .gallery
    }

    func snapshot(for configuration: SelectWidgetIntent, in context: Context) async -> SpecEntry {
        // The gallery's preview stands for every widget the user can pick, so keep it generic.
        if context.isPreview { return .gallery }
        return await Self.entry(widgetID: configuration.widget?.id, fetch: true)
    }

    func timeline(for configuration: SelectWidgetIntent, in context: Context) async -> Timeline<SpecEntry> {
        let entry = await Self.entry(widgetID: configuration.widget?.id, fetch: true, refreshMinutes: configuration.refresh.minutes)
        log.debug("timeline for \(entry.document?.spec.name ?? "-", privacy: .public)")
        let minutes = configuration.refresh.minutes ?? entry.document?.spec.effectiveRefreshMinutes ?? 60
        return Timeline(entries: [entry], policy: .after(Date().addingTimeInterval(TimeInterval(minutes * 60))))
    }

    /// The entry for the widget with `widgetID`, or for `fallback`'s pick when none is chosen yet
    /// (by default the first widget that isn't live: live ones go in the live kind).
    static func entry(
        widgetID: UUID?, fetch: Bool, refreshMinutes: Int? = nil,
        fallback: (SpecStore) -> WidgetDocument? = { $0.list().first { $0.spec.effectiveLiveSeconds == nil } }
    ) async -> SpecEntry {
        let store = SpecStore()
        // Lets the app notice when this process outlived a rebuild and runs old code.
        if let launched = BuildStamp.launched { store.saveExtensionStatus(ExtensionStatus(executableModified: launched)) }
        let instance = widgetID.flatMap { store.instance($0) } ?? fallback(store).map { WidgetInstance(document: $0) }
        guard let instance else { return SpecEntry(date: .now, document: nil, context: .empty) }
        let doc = instance.document
        // Cache, state and refresh requests belong to the widget or variant on this desktop slot.
        let id = instance.id

        // Command sources only run in the app; it leaves their latest output for us. A variant
        // runs only the commands that read its parameters and shares the others' output.
        var commandResults = store.loadCommandResults(id)
        if instance.isVariant { commandResults = commandResults?.merged(withFallback: store.loadCommandResults(doc.id)) ?? store.loadCommandResults(doc.id) }
        let urlCache = store.loadCache(id)
        let cached = commandResults?.merged(withFallback: urlCache) ?? urlCache
        // Extensions have a tight time budget; keep requests short and fall back to cache.
        let resolver = DataResolver(timeout: 8, notifier: WidgetNotifier.system)
        var ctx = cached ?? .empty
        // Clicking a state button reloads the widget too; reuse data that's still fresh then,
        // so the click shows instantly. A refresh button asks for new data explicitly.
        // The two caches age independently, so the oldest data decides: a widget with both
        // command and network sources refetches when either goes stale.
        let maxAge = Double((refreshMinutes ?? doc.spec.effectiveRefreshMinutes) * 60 - 60)
        let oldestFetch = [commandResults?.fetchedAt, urlCache?.fetchedAt].compactMap { $0 }.min()
        let fresh = cached.flatMap { c in
            guard let oldestFetch else { return false }
            return Date().timeIntervalSince(oldestFetch) < maxAge && doc.spec.dataSources.allSatisfy { c.values[$0.id] != nil }
        } ?? false
        let refreshRequested = store.consumeRefreshRequest(id)
        if fetch, refreshRequested || !fresh, !doc.spec.dataSources.isEmpty || hasImages(doc.spec) {
            ctx = await resolver.resolve(doc.spec, storedState: store.loadState(id), parameters: instance.parameterValues)
                .merged(withFallback: cached)
            store.saveCache(ctx, for: id)
        } else if fetch, doc.spec.dataSources.contains(where: { $0.isScript }) {
            // Data is fresh; re-run the script sources so a button click's new state shows.
            ctx = await resolver.rerunScripts(doc.spec, context: store.context(ctx, for: instance))
            store.saveCache(ctx, for: id)
        }
        ctx = store.context(ctx, for: instance)
        // A script turns the data into layouts on every refresh.
        guard doc.spec.hasScript else { return SpecEntry(date: .now, document: doc, context: ctx, instanceID: id) }
        let rendered = await resolver.render(doc.spec, context: ctx)
        if let error = rendered.context.errors[ScriptEngine.errorKey] {
            log.error("Script failed for \(doc.spec.name, privacy: .public): \(error, privacy: .public)")
        }
        var shown = doc
        shown.spec = rendered.spec
        return SpecEntry(date: .now, document: shown, context: rendered.context, instanceID: id)
    }

    private static func hasImages(_ spec: WidgetSpec) -> Bool {
        !spec.imageURLTemplates.isEmpty
    }
}

// MARK: - Live widgets

/// Configuration for the live widget kind: only widgets with `liveSeconds` are offered.
struct SelectLiveWidgetIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Choose Live Widget"
    static let description = IntentDescription("Pick a WidgetForge widget that updates every few seconds while the app is open.")

    @Parameter(title: "Widget", optionsProvider: LiveWidgetOptions())
    var widget: WidgetSpecEntity?
}

struct LiveWidgetOptions: DynamicOptionsProvider {
    func results() async throws -> [WidgetSpecEntity] {
        SpecStore().instances().filter { $0.spec.effectiveLiveSeconds != nil }.map(WidgetSpecEntity.init)
    }
}

/// Reloaded every second or so by the app (`ChronoReloader`) for its live widgets only, so the
/// regular widgets on the desktop don't redraw with them. Without the app it falls back to the
/// spec's refresh interval and shows the last command output.
struct LiveSpecProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> SpecEntry { .gallery }

    func snapshot(for configuration: SelectLiveWidgetIntent, in context: Context) async -> SpecEntry {
        if context.isPreview { return .gallery }
        return await entry(configuration)
    }

    func timeline(for configuration: SelectLiveWidgetIntent, in context: Context) async -> Timeline<SpecEntry> {
        let entry = await entry(configuration)
        log.debug("timeline for \(entry.document?.spec.name ?? "-", privacy: .public) (live)")
        let minutes = entry.document?.spec.effectiveRefreshMinutes ?? 60
        return Timeline(entries: [entry], policy: .after(Date().addingTimeInterval(TimeInterval(minutes * 60))))
    }

    private func entry(_ configuration: SelectLiveWidgetIntent) async -> SpecEntry {
        await SpecProvider.entry(widgetID: configuration.widget?.id, fetch: true) { store in
            store.list().first { $0.spec.effectiveLiveSeconds != nil }
        }
    }
}

// MARK: - View

struct SpecWidgetView: View {
    let entry: SpecEntry
    @Environment(\.widgetFamily) private var family

    private var kind: WidgetFamilyKind {
        switch family {
        case .systemSmall: .small
        case .systemLarge: .large
        case .systemExtraLarge: .extraLarge
        default: .medium
        }
    }

    /// Why a spec produced no layout: the script's error, else a failed data source.
    private var problem: String? {
        let errors = entry.context.errors
        if let script = errors[ScriptEngine.errorKey] { return "Script error: \(script)" }
        return errors.sorted { $0.key < $1.key }.first.map { "'\($0.key)' failed: \($0.value)" }
    }

    var body: some View {
        if entry.isGalleryPreview {
            GalleryPreview(family: kind)
                .containerBackground(for: .widget) { GalleryPreview.background }
        } else if let doc = entry.document, let layout = doc.spec.layout(for: kind) {
            SpecContentView(layout: layout, context: entry.context)
                .environment(\.specActionButton, SpecActionButtonMaker { action, label in
                    AnyView(Button(intent: WidgetActionIntent(widgetID: entry.instanceID ?? doc.id, action: action)) { label }.buttonStyle(.plain))
                })
                .environment(\.specLinkButton, SpecLinkButtonMaker { url, label in
                    AnyView(Button(intent: OpenLinkIntent(url: url)) { label }.buttonStyle(.plain))
                })
                .containerBackground(for: .widget) { SpecBackgroundView(doc.spec.background, context: entry.context) }
        } else if let doc = entry.document, let problem {
            // Say why instead of a generic message: usually a script that threw.
            VStack(alignment: .leading, spacing: 4) {
                Label(doc.spec.name, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                Text(problem)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(8)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .containerBackground(.fill.tertiary, for: .widget)
        } else {
            VStack(spacing: 6) {
                Image(systemName: "wand.and.stars").font(.title2)
                Text(entry.document == nil ? "Open WidgetForge to design a widget" : "This widget has no layout")
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            }
            .containerBackground(.fill.tertiary, for: .widget)
        }
    }
}

/// A generic preview for the widget gallery: a hint of the kinds of widgets an AI can design here.
struct GalleryPreview: View {
    let family: WidgetFamilyKind

    static let background = LinearGradient(
        colors: [Color(red: 0.36, green: 0.27, blue: 0.95), Color(red: 0.62, green: 0.25, blue: 0.85), Color(red: 0.95, green: 0.38, blue: 0.55)],
        startPoint: .topLeading, endPoint: .bottomTrailing
    )

    private struct Sample: Identifiable {
        let symbol: String
        let title: String
        let value: String
        var id: String { title }
    }

    private let samples = [
        Sample(symbol: "chart.line.uptrend.xyaxis", title: "Prices", value: "+2.4%"),
        Sample(symbol: "cloud.sun.fill", title: "Weather", value: "21°"),
        Sample(symbol: "hourglass", title: "Countdown", value: "15 days"),
        Sample(symbol: "newspaper.fill", title: "Headlines", value: "Top 5"),
        Sample(symbol: "gauge.with.dots.needle.50percent", title: "Stats", value: "72%"),
        Sample(symbol: "terminal.fill", title: "Your CLI", value: "JSON"),
    ]

    var body: some View {
        switch family {
        case .small:
            VStack(alignment: .leading, spacing: 0) {
                badge
                Spacer(minLength: 0)
                title
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .medium:
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 0) {
                    badge
                    Spacer(minLength: 0)
                    title
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                grid(Array(samples.prefix(4)), columns: 2)
                    .frame(maxWidth: .infinity)
            }
        case .large, .extraLarge:
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    badge
                    title
                }
                grid(family == .large ? Array(samples.prefix(4)) : samples, columns: family == .large ? 2 : 3)
            }
        }
    }

    private var badge: some View {
        Image(systemName: "wand.and.stars")
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 36, height: 36)
            .background(.white.opacity(0.2), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var title: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("WidgetForge")
                .font(.system(size: 16, weight: .bold, design: .rounded))
            Text("Any widget, designed by your AI")
                .font(.system(size: 11, weight: .medium))
                .opacity(0.8)
                .lineLimit(2)
        }
        .foregroundStyle(.white)
    }

    private func grid(_ items: [Sample], columns: Int) -> some View {
        Grid(horizontalSpacing: 8, verticalSpacing: 8) {
            ForEach(0..<((items.count + columns - 1) / columns), id: \.self) { row in
                GridRow {
                    ForEach(items[(row * columns)..<min(items.count, (row + 1) * columns)]) { tile($0) }
                }
            }
        }
    }

    private func tile(_ sample: Sample) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Image(systemName: sample.symbol)
                .font(.system(size: 13, weight: .semibold))
            Spacer(minLength: 0)
            Text(sample.value)
                .font(.system(size: 14, weight: .bold, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(sample.title)
                .font(.system(size: 9, weight: .medium))
                .opacity(0.75)
                .lineLimit(1)
        }
        .foregroundStyle(.white)
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

struct WidgetForgeWidget: Widget {
    static let kind = "WidgetForgeWidget"

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: Self.kind, intent: SelectWidgetIntent.self, provider: SpecProvider()) { entry in
            SpecWidgetView(entry: entry)
        }
        .configurationDisplayName("WidgetForge")
        .description("A widget your AI assistant designed in WidgetForge.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge])
    }
}

struct WidgetForgeLiveWidget: Widget {
    static let kind = "WidgetForgeLiveWidget"

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: Self.kind, intent: SelectLiveWidgetIntent.self, provider: LiveSpecProvider()) { entry in
            SpecWidgetView(entry: entry)
        }
        .configurationDisplayName("WidgetForge Live")
        .description("A WidgetForge widget that updates every few seconds while the app is open, such as free RAM.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge])
    }
}

@main
struct WidgetForgeBundle: WidgetBundle {
    init() {
        // Capture this build's identity before a rebuild can replace the binary on disk.
        _ = BuildStamp.launched
    }

    var body: some Widget {
        WidgetForgeWidget()
        WidgetForgeLiveWidget()
    }
}
