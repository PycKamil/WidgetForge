import Foundation
import Security

/// A named API key the user stored in WidgetForge. Specs refer to it as `{{secret:NAME}}`
/// in a data source's `url`, `headers` or `body`; the value itself lives only in the Keychain
/// and is filled in at request time, so it never appears in specs, versions or MCP traffic.
public struct SecretInfo: Hashable, Sendable, Identifiable {
    public var name: String
    /// Hosts the value may be sent to. `*.example.com` also covers subdomains.
    public var hosts: [String]
    public var id: String { name }

    public init(name: String, hosts: [String]) {
        self.name = name
        self.hosts = hosts
    }

    public func allows(host: String) -> Bool {
        let host = host.lowercased()
        return hosts.contains { pattern in
            let p = pattern.lowercased()
            if p.hasPrefix("*.") { return host.hasSuffix(p.dropFirst(1)) || host == p.dropFirst(2) }
            return host == p
        }
    }

    public static func isValidName(_ name: String) -> Bool {
        (1...64).contains(name.count) && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }

    /// Normalizes what a user typed as a host ("https://api.example.com/v1" → "api.example.com").
    public static func normalizeHost(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let url = URL(string: s), let host = url.host, url.scheme != nil { s = host }
        s = String(s.split(separator: "/").first ?? "")
        let wildcard = s.hasPrefix("*.")
        let bare = wildcard ? String(s.dropFirst(2)) : s
        guard !bare.isEmpty, bare.contains("."),
              bare.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") })
        else { return nil }
        return s
    }
}

public enum SecretError: LocalizedError, Equatable {
    case unavailable
    case missing(String)
    case hostNotAllowed(String, String)
    case insecure(String)
    case invalidName(String)
    case keychain(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .unavailable:
            "Secrets are only available in the WidgetForge app and its widget (the shared Keychain group isn't accessible here)."
        case .missing(let name):
            "Secret '\(name)' isn't set. Ask the user to add it in WidgetForge → Settings → Secrets, with the API's host. Don't change the spec for this."
        case .hostNotAllowed(let name, let host):
            "Secret '\(name)' may not be sent to \(host). The user can allow that host in WidgetForge → Settings → Secrets."
        case .insecure(let name):
            "Secret '\(name)' is only sent over https."
        case .invalidName(let name):
            "'\(name)' isn't a valid secret name: use letters, digits and underscores."
        case .keychain(let status):
            "Keychain error \(status): \(SecCopyErrorMessageString(status, nil) as String? ?? "unknown")"
        }
    }
}

/// Where secret values are kept.
public protocol SecretBackend: Sendable {
    func list() throws -> [SecretInfo]
    func value(of name: String) throws -> String?
    func save(_ info: SecretInfo, value: String?) throws
    func delete(_ name: String) throws
}

/// Secrets the user stored, shared by the app and the widget extension through a Keychain
/// access group. Values are only ever read to fill in a request.
public struct SecretStore: Sendable {
    let backend: (any SecretBackend)?

    public init(backend: (any SecretBackend)?) { self.backend = backend }

    /// The Keychain access group in this process's signed entitlements, if any. Like the App
    /// Group, it's `$(AppIdentifierPrefix)$(BUNDLE_ID_PREFIX).shared` and read at runtime.
    public static let entitledKeychainGroup: String? = {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil)
        else { return nil }
        return (value as? [String])?.first
    }()

    /// The Keychain-backed store, or an unavailable one outside the signed app and widget (CLI, tests).
    public static let shared = SecretStore(backend: entitledKeychainGroup.map { KeychainSecretBackend(accessGroup: $0) })

    public var isAvailable: Bool { backend != nil }

    public func list() throws -> [SecretInfo] {
        guard let backend else { throw SecretError.unavailable }
        return try backend.list().sorted { $0.name < $1.name }
    }

    public func info(_ name: String) throws -> SecretInfo? {
        try list().first { $0.name == name }
    }

    public func value(of name: String) throws -> String? {
        guard let backend else { throw SecretError.unavailable }
        return try backend.value(of: name)
    }

    /// Adds or updates a secret. A nil `value` keeps the stored one (to change only the hosts).
    public func save(_ info: SecretInfo, value: String?) throws {
        guard let backend else { throw SecretError.unavailable }
        guard SecretInfo.isValidName(info.name) else { throw SecretError.invalidName(info.name) }
        try backend.save(info, value: value)
    }

    public func delete(_ name: String) throws {
        guard let backend else { throw SecretError.unavailable }
        try backend.delete(name)
    }
}

/// Generic-password items in the data-protection Keychain: account = name, the value as data,
/// and the allowed hosts as JSON in the generic attribute.
public struct KeychainSecretBackend: SecretBackend {
    public let accessGroup: String
    static let service = "WidgetForge Secret"

    public init(accessGroup: String) { self.accessGroup = accessGroup }

    private var base: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccessGroup as String: accessGroup,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    public func list() throws -> [SecretInfo] {
        var q = base
        q[kSecMatchLimit as String] = kSecMatchLimitAll
        q[kSecReturnAttributes as String] = true
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw SecretError.keychain(status) }
        return (out as? [[String: Any]] ?? []).compactMap { attrs in
            guard let name = attrs[kSecAttrAccount as String] as? String else { return nil }
            let hosts = (attrs[kSecAttrGeneric as String] as? Data)
                .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
            return SecretInfo(name: name, hosts: hosts)
        }
    }

    public func value(of name: String) throws -> String? {
        var q = base
        q[kSecAttrAccount as String] = name
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw SecretError.keychain(status) }
        return (out as? Data).map { String(decoding: $0, as: UTF8.self) }
    }

    public func save(_ info: SecretInfo, value: String?) throws {
        var q = base
        q[kSecAttrAccount as String] = info.name
        var attrs: [String: Any] = [
            kSecAttrGeneric as String: try JSONEncoder().encode(info.hosts),
            kSecAttrLabel as String: "WidgetForge: \(info.name)",
            // The widget refreshes in the background, also while the screen is locked.
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        if let value { attrs[kSecValueData as String] = Data(value.utf8) }
        let status = SecItemUpdate(q as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            guard attrs[kSecValueData as String] != nil else { throw SecretError.missing(info.name) }
            let add = q.merging(attrs) { $1 }
            let added = SecItemAdd(add as CFDictionary, nil)
            guard added == errSecSuccess else { throw SecretError.keychain(added) }
        } else if status != errSecSuccess {
            throw SecretError.keychain(status)
        }
    }

    public func delete(_ name: String) throws {
        var q = base
        q[kSecAttrAccount as String] = name
        let status = SecItemDelete(q as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw SecretError.keychain(status) }
    }
}

/// Keeps secrets in memory, for tests and previews.
public final class InMemorySecretBackend: SecretBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: (SecretInfo, String)] = [:]

    public init(_ secrets: [(SecretInfo, String)] = []) {
        for (info, value) in secrets { items[info.name] = (info, value) }
    }

    public func list() throws -> [SecretInfo] { lock.withLock { items.values.map(\.0) } }
    public func value(of name: String) throws -> String? { lock.withLock { items[name]?.1 } }
    public func save(_ info: SecretInfo, value: String?) throws {
        try lock.withLock {
            guard let value = value ?? items[info.name]?.1 else { throw SecretError.missing(info.name) }
            items[info.name] = (info, value)
        }
    }
    public func delete(_ name: String) throws { lock.withLock { _ = items.removeValue(forKey: name) } }
}

// MARK: - Placeholders

/// `{{secret:NAME}}` placeholders in a data source's request.
public enum SecretPlaceholders {
    static let regex = try! NSRegularExpression(pattern: #"\{\{\s*secret:([A-Za-z0-9_]+)\s*\}\}"#)

    /// Secret names `text` refers to, in order of appearance.
    public static func names(in text: String) -> [String] {
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range(at: 1)) }
    }

    public static func contains(_ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    static func substitute(_ text: String, values: [String: String]) -> String {
        let ns = text as NSString
        var result = ""
        var last = 0
        for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            result += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            result += values[ns.substring(with: m.range(at: 1))] ?? ""
            last = m.range.location + m.range.length
        }
        return result + ns.substring(from: last)
    }

    /// Masks every secret value in `text`, so responses or errors that echo a key don't leak it.
    static func redact(_ text: String, values: [String: String]) -> String {
        values.values.filter { $0.count >= 4 }.reduce(text) { $0.replacingOccurrences(of: $1, with: "••••") }
    }
}

extension DataSource {
    /// Every secret the request refers to.
    public var secretNames: [String] {
        var seen = Set<String>()
        let texts = [url, body] + headers.flatMap { [$0.name, $0.value] }
        return texts.flatMap(SecretPlaceholders.names).filter { seen.insert($0).inserted }
    }

    /// Spots API keys written into the spec in plain text: credential-looking headers and query
    /// parameters whose value isn't a `{{secret:NAME}}` placeholder.
    public var literalCredentials: [String] {
        let headerNames: Set = ["authorization", "proxy-authorization", "x-api-key", "api-key", "apikey", "x-auth-token",
                                "x-access-token", "x-api-token", "x-rapidapi-key", "cookie"]
        let queryNames: Set = ["key", "api_key", "apikey", "api-key", "access_token", "token", "auth", "appid",
                               "app_id", "app_key", "client_secret", "secret", "password", "x-api-key"]
        var found: [String] = []
        for h in headers {
            let name = h.name.lowercased()
            let looksSecret = headerNames.contains(name) || name.hasSuffix("-key") || name.hasSuffix("-token") || name.hasSuffix("-secret")
            if looksSecret, !h.value.trimmingCharacters(in: .whitespaces).isEmpty, !SecretPlaceholders.contains(h.value) {
                found.append("header '\(h.name)'")
            }
        }
        if let items = URLComponents(string: url)?.queryItems {
            for item in items where queryNames.contains(item.name.lowercased()) {
                if let v = item.value, !v.isEmpty, !SecretPlaceholders.contains(v) { found.append("query parameter '\(item.name)'") }
            }
        }
        if let password = URLComponents(string: url)?.password, !password.isEmpty, !SecretPlaceholders.contains(password) {
            found.append("password in the URL")
        }
        return found
    }
}

/// Refuses redirects that would carry a secret-bearing request to a host the secrets don't allow.
final class SecretRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let secrets: [SecretInfo]
    init(secrets: [SecretInfo]) { self.secrets = secrets }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard let url = request.url, url.scheme == "https", let host = url.host,
              secrets.allSatisfy({ $0.allows(host: host) }) else { return nil }
        return request
    }
}
