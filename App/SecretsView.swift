import SwiftUI
import WidgetForgeKit
import WidgetKit

/// Settings → Secrets: API keys that specs use as `{{secret:NAME}}`. Values go straight to the
/// shared Keychain group and are never shown again, sent to AI clients, or written to specs.
struct SecretsSettingsView: View {
    private let store = SecretStore.shared
    @State private var secrets: [SecretInfo] = []
    @State private var selection: String?
    @State private var editing: SecretDraft?
    @State private var error: String?

    var body: some View {
        Form {
            if !store.isAvailable {
                Section {
                    Label("This build can't reach the shared Keychain group. Rebuild after `xcodegen generate` so the app and widget are signed with the keychain-access-groups entitlement.",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
            } else {
                Section {
                    if secrets.isEmpty {
                        Text("No secrets yet.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(secrets) { secret in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("{{secret:\(secret.name)}}")
                                    .font(.callout.monospaced())
                                    .textSelection(.enabled)
                                Text(secret.hosts.isEmpty ? "No hosts allowed" : secret.hosts.joined(separator: ", "))
                                    .font(.caption)
                                    .foregroundStyle(secret.hosts.isEmpty ? .red : .secondary)
                            }
                            Spacer()
                            Button("Edit") { editing = SecretDraft(editing: secret) }
                            Button(role: .destructive) { delete(secret) } label: { Image(systemName: "trash") }
                                .help("Delete \(secret.name)")
                        }
                        .buttonStyle(.borderless)
                    }
                } header: {
                    HStack {
                        Text("API Keys")
                        Spacer()
                        Button { editing = SecretDraft() } label: { Label("Add", systemImage: "plus") }
                            .buttonStyle(.borderless)
                    }
                } footer: {
                    Text("Widgets use a key as {{secret:NAME}} in a data source's URL, headers or body. WidgetForge fills it in only for HTTPS requests to the hosts you allow, and AI clients only ever see the name. Keys are kept in your Keychain, shared with the widget.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let error {
                Text(error).foregroundStyle(.red).font(.caption)
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: reload)
        .sheet(item: $editing) { draft in
            SecretEditor(draft: draft) { info, value in
                try store.save(info, value: value)
                reload()
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
    }

    private func reload() {
        guard store.isAvailable else { return }
        do {
            secrets = try store.list()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func delete(_ secret: SecretInfo) {
        do {
            try store.delete(secret.name)
            reload()
            WidgetCenter.shared.reloadAllTimelines()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct SecretDraft: Identifiable {
    var id = UUID()
    var name = ""
    var hosts = ""
    /// Set when editing an existing secret: its name can't change and the value is optional.
    var existing: SecretInfo?

    init() {}
    init(editing info: SecretInfo) {
        name = info.name
        hosts = info.hosts.joined(separator: ", ")
        existing = info
    }
}

private struct SecretEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var draft: SecretDraft
    @State private var value = ""
    @State private var error: String?
    let save: (SecretInfo, String?) throws -> Void

    private var hosts: [String] {
        draft.hosts.split(whereSeparator: { $0 == "," || $0.isWhitespace }).compactMap { SecretInfo.normalizeHost(String($0)) }
    }

    private var invalidHosts: [String] {
        draft.hosts.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
            .filter { SecretInfo.normalizeHost($0) == nil }
    }

    private var canSave: Bool {
        SecretInfo.isValidName(draft.name) && !hosts.isEmpty && invalidHosts.isEmpty
            && (draft.existing != nil || !value.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                TextField("Name", text: $draft.name, prompt: Text("OPENWEATHER_KEY"))
                    .font(.body.monospaced())
                    .disabled(draft.existing != nil)
                SecureField("Key", text: $value, prompt: Text(draft.existing == nil ? "Paste the API key" : "Unchanged"))
                TextField("Allowed hosts", text: $draft.hosts, prompt: Text("api.openweathermap.org"))
                if !draft.name.isEmpty && !SecretInfo.isValidName(draft.name) {
                    Text("Use letters, digits and underscores.").font(.caption).foregroundStyle(.red)
                }
                if !invalidHosts.isEmpty {
                    Text("Not a host: \(invalidHosts.joined(separator: ", "))").font(.caption).foregroundStyle(.red)
                }
                Text("Comma-separated. The key is only sent to these hosts over HTTPS; *.example.com also covers subdomains.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let error { Text(error).font(.caption).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(draft.existing == nil ? "Add" : "Save") {
                    do {
                        try save(SecretInfo(name: draft.name, hosts: hosts), value.isEmpty ? nil : value)
                        dismiss()
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
            .padding()
        }
        .frame(width: 440)
    }
}
