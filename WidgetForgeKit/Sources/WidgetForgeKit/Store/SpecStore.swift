import Foundation
import Security

/// File-based store shared between the host app and the widget extension through
/// an App Group container. Falls back to Application Support when the group is
/// unavailable (CLI, tests, unsigned builds).
public struct SpecStore: Sendable {
    /// The first App Group in this process's signed entitlements, or nil when there is none.
    ///
    /// The group ID is `$(TeamIdentifierPrefix)$(BUNDLE_ID_PREFIX).shared` and the
    /// container directory is named after it verbatim, so it is read from the
    /// entitlements instead of being hard-coded. The app and the widget are signed with
    /// the same value, so both resolve the same container.
    public static let entitledAppGroup: String? = {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "com.apple.security.application-groups" as CFString, nil)
        else { return nil }
        return (value as? [String])?.first
    }()

    public let root: URL

    public init(appGroup: String? = SpecStore.entitledAppGroup) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WidgetForge", isDirectory: true)
        if let appGroup, let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) {
            root = group.appendingPathComponent("WidgetForge", isDirectory: true)
        } else {
            root = support
        }
    }

    public init(root: URL) { self.root = root }

    private var specsDir: URL { root.appendingPathComponent("specs", isDirectory: true) }
    private var cacheDir: URL { root.appendingPathComponent("cache", isDirectory: true) }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    public func list() -> [WidgetDocument] {
        let files = (try? FileManager.default.contentsOfDirectory(at: specsDir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? Self.decoder.decode(WidgetDocument.self, from: Data(contentsOf: $0)) }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    public func load(_ id: UUID) -> WidgetDocument? {
        try? Self.decoder.decode(WidgetDocument.self, from: Data(contentsOf: specURL(id)))
    }

    /// Saves `doc`. When its spec differs from the saved one (or it's new), the new spec is
    /// also kept as a version, so earlier designs can be restored. `note` describes the change;
    /// it defaults to the request the AI client sent with it, if any.
    public func save(_ doc: WidgetDocument, note: String? = nil) throws {
        try FileManager.default.createDirectory(at: specsDir, withIntermediateDirectories: true)
        let previous = load(doc.id)
        var doc = doc
        doc.updatedAt = Date()
        try Self.encoder.encode(doc).write(to: specURL(doc.id), options: .atomic)
        if previous?.spec != doc.spec {
            // A new design may read other data: each variant refetches on its next timeline.
            for variant in doc.variants { requestRefresh(variant.id) }
            let newRequest = doc.prompts.count > (previous?.prompts.count ?? 0) ? doc.prompts.last : nil
            saveVersion(WidgetVersion(createdAt: doc.updatedAt, note: note ?? newRequest, spec: doc.spec), for: doc.id)
        }
    }

    public func delete(_ id: UUID) {
        for variant in load(id)?.variants ?? [] { deleteInstanceData(variant.id) }
        try? FileManager.default.removeItem(at: specURL(id))
        removeCachedData(for: id)
        try? FileManager.default.removeItem(at: versionsDir(id))
        deleteState(id)
    }

    /// Removes the data cache and command output kept under `id` (a widget or a variant).
    public func removeCachedData(for id: UUID) {
        try? FileManager.default.removeItem(at: cacheURL(id))
        try? FileManager.default.removeItem(at: commandsURL(id))
    }

    // MARK: Versions

    /// How many versions are kept per widget; older ones are pruned.
    public static let maxVersions = 60

    /// Saved versions of a widget, newest first.
    public func versions(of id: UUID) -> [WidgetVersion] {
        let files = (try? FileManager.default.contentsOfDirectory(at: versionsDir(id), includingPropertiesForKeys: nil)) ?? []
        // createdAt encodes at second precision, so versions saved in the same second tie;
        // the file name carries the millisecond stamp, which breaks the tie deterministically.
        func stamp(_ url: URL) -> Int {
            Int(url.deletingPathExtension().lastPathComponent.split(separator: "-").first.map(String.init) ?? "") ?? 0
        }
        return files.filter { $0.pathExtension == "json" }
            .compactMap { url in (try? Self.decoder.decode(WidgetVersion.self, from: Data(contentsOf: url))).map { (url: url, version: $0) } }
            .sorted { (stamp($0.url), $0.version.createdAt) > (stamp($1.url), $1.version.createdAt) }
            .map(\.version)
    }

    /// Makes `version` the widget's current spec. The restore is itself recorded as a version.
    @discardableResult
    public func restore(_ version: WidgetVersion, in id: UUID) throws -> WidgetDocument? {
        guard var doc = load(id) else { return nil }
        doc.spec = version.spec
        let when = DateFormatter.localizedString(from: version.createdAt, dateStyle: .medium, timeStyle: .short)
        try save(doc, note: "Restored version from \(when)")
        return load(id)
    }

    private func saveVersion(_ version: WidgetVersion, for id: UUID) {
        let dir = versionsDir(id)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = Int(version.createdAt.timeIntervalSince1970 * 1000)
        try? Self.encoder.encode(version).write(to: dir.appendingPathComponent("\(stamp)-\(version.id.uuidString).json"), options: .atomic)
        let all = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent } ?? []
        for old in all.dropFirst(Self.maxVersions) { try? FileManager.default.removeItem(at: old) }
    }

    private func versionsDir(_ id: UUID) -> URL {
        root.appendingPathComponent("versions", isDirectory: true).appendingPathComponent(id.uuidString, isDirectory: true)
    }

    /// Last successfully fetched data, shown when a refresh fails (offline, rate limits).
    public func saveCache(_ ctx: DataContext, for id: UUID) {
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try? Self.encoder.encode(ctx).write(to: cacheURL(id), options: .atomic)
    }

    public func loadCache(_ id: UUID) -> DataContext? {
        try? Self.decoder.decode(DataContext.self, from: Data(contentsOf: cacheURL(id)))
    }

    /// Latest output of a widget's command data sources, written by the app (which can run
    /// commands) and read by the widget extension (which can't). Kept apart from the general
    /// cache so the two processes never overwrite each other's data.
    public func saveCommandResults(_ values: [String: JSONValue], for id: UUID) {
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        var ctx = DataContext()
        ctx.values = values
        ctx.fetchedAt = Date()
        try? Self.encoder.encode(ctx).write(to: commandsURL(id), options: .atomic)
    }

    /// Saves command output together with source health. Kept apart from the general cache so
    /// the app and widget extension never overwrite each other's data.
    public func saveCommandResults(_ context: DataContext, for id: UUID) {
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try? Self.encoder.encode(context).write(to: commandsURL(id), options: .atomic)
    }

    public func loadCommandResults(_ id: UUID) -> DataContext? {
        try? Self.decoder.decode(DataContext.self, from: Data(contentsOf: commandsURL(id)))
    }

    // MARK: Widget extension build

    /// Written by the widget extension on every timeline request, so the app can tell when
    /// the extension process still runs an older build (it outlives app rebuilds).
    public func saveExtensionStatus(_ status: ExtensionStatus) {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? Self.encoder.encode(status).write(to: extensionStatusURL, options: .atomic)
    }

    public func loadExtensionStatus() -> ExtensionStatus? {
        try? Self.decoder.decode(ExtensionStatus.self, from: Data(contentsOf: extensionStatusURL))
    }

    /// What's wrong with the running widget extension, if anything.
    ///
    /// - Parameters:
    ///   - extensionExecutable: the installed extension binary.
    ///   - runningSince: when the running extension process launched; nil when none runs.
    ///   - grace: how long a freshly launched extension may go without answering a timeline.
    /// - Returns: `.olderBuild` when the process predates the installed binary, `.notServing`
    ///   when it runs the current build but hasn't answered a single timeline request since it
    ///   launched (macOS can't hand it the widget's configuration, usually because of stale
    ///   LaunchServices records), nil when it's fine, idle or not running.
    public func extensionProblem(
        extensionExecutable: URL?, runningSince: Date?, now: Date = Date(), grace: TimeInterval = 60
    ) -> ExtensionProblem? {
        guard let runningSince, let installed = BuildStamp.modificationDate(of: extensionExecutable) else { return nil }
        let status = loadExtensionStatus()
        // ISO-8601 drops sub-second precision; real rebuilds and launches are further apart.
        let reportedByThisProcess = status.map { $0.reportedAt.timeIntervalSince(runningSince) > -2 } ?? false
        if installed.timeIntervalSince(runningSince) > 2 {
            return .olderBuild(running: reportedByThisProcess ? status?.executableModified : nil, installed: installed)
        }
        if reportedByThisProcess, let status {
            return installed.timeIntervalSince(status.executableModified) > 2
                ? .olderBuild(running: status.executableModified, installed: installed)
                : nil
        }
        return now.timeIntervalSince(runningSince) > grace ? .notServing(since: runningSince) : nil
    }

    private var extensionStatusURL: URL { root.appendingPathComponent("extension-status.json") }
    private func commandsURL(_ id: UUID) -> URL { cacheDir.appendingPathComponent("\(id.uuidString).commands.json") }
    private func specURL(_ id: UUID) -> URL { specsDir.appendingPathComponent("\(id.uuidString).json") }
    private func cacheURL(_ id: UUID) -> URL { cacheDir.appendingPathComponent("\(id.uuidString).json") }
}

public extension DataContext {
    /// Merge fresh data over a cached copy: keep cached values for sources that failed.
    func merged(withFallback cached: DataContext?) -> DataContext {
        guard let cached else { return self }
        var out = self
        for (id, value) in cached.values where out.values[id] == nil { out.values[id] = value }
        for (url, data) in cached.images where out.images[url] == nil { out.images[url] = data }
        for (id, health) in cached.sourceHealth {
            out.sourceHealth[id] = out.sourceHealth[id]?.merged(with: health) ?? health
        }
        return out
    }
}

/// A saved spec of a widget, kept so the user can go back to it.
public struct WidgetVersion: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var createdAt: Date
    /// What changed: the AI client's request, or e.g. "Edited JSON".
    public var note: String?
    public var spec: WidgetSpec

    public init(id: UUID = UUID(), createdAt: Date = Date(), note: String? = nil, spec: WidgetSpec) {
        self.id = id
        self.createdAt = createdAt
        self.note = note
        self.spec = spec
    }
}

/// Which build the running widget extension was launched from.
public struct ExtensionStatus: Codable, Hashable, Sendable {
    /// Modification date of the extension's executable when the process launched.
    public var executableModified: Date
    public var reportedAt: Date

    public init(executableModified: Date, reportedAt: Date = Date()) {
        self.executableModified = executableModified
        self.reportedAt = reportedAt
    }
}

/// Why the desktop widgets may not show what the app shows.
public enum ExtensionProblem: Hashable, Sendable {
    /// The extension process launched before the installed binary was built and runs old code.
    /// `running` is that old binary's date when the process reported it.
    case olderBuild(running: Date?, installed: Date)
    /// The extension runs the current build but has answered no timeline request since `since`.
    case notServing(since: Date)

    public var title: String {
        switch self {
        case .olderBuild: "Desktop widgets are running an older build"
        case .notServing: "Desktop widgets aren't updating"
        }
    }

    public var detail: String {
        switch self {
        case .olderBuild: "They may not match the preview until the widget extension restarts."
        case .notServing: "macOS isn't asking the widget extension for content. Repairing re-registers WidgetForge."
        }
    }

    /// The full explanation, for tooltips and AI clients.
    public var message: String {
        switch self {
        case let .olderBuild(running, installed):
            let newer = Self.time(installed)
            let from = running.map { "from \(Self.time($0)); " } ?? ""
            return """
            The desktop widget extension is still running an older build (\(from)the installed one is from \(newer)), \
            so desktop widgets may not match previews. Restart it from the WidgetForge app, or run \
            `pkill -f WidgetForgeWidget.appex`; macOS relaunches it with the current build.
            """
        case let .notServing(since):
            return """
            The desktop widget extension has been running since \(Self.time(since)) but macOS hasn't received any widget \
            content from it, so desktop widgets are blank or frozen. This usually means LaunchServices still has records \
            of other WidgetForge copies (old builds, archives, release builds). Use Repair Widgets in the WidgetForge app.
            """
        }
    }

    private static func time(_ date: Date) -> String {
        DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .short)
    }
}

/// Identifies the build a process runs by its executable's modification date.
public enum BuildStamp {
    /// This process's executable date, captured on first access. Read it at launch: a rebuild
    /// replaces the file on disk while the running process keeps the old code.
    public static let launched: Date? = modificationDate(of: Bundle.main.executableURL)

    public static func modificationDate(of url: URL?) -> Date? {
        guard let url else { return nil }
        return (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }
}
