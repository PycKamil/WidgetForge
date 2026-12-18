import Foundation

/// A local record of a notification requested by a widget script.
public struct WidgetNotificationRecord: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var body: String
    public var createdAt: Date

    public init(id: String, title: String, body: String, createdAt: Date = Date()) {
        self.id = id
        self.title = title
        self.body = body
        self.createdAt = createdAt
    }
}

/// Preferences shared by the app and widget extension through the App Group container.
public struct WidgetNotificationPreferences: Codable, Hashable, Sendable {
    public var enabled: Bool
    public var soundEnabled: Bool

    public init(enabled: Bool = true, soundEnabled: Bool = true) {
        self.enabled = enabled
        self.soundEnabled = soundEnabled
    }
}

/// Shared notification preferences and a bounded history, stored beside widget data.
public struct NotificationHistoryStore: Sendable {
    private let root: URL
    private var historyDirectory: URL { root.appendingPathComponent("notifications", isDirectory: true) }
    private var preferencesURL: URL { root.appendingPathComponent("notification-preferences.json") }
    private static let limit = 200

    public init(root: URL = SpecStore().root) { self.root = root }

    public func preferences() -> WidgetNotificationPreferences {
        guard let data = try? Data(contentsOf: preferencesURL),
              let preferences = try? JSONDecoder().decode(WidgetNotificationPreferences.self, from: data) else {
            return WidgetNotificationPreferences()
        }
        return preferences
    }

    public func savePreferences(_ preferences: WidgetNotificationPreferences) {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(preferences) else { return }
        try? data.write(to: preferencesURL, options: .atomic)
    }

    public func records() -> [WidgetNotificationRecord] {
        let files = (try? FileManager.default.contentsOfDirectory(at: historyDirectory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? JSONDecoder().decode(WidgetNotificationRecord.self, from: Data(contentsOf: $0)) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    public func record(_ record: WidgetNotificationRecord) {
        try? FileManager.default.createDirectory(at: historyDirectory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(record) else { return }
        try? data.write(to: historyURL(for: record.id), options: .atomic)
        let all = records()
        for old in all.dropFirst(Self.limit) { try? FileManager.default.removeItem(at: historyURL(for: old.id)) }
    }

    public func remove(ids: [String]) {
        for id in ids { try? FileManager.default.removeItem(at: historyURL(for: id)) }
    }

    public func clear() {
        try? FileManager.default.removeItem(at: historyDirectory)
    }

    private func historyURL(for id: String) -> URL {
        // The identifier is a SHA-256 digest, so it is safe as a filename.
        historyDirectory.appendingPathComponent("\(id).json")
    }
}
