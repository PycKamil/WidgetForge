import AppKit
import ImageIO
import SwiftUI
import WidgetForgeKit

// MARK: - Editor

/// A widget on a desktop-like canvas, with its versions, details and JSON in the inspector.
/// Design changes come from the AI client; the inspector can restore an earlier version.
struct EditorView: View {
    @Environment(AppModel.self) private var model
    let document: WidgetDocument

    @State private var family: WidgetFamilyKind
    @State private var context: DataContext?
    /// The spec as drawn: with the layouts its script produced from `context`.
    @State private var rendered: ScriptEngine.Output?
    @State private var isLoading = false

    @State private var previewRendered: ScriptEngine.Output?

    @AppStorage("showInspector") private var showInspector = true
    @AppStorage("previewAppearance") private var appearance: PreviewAppearance = .system
    @AppStorage("inspectorTab") private var inspectorTab: InspectorTab = .versions

    /// A version picked in the inspector, shown on the canvas until restored or dismissed.
    private var previewVersion: WidgetVersion? { model.previewVersion }

    /// The widget, or the variant picked in the toolbar or the Details pane.
    private var instance: WidgetInstance {
        WidgetInstance(document: document, variant: document.variants.first { $0.id == model.previewVariantID })
    }

    /// Reloads when the design or the shown variant (or its values) change.
    private struct LoadKey: Hashable {
        var spec: WidgetSpec
        var variant: WidgetVariant?
    }

    init(document: WidgetDocument) {
        self.document = document
        _family = State(initialValue: Self.preferredFamily(in: Self.previewFamilies(of: document.spec)))
    }

    /// The sizes the spec on the canvas defines (an older version may define others), in picker order.
    private var families: [WidgetFamilyKind] {
        Self.previewFamilies(of: previewVersion?.spec ?? document.spec)
    }

    /// A spec with no layouts yet offers every size, so the picker is never empty.
    private static func previewFamilies(of spec: WidgetSpec) -> [WidgetFamilyKind] {
        let supported = spec.supportedFamilies
        return supported.isEmpty ? WidgetFamilyKind.allCases : supported
    }

    private static func preferredFamily(in families: [WidgetFamilyKind]) -> WidgetFamilyKind {
        families.contains(.medium) ? .medium : (families.first ?? .medium)
    }

    var body: some View {
        WidgetCanvas(
            document: document,
            instanceID: instance.id,
            family: family,
            output: previewVersion == nil ? rendered : previewRendered,
            previewVersion: previewVersion,
            onCancelPreview: { withAnimation(.snappy) { model.previewVersion = nil } },
            onRestorePreview: restorePreview
        )
        .safeAreaInset(edge: .top, spacing: 0) {
            CommandApprovalBanner(document: document) { await loadData(force: true) }
        }
        .navigationTitle(document.spec.name)
        .navigationSubtitle(document.spec.summary)
        .toolbar { toolbar }
        .task(id: LoadKey(spec: document.spec, variant: instance.variant)) { await loadData() }
        // Another variant's data: start from its cache, not the previous one's.
        .onChange(of: instance.id) { context = nil }
        // Keep the picked size valid when the spec's sizes change (an AI update, or looking at a version).
        .onChange(of: families) {
            if !families.contains(family) {
                withAnimation(.spring(duration: 0.4, bounce: 0.18)) { family = Self.preferredFamily(in: families) }
            }
        }
        .onChange(of: model.stateRevision) { Task { await applyState() } }
        .task(id: previewVersion?.id) { await renderPreviewVersion() }
        .onReceive(NotificationCenter.default.publisher(for: .reloadWidgetData)) { _ in
            Task { await loadData(force: true) }
        }
        .onExitCommand { if previewVersion != nil { withAnimation(.snappy) { model.previewVersion = nil } } }
        .alert("Something went wrong", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if !document.variants.isEmpty {
            ToolbarItem(placement: .navigation) {
                Picker("Variant", selection: Binding(
                    get: { instance.variant?.id },
                    set: { model.previewVariantID = $0 }
                )) {
                    Text("Default").tag(UUID?.none)
                    Divider()
                    ForEach(document.variants) { Text($0.name).tag(Optional($0.id)) }
                }
                .help("Preview the widget with a variant's settings")
            }
        }
        ToolbarItem(placement: .principal) {
            Picker("Size", selection: $family.animation(.spring(duration: 0.4, bounce: 0.18))) {
                ForEach(families) { f in
                    Text(f.shortName).tag(f)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .help(families.count == WidgetFamilyKind.allCases.count ? "Preview size" : "Preview size (this widget defines \(families.map(\.shortName).joined(separator: ", ")))")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Menu {
                Picker("Appearance", selection: $appearance) {
                    ForEach(PreviewAppearance.allCases) { Label($0.title, systemImage: $0.symbol).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                Label("Appearance", systemImage: appearance.symbol)
            }
            .menuIndicator(.hidden)
            .help("Preview appearance: \(appearance.title)")

            Button {
                Task { await loadData(force: true) }
            } label: {
                if isLoading {
                    ProgressView().controlSize(.small).frame(width: 16, height: 16)
                } else {
                    Label("Reload Data", systemImage: "arrow.clockwise")
                }
            }
            .help("Fetch fresh data (⌘R)")
            .disabled(isLoading)

            Menu {
                Button("Copy Spec JSON") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(Self.encode(document.spec), forType: .string)
                }
                Button("Show Versions") { reveal(.versions) }
                Button("Edit JSON") { reveal(.json) }
                Divider()
                Button("Delete Widget…", role: .destructive) { model.pendingDeletion = document }
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
            .menuIndicator(.hidden)
            .help("More actions")

            Button {
                withAnimation(.snappy) { showInspector.toggle() }
            } label: {
                Label("Inspector", systemImage: "sidebar.trailing")
            }
            .help(showInspector ? "Hide Inspector" : "Show Inspector")
        }
    }

    private func reveal(_ tab: InspectorTab) {
        withAnimation(.snappy) {
            inspectorTab = tab
            showInspector = true
        }
    }

    private func restorePreview() {
        if let previewVersion { withAnimation(.snappy) { model.restore(previewVersion, in: document.id) } }
    }

    private func loadData(force: Bool = false) async {
        let instance = instance
        let store = model.store
        if !force, context == nil, let cached = store.loadCache(instance.id) {
            context = cached
            rendered = await model.resolver.render(document.spec, context: store.context(cached, for: instance))
            model.editorOutput = rendered
        }
        isLoading = true
        defer { isLoading = false }
        let fresh = await model.resolver.resolve(document.spec, storedState: store.loadState(instance.id),
                                                 parameters: instance.parameterValues)
        // The user may have picked another variant while this one loaded.
        guard instance.id == self.instance.id else { return }
        model.recordCommandResults(fresh, for: instance)
        var commands = store.loadCommandResults(instance.id)
        if instance.isVariant { commands = commands?.merged(withFallback: store.loadCommandResults(document.id)) ?? store.loadCommandResults(document.id) }
        context = fresh.merged(withFallback: commands).merged(withFallback: context)
        if let context {
            store.saveCache(context, for: instance.id)
            let output = await model.resolver.render(document.spec, context: store.context(context, for: instance))
            withAnimation(.easeOut(duration: 0.2)) { rendered = output }
            model.editorOutput = output
        }
    }

    /// Redraws with the widget's current state, after a button changed it. No refetch.
    private func applyState() async {
        guard let context else { return }
        let withState = model.store.context(context, for: instance)
        let rerun = await model.resolver.rerunScripts(document.spec, context: withState)
        model.store.saveCache(rerun, for: instance.id)
        let output = await model.resolver.render(document.spec, context: rerun)
        withAnimation(.snappy(duration: 0.25)) { rendered = output }
        model.editorOutput = output
    }

    private func renderPreviewVersion() async {
        guard let version = previewVersion else { previewRendered = nil; return }
        var ctx = context ?? .empty
        // An older design may read other data sources than the current one.
        if version.spec.dataSources != document.spec.dataSources {
            ctx = await model.resolver.resolve(version.spec, storedState: model.store.loadState(instance.id),
                                               parameters: instance.parameterValues).merged(withFallback: ctx)
        }
        let output = await model.resolver.render(version.spec, context: ctx)
        guard previewVersion?.id == version.id else { return }
        withAnimation(.easeOut(duration: 0.2)) { previewRendered = output }
    }

    static func encode(_ spec: WidgetSpec) -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? e.encode(spec)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}

extension WidgetFamilyKind {
    var shortName: String {
        switch self {
        case .small: "Small"
        case .medium: "Medium"
        case .large: "Large"
        case .extraLarge: "Extra Large"
        }
    }
}

// MARK: - Canvas

/// The widget at its real size on a desktop-like backdrop, scaled down only when it doesn't fit.
struct WidgetCanvas: View {
    let document: WidgetDocument
    /// The widget's or the previewed variant's id: buttons change its state.
    let instanceID: UUID
    let family: WidgetFamilyKind
    let output: ScriptEngine.Output?
    let previewVersion: WidgetVersion?
    let onCancelPreview: () -> Void
    let onRestorePreview: () -> Void

    @AppStorage("previewOnWallpaper") private var onWallpaper = true
    @AppStorage("previewAppearance") private var appearance: PreviewAppearance = .system
    @Environment(AppModel.self) private var model
    @State private var wallpaper: NSImage?

    var body: some View {
        GeometryReader { geo in
            let size = family.previewSize
            let inset: CGFloat = 64
            let scale = min(1, (geo.size.width - inset * 2) / size.width, (geo.size.height - inset * 2 - 60) / size.height)

            ZStack {
                CanvasBackdrop(wallpaper: onWallpaper ? wallpaper : nil)

                VStack(spacing: 18) {
                    Spacer(minLength: 0)
                    ZStack {
                        if let output {
                            SpecPreview(spec: output.spec, family: family, context: output.context,
                                        showsBackground: appearance != .tinted)
                                .modifier(AppearanceStyle(appearance: appearance))
                                // Buttons work in the preview, but not on an old version being looked at.
                                .environment(\.specActionButton, previewVersion == nil ? buttonMaker : nil)
                                .transition(.opacity)
                        } else {
                            LoadingPlaceholder(size: size)
                        }
                    }
                    .frame(width: size.width, height: size.height)
                    .shadow(color: .black.opacity(0.22), radius: 18, y: 8)
                    .shadow(color: .black.opacity(0.10), radius: 2, y: 1)
                    .scaleEffect(max(scale, 0.3))
                    .frame(width: size.width * max(scale, 0.3), height: size.height * max(scale, 0.3))
                    .id(family)
                    .transition(.scale(scale: 0.94).combined(with: .opacity))

                    sizeCaption
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .overlay(alignment: .bottom) {
                if let previewVersion {
                    VersionPreviewBar(version: previewVersion, onCancel: onCancelPreview, onRestore: onRestorePreview)
                        .padding(16)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if previewVersion == nil, wallpaper != nil {
                    Toggle(isOn: $onWallpaper.animation(.easeInOut(duration: 0.25))) {
                        Image(systemName: "photo")
                    }
                    .toggleStyle(.button)
                    .buttonStyle(.borderless)
                    .padding(8)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .help(onWallpaper ? "Show on a plain background" : "Show on your desktop wallpaper")
                    .padding(14)
                }
            }
        }
        .animation(.snappy, value: previewVersion?.id)
        .task { wallpaper = await CanvasBackdrop.loadWallpaper() }
    }

    private var buttonMaker: SpecActionButtonMaker {
        let model = model, id = instanceID
        return SpecActionButtonMaker { action, label in
            AnyView(Button { model.perform(action, for: id) } label: { label }.buttonStyle(.plain))
        }
    }

    private var sizeCaption: some View {
        let supported = (output?.spec ?? document.spec).supportedFamilies
        let text: String = if supported.contains(family) || supported.isEmpty {
            "\(family.displayName) · \(Int(family.previewSize.width)) × \(Int(family.previewSize.height)) pt"
                + (appearance == .tinted ? " · tinted style (approximation)" : "")
        } else {
            "No \(family.displayName) layout yet. The desktop shows the nearest size instead."
        }
        return Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(.regularMaterial, in: Capsule())
            .contentTransition(.opacity)
    }
}

/// The user's desktop wallpaper (so the widget is seen where it will live), or a quiet backdrop.
struct CanvasBackdrop: View {
    let wallpaper: NSImage?

    var body: some View {
        ZStack {
            Color(nsColor: .underPageBackgroundColor)
            DotGrid().opacity(wallpaper == nil ? 1 : 0)
            if let wallpaper {
                // In an overlay so the aspect-filled image can't grow the canvas.
                Color.clear
                    .overlay {
                        Image(nsImage: wallpaper)
                            .resizable()
                            .scaledToFill()
                    }
                    .clipped()
                    .transition(.opacity)
            }
        }
    }

    /// The main screen's wallpaper, downsampled so huge HEICs stay cheap.
    static func loadWallpaper() async -> NSImage? {
        guard let screen = NSScreen.main, let url = NSWorkspace.shared.desktopImageURL(for: screen) else { return nil }
        // Reading these would make macOS ask the user for folder access; not worth it for a backdrop.
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let protected = ["Desktop", "Documents", "Downloads", "Library/Mobile Documents"].map { "\(home)/\($0)/" }
        if protected.contains(where: url.path.hasPrefix) { return nil }
        return await Task.detached(priority: .utility) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 2000,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }.value
    }
}

struct DotGrid: View {
    var body: some View {
        Canvas { ctx, size in
            let step: CGFloat = 18
            var y: CGFloat = step / 2
            while y < size.height {
                var x: CGFloat = step / 2
                while x < size.width {
                    ctx.fill(Path(ellipseIn: CGRect(x: x - 0.75, y: y - 0.75, width: 1.5, height: 1.5)), with: .color(.secondary.opacity(0.35)))
                    x += step
                }
                y += step
            }
        }
    }
}

struct LoadingPlaceholder: View {
    let size: CGSize
    @State private var phase = false

    var body: some View {
        RoundedRectangle(cornerRadius: 22, style: .continuous)
            .fill(.regularMaterial)
            .overlay {
                LinearGradient(colors: [.clear, .white.opacity(0.18), .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: size.width * 0.6)
                    .offset(x: phase ? size.width : -size.width)
                    .animation(.easeInOut(duration: 1.3).repeatForever(autoreverses: false), value: phase)
            }
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .onAppear { phase = true }
    }
}

/// Floats over the canvas while an older version is being looked at.
struct VersionPreviewBar: View {
    let version: WidgetVersion
    let onCancel: () -> Void
    let onRestore: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.title3)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 1) {
                Text("Version from \(version.createdAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.callout.weight(.semibold))
                if let note = version.note {
                    Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 12)
            Button("Cancel", action: onCancel)
                .keyboardShortcut(.cancelAction)
            Button("Restore This Version", action: onRestore)
                .keyboardShortcut(.defaultAction)
        }
        .controlSize(.large)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: 620)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.separator.opacity(0.6)))
        .shadow(color: .black.opacity(0.15), radius: 16, y: 6)
    }
}

// MARK: - Appearance

/// How the canvas draws the widget: as macOS would in light or dark mode, or tinted
/// (the monochrome style desktop widgets take while other windows are in front).
enum PreviewAppearance: String, CaseIterable, Identifiable {
    case system, light, dark, tinted
    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: "Match System"
        case .light: "Light"
        case .dark: "Dark"
        case .tinted: "Tinted Desktop"
        }
    }
    var symbol: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max"
        case .dark: "moon"
        case .tinted: "camera.filters"
        }
    }
}

/// An approximation of macOS's tinted widget style: no background, desaturated content.
struct AppearanceStyle: ViewModifier {
    let appearance: PreviewAppearance

    func body(content: Content) -> some View {
        switch appearance {
        case .system: content
        case .light: content.environment(\.colorScheme, .light)
        case .dark: content.environment(\.colorScheme, .dark)
        case .tinted: content.environment(\.colorScheme, .dark).grayscale(1).opacity(0.92)
        }
    }
}

// MARK: - Inspector

enum InspectorTab: String, CaseIterable, Identifiable {
    case health, versions, details, json
    var id: String { rawValue }
    var title: String {
        switch self {
        case .health: "Health"
        case .versions: "Versions"
        case .details: "Details"
        case .json: "JSON"
        }
    }
}

struct InspectorView: View {
    @Environment(AppModel.self) private var model
    let document: WidgetDocument
    @Binding var tab: InspectorTab

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                ForEach(InspectorTab.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            Group {
                switch tab {
                case .health:
                    HealthPane(document: document, context: model.editorOutput?.context)
                case .versions:
                    VersionsList(document: document, previewVersion: $model.previewVersion) { version in
                        withAnimation(.snappy) { model.restore(version, in: document.id) }
                    }
                case .details:
                    DetailsPane(document: document, rendered: model.editorOutput)
                case .json:
                    JSONPane(document: document)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Per-source refresh status for the widget instance currently shown on the canvas.
struct HealthPane: View {
    let document: WidgetDocument
    let context: DataContext?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Data source health")
                    .font(.headline)
                Spacer()
                Button {
                    NotificationCenter.default.post(name: .reloadWidgetData, object: nil)
                } label: {
                    Label("Retry", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
                .disabled(document.spec.dataSources.isEmpty)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            if document.spec.dataSources.isEmpty {
                ContentUnavailableView("No Data Sources", systemImage: "tray", description: Text("This widget does not fetch external or local data."))
            } else {
                List {
                    ForEach(document.spec.dataSources) { source in
                        SourceHealthRow(source: source, health: context?.sourceHealth[source.id], hasCachedValue: context?.values[source.id] != nil)
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
            }
        }
    }
}

private struct SourceHealthRow: View {
    let source: DataSource
    let health: DataSourceHealth?
    let hasCachedValue: Bool

    private var isFailed: Bool {
        guard let errorAt = health?.lastErrorAt else { return false }
        guard let successAt = health?.lastSuccessAt else { return true }
        return errorAt > successAt
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Label(source.id, systemImage: source.isCommand ? "terminal" : (source.isScript ? "curlybraces" : "network"))
                    .font(.callout.weight(.medium))
                Spacer(minLength: 4)
                Label(status, systemImage: statusIcon)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(isFailed ? .red : (health?.lastSuccessAt == nil ? .secondary : .green))
            }

            if let successAt = health?.lastSuccessAt {
                LabeledContent("Last success") {
                    Text(successAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Cached data") {
                    Text(hasCachedValue ? successAt.formatted(.relative(presentation: .named)) : "No cached value")
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("No successful refresh yet")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let error = health?.lastError, let errorAt = health?.lastErrorAt {
                VStack(alignment: .leading, spacing: 2) {
                    Text(isFailed ? "Latest refresh failed" : "Previous error")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(isFailed ? .red : .secondary)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Text(errorAt, format: .relative(presentation: .named))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, 5)
    }

    private var status: String {
        if isFailed { return hasCachedValue ? "Using cached data" : "Failed" }
        if health?.lastSuccessAt != nil { return "Healthy" }
        return "Not refreshed"
    }

    private var statusIcon: String {
        if isFailed { return hasCachedValue ? "clock.arrow.circlepath" : "exclamationmark.triangle.fill" }
        return health?.lastSuccessAt == nil ? "minus.circle" : "checkmark.circle.fill"
    }
}

/// Every saved design of the widget, newest first, grouped by day.
struct VersionsList: View {
    @Environment(AppModel.self) private var model
    let document: WidgetDocument
    @Binding var previewVersion: WidgetVersion?
    let onRestore: (WidgetVersion) -> Void

    @State private var versions: [WidgetVersion] = []
    @State private var hovered: UUID?

    var body: some View {
        let currentID = versions.first { $0.spec == document.spec }?.id

        Group {
            if versions.isEmpty {
                ContentUnavailableView {
                    Label("No Earlier Versions", systemImage: "clock.arrow.circlepath")
                } description: {
                    Text("Each time your AI client changes this widget, the new design is saved here, so you can go back to it.")
                }
            } else {
                List(selection: Binding(
                    get: { previewVersion?.id ?? currentID },
                    set: { id in
                        withAnimation(.snappy) {
                            previewVersion = id == currentID ? nil : versions.first { $0.id == id }
                        }
                    }
                )) {
                    ForEach(groupedByDay, id: \.day) { group in
                        Section(group.title) {
                            ForEach(group.versions) { version in
                                VersionRow(
                                    version: version,
                                    isCurrent: version.id == currentID,
                                    isHovered: hovered == version.id,
                                    onRestore: { onRestore(version) }
                                )
                                .tag(version.id)
                                .onHover { inside in hovered = inside ? version.id : (hovered == version.id ? nil : hovered) }
                                .contextMenu {
                                    if version.id != currentID {
                                        Button("Preview") { withAnimation(.snappy) { previewVersion = version } }
                                        Button("Restore This Version") { onRestore(version) }
                                        Divider()
                                    }
                                    Button("Copy Spec JSON") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(EditorView.encode(version.spec), forType: .string)
                                    }
                                }
                            }
                        }
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .animation(.snappy, value: versions.map(\.id))
            }
        }
        .task(id: document.updatedAt) { versions = model.versions(of: document.id) }
    }

    private struct DayGroup { var day: Date; var title: String; var versions: [WidgetVersion] }

    private var groupedByDay: [DayGroup] {
        let cal = Calendar.current
        var groups: [DayGroup] = []
        for v in versions {
            let day = cal.startOfDay(for: v.createdAt)
            if groups.last?.day == day {
                groups[groups.count - 1].versions.append(v)
            } else {
                let title = cal.isDateInToday(day) ? "Today"
                    : cal.isDateInYesterday(day) ? "Yesterday"
                    : day.formatted(.dateTime.weekday(.wide).month().day())
                groups.append(DayGroup(day: day, title: title, versions: [v]))
            }
        }
        return groups
    }
}

struct VersionRow: View {
    let version: WidgetVersion
    let isCurrent: Bool
    let isHovered: Bool
    let onRestore: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(version.createdAt, format: .dateTime.hour().minute())
                        .font(.body.monospacedDigit().weight(.medium))
                    if isCurrent {
                        Text("Current")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(.tint.opacity(0.18), in: Capsule())
                            .foregroundStyle(.tint)
                    }
                }
                Text(version.note ?? "Design update")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !isCurrent {
                Button("Restore", action: onRestore)
                    .controlSize(.small)
                    .opacity(isHovered ? 1 : 0)
                    .animation(.easeOut(duration: 0.12), value: isHovered)
                    .help("Make this the widget's design again")
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

/// What the widget is made of: sizes, refresh, data sources and any data problems.
struct DetailsPane: View {
    @Environment(AppModel.self) private var model
    let document: WidgetDocument
    let rendered: ScriptEngine.Output?

    /// Choices for `liveSeconds`; 0 is off.
    private static let liveChoices = [0, 1, 2, 5, 10, 30, 60]

    private var isLive: Bool { document.spec.effectiveLiveSeconds != nil }
    private var widgetTypeName: String { isLive ? "WidgetForge Live" : "WidgetForge" }

    /// Saves `seconds` as the widget's live interval, as a new version.
    private func setLive(_ seconds: Int) {
        guard seconds != document.spec.liveSeconds else { return }
        var doc = document
        doc.spec.liveSeconds = seconds
        model.saveEdited(doc, note: seconds == 0 ? "Turned off live updates" : "Live updates every \(seconds) s")
    }

    var body: some View {
        Form {
            Section {
                if !document.spec.summary.isEmpty {
                    Text(document.spec.summary)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                LabeledContent("Sizes") {
                    Text(document.spec.supportedFamilies.map(\.shortName).joined(separator: ", ").nonEmpty ?? "None")
                }
                if document.spec.dataSources.contains(where: \.isCommand) {
                    Picker(selection: Binding(get: { document.spec.liveSeconds }, set: setLive)) {
                        ForEach(Self.liveChoices, id: \.self) { seconds in
                            Text(seconds == 0 ? "Off" : "Every \(seconds == 1 ? "second" : "\(seconds) seconds")").tag(seconds)
                        }
                        if !Self.liveChoices.contains(document.spec.liveSeconds) {
                            Text("Every \(document.spec.liveSeconds) seconds").tag(document.spec.liveSeconds)
                        }
                    } label: {
                        Text("Live updates")
                        Text("Re-runs the commands while WidgetForge is open. Place it as “WidgetForge Live” on the desktop.")
                    }
                }
                LabeledContent("Refreshes", value: isLive
                    ? "Every \(document.spec.effectiveLiveSeconds!) s while the app is open, otherwise \(Self.interval(document.spec.effectiveRefreshMinutes).lowercased())"
                    : Self.interval(document.spec.effectiveRefreshMinutes))
                LabeledContent("Created", value: document.createdAt.formatted(date: .abbreviated, time: .shortened))
                LabeledContent("Updated", value: document.updatedAt.formatted(date: .abbreviated, time: .shortened))
                if let fetched = rendered?.context.fetchedAt {
                    LabeledContent("Data fetched") {
                        Text(fetched, format: .relative(presentation: .named))
                    }
                }
                if document.spec.hasScript {
                    LabeledContent("Script", value: "JavaScript")
                }
            }

            if !document.spec.parameters.isEmpty {
                VariantsSection(document: document)
            }

            if !document.spec.dataSources.isEmpty {
                Section("Data Sources") {
                    ForEach(document.spec.dataSources) { source in
                        VStack(alignment: .leading, spacing: 3) {
                            Label(source.id, systemImage: source.isCommand ? "terminal" : (source.isScript ? "curlybraces" : "network"))
                                .font(.callout.weight(.medium))
                            Text(source.isScript ? source.script : (source.isCommand ? source.command : source.url))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                                .textSelection(.enabled)
                            if let error = rendered?.context.errors[source.id] {
                                Label(error, systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.red)
                                    .textSelection(.enabled)
                            }
                            if !source.secretNames.isEmpty {
                                HStack(spacing: 4) {
                                    Label("Uses \(source.secretNames.joined(separator: ", "))", systemImage: "key")
                                    SettingsLink { Text("Secrets…") }
                                        .buttonStyle(.link)
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            if let scriptError = rendered?.context.errors[ScriptEngine.errorKey] {
                Section("Script Problem") {
                    Text(scriptError)
                        .font(.caption.monospaced())
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }

            Section("On Your Desktop") {
                Text("Right-click the desktop → Edit Widgets → \(widgetTypeName). Then right-click the widget → Edit “\(widgetTypeName)” to choose \(document.spec.name)\(document.variants.isEmpty ? "" : " or one of its variants, such as “\(WidgetInstance(document: document, variant: document.variants[0]).displayName)”").")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("To change the design, ask your AI client, e.g. “make the title in my \(document.spec.name) widget bigger”.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    static func interval(_ minutes: Int) -> String {
        "Every " + Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .wide))
    }
}

// MARK: - Variants

/// The widget's variants: each a name plus values for the spec's parameters, offered on the
/// desktop as “Widget · Name”.
struct VariantsSection: View {
    @Environment(AppModel.self) private var model
    let document: WidgetDocument
    @State private var expanded: UUID?

    var body: some View {
        Section {
            ForEach(document.variants) { variant in
                VariantEditor(document: document, variant: variant, isExpanded: Binding(
                    get: { expanded == variant.id },
                    set: { open in
                        withAnimation(.snappy) { expanded = open ? variant.id : nil }
                        if open { model.previewVariantID = variant.id }
                    }
                ))
            }
            Button {
                let variant = WidgetVariant(name: model.newVariantName(for: document))
                model.saveVariant(variant, in: document)
                model.previewVariantID = variant.id
                withAnimation(.snappy) { expanded = variant.id }
            } label: {
                Label("Add Variant", systemImage: "plus")
            }
            .buttonStyle(.borderless)
        } header: {
            Text("Variants")
        } footer: {
            Text(document.variants.isEmpty
                 ? "Place \(document.spec.name) several times with different settings, such as another \(document.spec.parameters[0].label.lowercased()). Each variant appears in the desktop's widget picker."
                 : "Each variant appears in the desktop's widget picker as “\(document.spec.name) · Name” and keeps its own data.")
                .foregroundStyle(.secondary)
        }
    }
}

/// One variant's name and values. Edits apply with Save, so typing doesn't refetch on every key.
struct VariantEditor: View {
    @Environment(AppModel.self) private var model
    let document: WidgetDocument
    let variant: WidgetVariant
    @Binding var isExpanded: Bool

    @State private var name = ""
    @State private var values: [String: JSONValue] = [:]
    @State private var confirmDelete = false

    private var parameters: [WidgetParameter] { document.spec.parameters }

    /// What would be saved: only values that differ from the defaults, so a variant follows the
    /// widget's defaults for everything it doesn't set.
    private var draft: WidgetVariant {
        var out = variant
        out.name = name.trimmingCharacters(in: .whitespaces)
        out.values = overrides(values)
        return out
    }

    private var isDirty: Bool {
        draft.name != variant.name || draft.values != overrides(variant.values)
    }

    /// `values` checked against the parameters, without the ones equal to their defaults.
    private func overrides(_ values: [String: JSONValue]) -> [String: JSONValue] {
        let defaults = document.spec.parameterValues()
        return document.spec.parameterValues(values).filter { defaults[$0.key] != $0.value }
    }

    private var nameProblem: String? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "Give the variant a name." }
        if document.variants.contains(where: { $0.id != variant.id && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return "Another variant has this name."
        }
        return nil
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                TextField("Name", text: $name)
                ForEach(parameters) { field($0) }
                if let nameProblem, isDirty {
                    Text(nameProblem).font(.caption).foregroundStyle(.red)
                }
                HStack {
                    Button("Delete…", role: .destructive) { confirmDelete = true }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.red)
                    Spacer()
                    if isDirty {
                        Button("Revert") { load() }
                        Button("Save") { model.saveVariant(draft, in: document) }
                            .keyboardShortcut(.defaultAction)
                            .disabled(nameProblem != nil)
                    }
                }
                .controlSize(.small)
            }
            .padding(.vertical, 4)
        } label: {
            HStack {
                Text(variant.name)
                Spacer()
                Text(summary)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .onAppear(perform: load)
        .onChange(of: variant) { load() }
        .confirmationDialog("Delete the variant “\(variant.name)”?", isPresented: $confirmDelete) {
            Button("Delete Variant", role: .destructive) {
                if model.previewVariantID == variant.id { model.previewVariantID = nil }
                model.deleteVariant(variant.id, in: document)
            }
        } message: {
            Text("Desktop widgets showing “\(WidgetInstance(document: document, variant: variant).displayName)” go blank.")
        }
    }

    /// The variant's values in one line, e.g. "Kraków · metric".
    private var summary: String {
        let all = document.spec.parameterValues(variant.values)
        return parameters.compactMap { p in
            guard let v = all[p.id] else { return nil }
            if case .bool(let b) = v { return b ? p.label : nil }
            return Self.text(v).nonEmpty
        }.joined(separator: " · ")
    }

    private func load() {
        name = variant.name
        values = document.spec.parameterValues(variant.values)
    }

    @ViewBuilder
    private func field(_ p: WidgetParameter) -> some View {
        switch p.type {
        case .text:
            TextField(p.label, text: Binding(
                get: { Self.text(values[p.id]) },
                set: { values[p.id] = .string($0) }
            ), prompt: p.placeholder.isEmpty ? nil : Text(p.placeholder))
        case .number:
            TextField(p.label, value: Binding(
                get: { values[p.id]?.doubleValue ?? 0 },
                set: { values[p.id] = .number($0) }
            ), format: .number)
        case .choice:
            Picker(p.label, selection: Binding(
                get: { Self.text(values[p.id]) },
                set: { values[p.id] = .string($0) }
            )) {
                ForEach(p.options, id: \.self) { Text($0).tag($0) }
            }
        case .toggle:
            Toggle(p.label, isOn: Binding(
                get: { if case .bool(let b)? = values[p.id] { b } else { false } },
                set: { values[p.id] = .bool($0) }
            ))
        }
    }

    private static func text(_ value: JSONValue?) -> String {
        switch value {
        case .string(let s)?: s
        case .number(let n)?: n.rounded() == n ? String(Int64(n)) : String(n)
        case .bool(let b)?: b ? "true" : "false"
        default: ""
        }
    }
}

/// Hand-edit the spec. Applying saves a new version.
struct JSONPane: View {
    @Environment(AppModel.self) private var model
    let document: WidgetDocument
    @State private var text = ""
    @State private var error: String?

    private var isDirty: Bool { text != EditorView.encode(document.spec) }

    var body: some View {
        VStack(spacing: 0) {
            TextEditor(text: $text)
                .font(.system(size: 11, design: .monospaced))
                .scrollContentBackground(.hidden)
                .autocorrectionDisabled()
                .padding(8)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(3)
                        .transition(.opacity)
                }
                HStack {
                    Text(isDirty ? "Edited" : "Saving creates a new version.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Revert") { text = EditorView.encode(document.spec); error = nil }
                        .disabled(!isDirty)
                    Button("Apply", action: apply)
                        .buttonStyle(.borderedProminent)
                        .disabled(!isDirty)
                }
                .controlSize(.small)
            }
            .padding(12)
        }
        .animation(.snappy, value: error)
        .onAppear { text = EditorView.encode(document.spec) }
        .onChange(of: document.spec) { old, new in
            // Follow outside changes unless the user is mid-edit.
            if text == EditorView.encode(old) { text = EditorView.encode(new) }
        }
    }

    private func apply() {
        do {
            var doc = document
            doc.spec = try JSONDecoder().decode(WidgetSpec.self, from: Data(text.utf8))
            error = nil
            model.saveEdited(doc, note: "Edited JSON in WidgetForge")
            text = EditorView.encode(doc.spec)
        } catch {
            self.error = "Invalid spec: \(error.localizedDescription)"
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

// MARK: - Banners

struct MCPStatusRow: View {
    @Environment(AppModel.self) private var model
    var showsSettingsLink = true

    var body: some View {
        HStack(spacing: 10) {
            StatusDot(state: model.mcpState, enabled: model.mcpEnabled)
            Group {
                switch model.mcpState {
                case .listening:
                    Text("Listening at ") + Text(model.mcpEndpoint).font(.body.monospaced())
                case .failed(let why):
                    Text("Couldn't start: \(why)")
                case .stopped:
                    Text(model.mcpEnabled ? "Starting the MCP server…" : "The MCP server is off.")
                }
            }
            .textSelection(.enabled)
            Spacer()
            if showsSettingsLink {
                SettingsLink { Text("Settings…") }
            }
        }
    }
}

/// Asks before WidgetForge runs a widget's shell commands. Specs can come from an AI client,
/// so nothing runs until the user has seen and allowed the exact command.
struct CommandApprovalBanner: View {
    @Environment(AppModel.self) private var model
    let document: WidgetDocument
    let onApproved: () async -> Void

    var body: some View {
        let pending = model.pendingCommands(for: document)
        if !pending.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: "exclamationmark.shield.fill")
                        .foregroundStyle(.orange)
                        .font(.title3)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("This widget wants to run \(pending.count == 1 ? "a command" : "commands") on your Mac")
                            .font(.headline)
                        Text("It runs with your permissions on every refresh while WidgetForge is open. Allow only commands you recognize.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                }
                ForEach(pending, id: \.self) { command in
                    Text(command)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                HStack {
                    Spacer()
                    Button("Allow") {
                        Task {
                            await model.approveCommands(pending, for: document)
                            await onApproved()
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(14)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.orange.opacity(0.45)))
            .padding(12)
        }
    }
}

/// Shown when the desktop widgets run an older build of the extension than the app, or when
/// the extension isn't serving them at all.
struct StaleExtensionBanner: View {
    @Environment(AppModel.self) private var model
    let problem: ExtensionProblem

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            // No fixedSize here: while the split view measures itself, a vertically fixed
            // paragraph wraps at a tiny width and blows the whole window's content up.
            VStack(alignment: .leading, spacing: 1) {
                Text(problem.title).font(.callout.weight(.semibold))
                Text(problem.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(problem.message)
            if model.isRepairingWidgets {
                ProgressView().controlSize(.small)
            } else {
                Button(buttonTitle) { model.fixWidgetExtension() }
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    private var buttonTitle: String {
        switch problem {
        case .olderBuild: "Restart Widgets"
        case .notServing: "Repair Widgets"
        }
    }
}
