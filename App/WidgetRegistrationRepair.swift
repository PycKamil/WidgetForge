import Foundation

/// Repairs stale LaunchServices registrations for the widget extension.
///
/// Every rebuild produces a new appex UUID, but the LaunchServices database
/// keeps the old records. chronod/ExtensionKit resolve the extension by bundle
/// ID and pick the *first* record — often a stale path from an earlier build
/// (a scratchpad, a Release build, an archive). The extension then fails to
/// launch and RBS rejects it with "Client not authorized".
///
/// The repair: `lsregister -u` every WidgetForge app except the running one,
/// garbage-collect the database, and restart chronod so it re-reads the
/// records. Runs at app launch, but only when the extension isn't already
/// running (i.e. the registration is actually stale).
enum WidgetRegistrationRepair {
    private static let lsregister = "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister"

    static func repairIfStale() {
        guard !isExtensionRunning() else { return }
        let currentAppPath = Bundle.main.bundlePath
        let dump = run(lsregister, "-dump")
        var cleaned = false
        for appPath in appexParentPaths(in: dump) where appPath != currentAppPath {
            run(lsregister, "-u", appPath)
            cleaned = true
        }
        guard cleaned else { return }
        run(lsregister, "-gc")
        run("/usr/bin/killall", "chronod")
    }

    /// True when a `WidgetForgeWidget` extension process is alive.
    private static func isExtensionRunning() -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-f", "WidgetForgeWidget"]
        let pipe = Pipe()
        p.standardOutput = pipe
        do { try p.run() } catch { return true }
        p.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return !(String(data: data, encoding: .utf8) ?? "").isEmpty
    }

    /// Parent `.app` paths of every `WidgetForgeWidget.appex` record in the dump.
    private static func appexParentPaths(in dump: String) -> [String] {
        var paths: [String] = []
        for line in dump.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("path:") else { continue }
            let path = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard path.contains("WidgetForgeWidget.appex") else { continue }
            guard let range = path.range(of: ".app/Contents/PlugIns") else { continue }
            paths.append(String(path[..<range.lowerBound]) + ".app")
        }
        return paths
    }

    @discardableResult
    private static func run(_ launchPath: String, _ args: String...) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: launchPath)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        do { try p.run() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }
}