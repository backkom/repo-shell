import Foundation
import CryptoKit

public enum AppConstants {
    public static let appName = "RepoShell"
    public static let mainBundleID = "com.leaf.reposhell"
    public static let finderSyncBundleID = "com.leaf.reposhell.FinderSync"
    public static let developmentTeamID = "YM3PT5F5G4"
    public static let appGroupID = "\(developmentTeamID).\(mainBundleID)"
    public static let urlScheme = "reposhell"

    public static let developerName = "leaf"
    public static let developerEmail = "flying_butterfly@126.com"
    public static let defaultVersion = "0.1.5"
    public static let defaultBuildNumber = "1"
    public static let updaterAppSlug = "repo-shell"
    public static let defaultUpdaterManifestURL = "https://leafserver.work:9443/downloads/repo-shell/darwin/latest.json"
    public static let defaultUpdaterPublicKey = "rsItrY+oh3/oubEbkG/Se0hN49JiYcZStgFfY86Tuno="
    public static let githubRepo = "backkom/repo-shell"
    public static let copyright = "Copyright © 2026 leaf (flying_butterfly@126.com)"

    public static var currentVersion: String {
        if let ver = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !ver.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ver
        }
        return defaultVersion
    }

    public static var currentBuildNumber: String {
        if let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
           !build.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return build
        }
        return defaultBuildNumber
    }

    public static var updaterManifestURL: URL {
        if let raw = Bundle.main.object(forInfoDictionaryKey: "RepoShellUpdaterManifestURL") as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !trimmed.hasPrefix("$("), let url = URL(string: trimmed) {
                return url
            }
        }
        return URL(string: defaultUpdaterManifestURL)!
    }

    public static var updaterPublicKey: String {
        if let raw = Bundle.main.object(forInfoDictionaryKey: "RepoShellUpdaterPublicKey") as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !trimmed.hasPrefix("$(") {
                return trimmed
            }
        }
        return defaultUpdaterPublicKey
    }

    public static var currentBuildTimeUnix: Int64 {
        if let num = Bundle.main.object(forInfoDictionaryKey: "RepoShellBuildTimeUnix") as? NSNumber {
            return num.int64Value
        }
        if let raw = Bundle.main.object(forInfoDictionaryKey: "RepoShellBuildTimeUnix") as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !trimmed.hasPrefix("$("), let parsed = Int64(trimmed) {
                return parsed
            }
        }
        return 0
    }

    public static var currentBuildPubDate: String? {
        if let raw = Bundle.main.object(forInfoDictionaryKey: "RepoShellBuildPubDate") as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !trimmed.hasPrefix("$(") {
                return trimmed
            }
        }
        return nil
    }

    public static var currentBuildTimestampMs: Int64? {
        if let pubDateMs = UpdateTimestampParser.parseISO8601Milliseconds(currentBuildPubDate) {
            return pubDateMs
        }
        let unix = currentBuildTimeUnix
        return unix > 0 ? unix * 1000 : nil
    }

    public static var currentArchitecturePlatformKey: String {
        #if arch(arm64)
        return "darwin-aarch64"
        #else
        return "darwin-x86_64"
        #endif
    }

    public static var githubRepoSlug: String {
        if let slug = Bundle.main.object(forInfoDictionaryKey: "RepoShellGitHubRepo") as? String,
           !slug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return slug.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return githubRepo
    }

    public static var githubRepositoryURL: URL {
        URL(string: "https://github.com/\(githubRepoSlug)")!
    }

    public static let credentialHelperName = "git-credential-reposhell"
    public static let askpassHelperName = "reposhell-askpass"

    public static let keychainGitService = "\(mainBundleID).git.password"
    public static let keychainSshService = "\(mainBundleID).ssh.passphrase"

    public static var isSandboxed: Bool {
        ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
    }

    public static var groupContainerURL: URL {
        if isSandboxed,
           let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
            return url
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Group Containers", isDirectory: true)
            .appendingPathComponent(appGroupID, isDirectory: true)
    }

    public enum DistributedNotification: String {
        case configDidUpdate = "com.leaf.reposhell.configDidUpdate"
        case statusDidUpdate = "com.leaf.reposhell.statusDidUpdate"
        case requestRefresh = "com.leaf.reposhell.requestRefresh"
        case diffLaterDidUpdate = "com.leaf.reposhell.diffLaterDidUpdate"
        case actionTriggered = "com.leaf.reposhell.actionTriggered"
        case updateStateDidUpdate = "com.leaf.reposhell.updateStateDidUpdate"

        public var cfName: Notification.Name {
            Notification.Name(rawValue)
        }
    }

    public static func postDistributed(_ notification: DistributedNotification, userInfo: [AnyHashable: Any]? = nil) {
        DistributedNotificationCenter.default().postNotificationName(
            notification.cfName,
            object: mainBundleID,
            userInfo: userInfo,
            deliverImmediately: true
        )
    }
}

public enum PathUtils {
    public static func normalize(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        var result = url.path
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    public static func normalizeRemotePath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        var collapsed = ""
        collapsed.reserveCapacity(trimmed.count)
        var previousWasSlash = false
        for ch in trimmed {
            if ch == "/" {
                if !previousWasSlash {
                    collapsed.append(ch)
                }
                previousWasSlash = true
            } else {
                collapsed.append(ch)
                previousWasSlash = false
            }
        }

        let hasLeadingSlash = collapsed.hasPrefix("/")
        let hasTildePrefix = collapsed == "~" || collapsed.hasPrefix("~/")
        var segments: [String] = []
        for rawPart in collapsed.split(separator: "/", omittingEmptySubsequences: true) {
            let part = String(rawPart)
            if part == "." {
                continue
            }
            if part == ".." {
                if let last = segments.last, last != ".." && !(hasTildePrefix && segments.count == 1 && last == "~") {
                    segments.removeLast()
                } else if !hasLeadingSlash && !hasTildePrefix {
                    segments.append(part)
                }
                continue
            }
            segments.append(part)
        }

        if hasLeadingSlash {
            return segments.isEmpty ? "/" : "/" + segments.joined(separator: "/")
        }
        if hasTildePrefix {
            if segments.isEmpty || segments[0] != "~" {
                return segments.isEmpty ? "~" : "~/" + segments.joined(separator: "/")
            }
            return segments.count == 1 ? "~" : segments.joined(separator: "/")
        }
        return segments.isEmpty ? "." : segments.joined(separator: "/")
    }

    public static func repoHash(for repoPath: String) -> String {
        let key = repoPath.contains("://") ? repoPath : normalize(repoPath)
        let digest = SHA256.hash(data: Data(key.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    public static func relativePath(of childPath: String, inside rootPath: String) -> String? {
        let normChild = normalize(childPath)
        let normRoot = normalize(rootPath)
        if normChild == normRoot {
            return ""
        }
        let prefix = normRoot == "/" ? "/" : normRoot + "/"
        guard normChild.hasPrefix(prefix) else { return nil }
        return String(normChild.dropFirst(prefix.count))
    }

    public static func isPath(_ path: String, insideOrEqualTo root: String) -> Bool {
        relativePath(of: path, inside: root) != nil
    }
}

public enum UpdateTimestampParser {
    public static func parseISO8601Date(_ raw: String?) -> Date? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }

        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: trimmed) {
            return date
        }

        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: trimmed)
    }

    public static func parseISO8601Milliseconds(_ raw: String?) -> Int64? {
        guard let date = parseISO8601Date(raw) else {
            return nil
        }
        return Int64((date.timeIntervalSince1970 * 1000.0).rounded())
    }
}
