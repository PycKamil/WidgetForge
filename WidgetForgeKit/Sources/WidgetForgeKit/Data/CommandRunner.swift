import CryptoKit
import Foundation
import os

private let log = Logger(subsystem: "WidgetForge", category: "commands")

/// Runs a command data source through the user's login shell and parses its stdout.
///
/// Only the WidgetForge app uses this: the widget extension is sandboxed and can't
/// start processes, so it reads the results the app caches (`SpecStore.saveCommandResults`).
public struct CommandRunner: Sendable {
    public var timeout: TimeInterval
    public var maxOutputBytes: Int

    public init(timeout: TimeInterval = 90, maxOutputBytes: Int = 1_000_000) {
        self.timeout = timeout
        self.maxOutputBytes = maxOutputBytes
    }

    /// `environment` is added to the app's environment: a variant's parameters arrive as
    /// `WF_PARAM_<ID>` variables, never spliced into the command text, so a value can't run
    /// code and the approved command stays the exact one that runs.
    public func run(_ command: String, environment: [String: String] = [:]) async -> Result<JSONValue, Error> {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: self.runSync(command, environment: environment))
            }
        }
    }

    private func runSync(_ command: String, environment: [String: String]) -> Result<JSONValue, Error> {
        let started = Date()
        log.info("run: \(command, privacy: .public)")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        // A login shell picks up the user's PATH from .zprofile; apps launched from Finder get a minimal one.
        process.arguments = ["-lc", command]
        var env = ProcessInfo.processInfo.environment
        if let path = Self.userPath { env["PATH"] = path }
        process.environment = env.merging(environment) { _, new in new }
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        let stdout = Pipe(), stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = FileHandle.nullDevice

        // Read both pipes concurrently so a chatty command can't fill one and deadlock.
        let group = DispatchGroup()
        var out = Data(), err = Data()
        group.enter()
        DispatchQueue.global().async { out = stdout.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        group.enter()
        DispatchQueue.global().async { err = stderr.fileHandleForReading.readDataToEndOfFile(); group.leave() }

        do {
            try process.run()
        } catch {
            log.error("launch failed after \(Self.ms(since: started), privacy: .public) ms: \(error.localizedDescription, privacy: .public)")
            return .failure(CommandError.launch(error.localizedDescription))
        }
        let timer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        process.waitUntilExit()
        timer.cancel()
        group.wait()

        if process.terminationReason == .uncaughtSignal {
            log.error("timed out after \(Int(timeout), privacy: .public) s: \(command, privacy: .public)")
            return .failure(CommandError.timedOut(Int(timeout)))
        }
        if process.terminationStatus != 0 {
            let message = String(decoding: (err.isEmpty ? out : err).prefix(500), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            log.error("exit \(process.terminationStatus, privacy: .public) after \(Self.ms(since: started), privacy: .public) ms: \(message, privacy: .public)")
            return .failure(CommandError.failed(process.terminationStatus, message))
        }
        guard out.count <= maxOutputBytes else {
            log.error("output too large: \(out.count, privacy: .public) bytes")
            return .failure(CommandError.tooLarge(out.count))
        }
        if let json = try? JSONValue(data: out) {
            log.info("ok: \(out.count, privacy: .public) bytes in \(Self.ms(since: started), privacy: .public) ms")
            return .success(json)
        }
        log.info("ok (non-JSON): \(out.count, privacy: .public) bytes in \(Self.ms(since: started), privacy: .public) ms")
        return .success(.string(String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    private static func ms(since date: Date) -> Int { Int(Date().timeIntervalSince(date) * 1000) }

    /// The PATH the user's interactive shell sets up, read once. A login shell alone skips
    /// `.zshrc`, where nvm, `~/.local/bin` and the like are usually added, so a command such as
    /// `claude` installed through nvm failed with "command not found" when the app was opened
    /// from Finder rather than a terminal. Sourcing `.zshrc` on every run would slow live widgets.
    static let userPath: String? = resolveUserPath()

    private static func resolveUserPath() -> String? {
        let marker = "__WF_PATH__"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        // Markers, because interactive startup files may print their own text.
        process.arguments = ["-ilc", "printf '\\n\(marker)%s\(marker)\\n' \"$PATH\""]
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        var out = Data()
        let reader = DispatchGroup()
        reader.enter()
        DispatchQueue.global().async { out = stdout.fileHandleForReading.readDataToEndOfFile(); reader.leave() }
        do { try process.run() } catch {
            log.error("could not read the shell's PATH: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        let timer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: timer)
        process.waitUntilExit()
        timer.cancel()
        reader.wait()
        let text = String(decoding: out, as: UTF8.self)
        let parts = text.components(separatedBy: marker)
        guard parts.count >= 3, !parts[1].isEmpty else {
            log.error("could not read the shell's PATH (exit \(process.terminationStatus, privacy: .public))")
            return nil
        }
        log.info("using the shell's PATH: \(parts[1], privacy: .public)")
        return parts[1]
    }
}

public enum CommandError: LocalizedError {
    case notApproved
    case unavailable
    case launch(String)
    case timedOut(Int)
    case failed(Int32, String)
    case tooLarge(Int)

    public var errorDescription: String? {
        switch self {
        case .notApproved:
            "Command is waiting for the user to approve it in the WidgetForge app (select the widget and click Allow). Don't change the spec for this."
        case .unavailable:
            "Command data sources only run inside the WidgetForge app."
        case .launch(let why): "Could not start the command: \(why)"
        case .timedOut(let s): "Command timed out after \(s) s"
        case .failed(let code, let message): "Command exited with status \(code): \(message)"
        case .tooLarge(let bytes): "Command output is too large (\(bytes) bytes)"
        }
    }
}

/// Commands the user has allowed to run, stored in the app's own defaults.
///
/// Approval is per exact command text, so an AI client (or anything else that can write
/// specs) can't run a new or altered command without the user seeing it first.
public struct CommandApprovals: @unchecked Sendable {
    private let defaults: UserDefaults
    private static let key = "approvedCommandHashes"

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public func isApproved(_ command: String) -> Bool {
        hashes.contains(Self.hash(command))
    }

    public func approve(_ command: String) {
        defaults.set(Array(hashes.union([Self.hash(command)])).sorted(), forKey: Self.key)
    }

    public func revoke(_ command: String) {
        defaults.set(Array(hashes.subtracting([Self.hash(command)])).sorted(), forKey: Self.key)
    }

    /// The spec's commands that still need approval.
    public func pending(in spec: WidgetSpec) -> [String] {
        var seen = Set<String>()
        return spec.dataSources.filter(\.isCommand).map(\.command)
            .filter { !isApproved($0) && seen.insert($0).inserted }
    }

    private var hashes: Set<String> { Set(defaults.stringArray(forKey: Self.key) ?? []) }

    private static func hash(_ command: String) -> String {
        SHA256.hash(data: Data(command.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
