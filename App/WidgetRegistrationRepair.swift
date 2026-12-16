import Darwin
import Foundation
import WidgetForgeKit

/// Repairs stale LaunchServices registrations of WidgetForge.
///
/// LaunchServices keeps a record for every copy of the app it has seen: earlier builds,
/// Release builds, archives, notarized copies in temporary folders. chronod, ExtensionKit and
/// linkd resolve the app and its widget extension by bundle ID and may pick one of those
/// copies. Then either the extension fails to launch (RBS: "Client not authorized"), or it
/// launches but can't decode the widget's configuration intent ("Failed to create
/// LinkAction"), so every timeline comes back empty and the desktop widgets stop updating.
///
/// The repair: `lsregister -u` every other copy (app or extension record, whether or not it's
/// still on disk), garbage-collect, re-register this copy, restart chronod and linkd so they
/// re-read the records, and stop the extension so it's relaunched from this copy.
enum WidgetRegistrationRepair {
    private static let lsregister = "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var inProgress = false

    /// Removes other copies' records; true when there were any. Blocks for a few seconds
    /// (`lsregister -dump` is slow), so call it off the main thread.
    @discardableResult
    static func repairIfStale() -> Bool {
        let claimed = lock.withLock {
            guard !inProgress else { return false }
            inProgress = true
            return true
        }
        guard claimed else { return false }
        defer { lock.withLock { inProgress = false } }

        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        let currentAppPath = Bundle.main.bundleURL.standardizedFileURL.path
        let stale = LaunchServicesDump.stalePaths(
            in: run(lsregister, "-dump"), bundleID: bundleID, currentAppPath: currentAppPath
        )
        guard !stale.isEmpty else { return false }
        for path in stale { run(lsregister, "-u", path) }
        run(lsregister, "-gc")
        run(lsregister, "-f", "-R", currentAppPath)
        run("/usr/bin/killall", "chronod", "linkd")
        WidgetExtensionProcess.terminate()
        return true
    }

    @discardableResult
    fileprivate static func run(_ launchPath: String, _ args: String...) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: launchPath)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }
}

/// The widget extension process that chronod runs.
enum WidgetExtensionProcess {
    private static let pattern = "WidgetForgeWidget.appex/Contents/MacOS/WidgetForgeWidget"

    /// When the oldest running extension process launched; nil when none runs.
    static func launchDate() -> Date? {
        let pids = WidgetRegistrationRepair.run("/usr/bin/pgrep", "-f", pattern)
            .split(whereSeparator: \.isNewline)
            .compactMap { pid_t($0) }
        return pids.compactMap(startTime).min()
    }

    /// Stops it; WidgetKit relaunches it from the installed build on the next timeline request.
    static func terminate() {
        WidgetRegistrationRepair.run("/usr/bin/pkill", "-f", pattern)
    }

    private static func startTime(of pid: pid_t) -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }
}
