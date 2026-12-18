import AppKit
import SwiftUI
import UserNotifications
import WidgetForgeKit

/// Settings for widget generated notifications and their recent activity.
struct NotificationsSettingsView: View {
    private let history = NotificationHistoryStore()
    @State private var preferences = WidgetNotificationPreferences()
    @State private var records: [WidgetNotificationRecord] = []
    @State private var authorization = "Checking…"

    private var notificationsEnabled: Binding<Bool> {
        Binding(
            get: { preferences.enabled },
            set: { value in
                preferences.enabled = value
                history.savePreferences(preferences)
            }
        )
    }

    private var soundEnabled: Binding<Bool> {
        Binding(
            get: { preferences.soundEnabled },
            set: { value in
                preferences.soundEnabled = value
                history.savePreferences(preferences)
            }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Delivery") {
                    Toggle("Allow widget notifications", isOn: notificationsEnabled)
                    Toggle("Play a sound", isOn: soundEnabled)
                        .disabled(!preferences.enabled)
                    LabeledContent("macOS permission", value: authorization)
                    HStack {
                        Text("WidgetForge records notification requests here. macOS permission settings determine whether they appear in Notification Center.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("System Settings…", action: openSystemSettings)
                    }
                }
            }
            .formStyle(.grouped)
            .fixedSize(horizontal: false, vertical: true)

            HStack {
                Text("Recent activity")
                    .font(.headline)
                Spacer()
                Button("Refresh") { reload() }
                    .controlSize(.small)
                Button("Clear History", role: .destructive, action: clearHistory)
                    .controlSize(.small)
                    .disabled(records.isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            if records.isEmpty {
                ContentUnavailableView("No Notifications Yet", systemImage: "bell.slash", description: Text("When a widget script calls notify(title, body), its request will appear here."))
            } else {
                List {
                    ForEach(records) { record in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(record.title.isEmpty ? "(No title)" : record.title)
                                    .font(.callout.weight(.medium))
                                Spacer()
                                Text(record.createdAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if !record.body.isEmpty {
                                Text(record.body)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                            Text("Requested by a widget")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 3)
                        .contextMenu {
                            Button("Remove from History", role: .destructive) { remove([record]) }
                        }
                    }
                    .onDelete { offsets in remove(offsets.map { records[$0] }) }
                }
                .listStyle(.inset)
            }
        }
        .onAppear {
            preferences = history.preferences()
            reload()
            refreshAuthorization()
        }
    }

    private func reload() {
        records = history.records()
    }

    private func refreshAuthorization() {
        Task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            let value: String
            switch settings.authorizationStatus {
            case .authorized, .provisional: value = "Allowed"
            case .denied: value = "Blocked in System Settings"
            case .notDetermined: value = "Not requested yet"
            @unknown default: value = "Unknown"
            }
            authorization = value
        }
    }

    private func remove(_ recordsToRemove: [WidgetNotificationRecord]) {
        let ids = recordsToRemove.map(\.id)
        history.remove(ids: ids)
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: ids)
        center.removePendingNotificationRequests(withIdentifiers: ids)
        reload()
    }

    private func clearHistory() {
        let ids = records.map(\.id)
        history.clear()
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: ids)
        center.removePendingNotificationRequests(withIdentifiers: ids)
        reload()
    }

    private func openSystemSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }
}
