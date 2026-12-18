import Foundation
import JavaScriptCore

/// Runs a `script` data source: JavaScript defining `load({ now })` that returns JSON.
///
/// The script gets four bridges: `fetch(url)` (synchronous HTTPS GET, body as text),
/// `store.get(key)` / `store.set(key, value)` (persistent key-value storage shared by the
/// app and the widget extension through the App Group), `notify(title, body)` (posts a
/// macOS notification when the resolver's host supplies one) and `now` (epoch ms).
/// It runs wherever the resolver runs — app, widget extension, MCP, CLI — so, unlike a
/// `command` source, it needs no approval and refreshes on the desktop too.
public enum ScriptSource {
    /// `storeDirectory` holds the `store` values; nil uses the shared one in `SpecStore`'s root.
    /// `state` is the widget's button state (defaults overlaid by stored values), bound as `data.state`;
    /// `parameters` are the variant's settings, bound as `param`; `notifier` posts what the script
    /// requests with `notify(title, body)`, and nil makes it a no-op (the CLI, MCP).
    public static func run(script: String, timeout: TimeInterval, storeDirectory: URL? = nil,
                           state: [String: JSONValue]? = nil,
                           parameters: [String: JSONValue] = [:],
                           notifier: (@Sendable (String, String) -> Void)? = nil) -> Result<JSONValue, Error> {
        let js = JSContext()!
        ScriptEngine.limitExecutionTime(of: js, limit: timeout)
        var exception: String?
        js.exceptionHandler = { _, value in
            guard exception == nil, let value else { return }
            let line = value.objectForKeyedSubscript("line").flatMap { $0.isUndefined ? nil : $0.toInt32() }
            exception = (line.map { "line \($0): " } ?? "") + (value.toString() ?? "unknown error")
        }
        js.evaluateScript(prelude)
        js.setObject(ScriptBridge(timeout: timeout, storeDir: storeDirectory, notifier: notifier), forKeyedSubscript: "__bridge" as NSString)
        js.evaluateScript(script)
        if let exception { return .failure(ScriptSourceError(message: "Script failed at load: \(exception)")) }
        guard let load = js.objectForKeyedSubscript("load"), load.isObject else {
            return .failure(ScriptSourceError(message: "The script must define `function load({ now })` returning JSON."))
        }
        var arg: [String: Any] = ["now": Date().timeIntervalSince1970 * 1000]
        if let state, let encoded = try? JSONEncoder().encode(state),
           let object = try? JSONSerialization.jsonObject(with: encoded) {
            arg["state"] = object
        }
        if !parameters.isEmpty, let encoded = try? JSONEncoder().encode(parameters),
           let object = try? JSONSerialization.jsonObject(with: encoded) {
            arg["param"] = object
        }
        js.setObject(arg, forKeyedSubscript: "__arg" as NSString)
        js.evaluateScript("const data = __arg;")
        let result = js.evaluateScript("JSON.stringify(load(Object.assign({}, __arg)) ?? null)")
        if let exception {
            if exception.contains("execution terminated") {
                return .failure(ScriptSourceError(message: "load() took longer than \(Int(timeout)) s and was stopped."))
            }
            return .failure(ScriptSourceError(message: exception))
        }
        guard let json = result?.toString(), json != "null", json != "undefined",
              let data = json.data(using: .utf8), let value = try? JSONValue(data: data) else {
            return .failure(ScriptSourceError(message: "load() returned nothing JSON-serializable."))
        }
        return .success(value)
    }

    private static let prelude = """
    const console = { log() {}, warn() {}, error() {} };
    const fetch = (url) => __bridge.fetch(url);
    const store = {
      get: (key) => __bridge.storeGet(key),
      set: (key, value) => __bridge.storeSet(key, String(value)),
    };
    const notify = (title, body) => __bridge.notify(title == null ? "" : String(title), body == null ? "" : String(body));
    """
}

struct ScriptSourceError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

/// The JavaScript side of a script data source: synchronous HTTPS, shared key-value storage
/// and notifications.
@objc protocol ScriptBridgeProtocol: JSExport {
    func fetch(_ url: String) -> String?
    func storeGet(_ key: String) -> String?
    func storeSet(_ key: String, _ value: String)
    func notify(_ title: String, _ body: String)
}

final class ScriptBridge: NSObject, ScriptBridgeProtocol {
    private let timeout: TimeInterval
    private let storeDir: URL
    private let notifier: (@Sendable (String, String) -> Void)?

    init(timeout: TimeInterval, storeDir: URL? = nil, notifier: (@Sendable (String, String) -> Void)? = nil) {
        self.timeout = timeout
        self.notifier = notifier
        // Files in the App Group container, not a UserDefaults suite: cfprefsd maps a
        // suite to the container differently per sandbox state, while both processes
        // resolve SpecStore's root through the same entitlement.
        self.storeDir = storeDir ?? SpecStore().root.appendingPathComponent("store", isDirectory: true)
        super.init()
    }

    /// Synchronous HTTPS GET; the body as text, or nil on any failure.
    func fetch(_ url: String) -> String? {
        guard let url = URL(string: url), url.scheme == "https" || url.scheme == "http" else { return nil }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue("WidgetForge/0.1", forHTTPHeaderField: "User-Agent")
        let semaphore = DispatchSemaphore(value: 0)
        var body: String?
        URLSession.shared.dataTask(with: request) { data, response, _ in
            defer { semaphore.signal() }
            guard let data, let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return }
            body = String(decoding: data, as: UTF8.self)
        }.resume()
        _ = semaphore.wait(timeout: .now() + timeout + 2)
        return body
    }

    func storeGet(_ key: String) -> String? {
        try? String(contentsOf: storeURL(key), encoding: .utf8)
    }

    func storeSet(_ key: String, _ value: String) {
        try? FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try? value.write(to: storeURL(key), atomically: true, encoding: .utf8)
    }

    func notify(_ title: String, _ body: String) {
        notifier?(title, body)
    }

    private func storeURL(_ key: String) -> URL {
        storeDir.appendingPathComponent(key.replacingOccurrences(of: "/", with: "_"))
    }
}