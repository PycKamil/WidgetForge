import Foundation

/// Reads the output of `lsregister -dump`: records separated by lines of dashes, each with
/// `key: value` lines such as `path:` and `identifier:`.
public enum LaunchServicesDump {
    /// Paths of every registered app or extension whose bundle ID is `bundleID` or starts with
    /// `bundleID.` (its extensions), except `currentAppPath` and anything inside it. Records are
    /// returned whether or not the path still exists: a deleted copy can still be picked.
    public static func stalePaths(in dump: String, bundleID: String, currentAppPath: String) -> [String] {
        var result: [String] = []
        var path: String?
        var identifier: String?

        func flush() {
            defer { path = nil; identifier = nil }
            guard let path, let identifier,
                  identifier == bundleID || identifier.hasPrefix(bundleID + "."),
                  path != currentAppPath, !path.hasPrefix(currentAppPath + "/"),
                  !result.contains(path)
            else { return }
            result.append(path)
        }

        for line in dump.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("-----") {
                flush()
            } else if line.hasPrefix("path:") {
                path = value(of: line).map(stripRecordID)
            } else if line.hasPrefix("identifier:") {
                identifier = value(of: line)
            }
        }
        flush()
        return result
    }

    private static func value(of line: Substring) -> String? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }

    /// `/Applications/X.app (0x3ae4)` → `/Applications/X.app`.
    private static func stripRecordID(_ path: String) -> String {
        guard path.hasSuffix(")"), let open = path.range(of: " (0x", options: .backwards) else { return path }
        return String(path[..<open.lowerBound])
    }
}
