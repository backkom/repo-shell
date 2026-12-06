import Foundation
import RepoShellShared

public struct SSHRemoteToolAvailability: Equatable, Sendable {
    public var hasGit: Bool
    public var hasSvn: Bool

    public init(hasGit: Bool, hasSvn: Bool) {
        self.hasGit = hasGit
        self.hasSvn = hasSvn
    }
}

public struct SSHRemoteDiscoveredRepo: Equatable, Sendable {
    public var path: String
    public var vcsType: VcsType

    public init(path: String, vcsType: VcsType) {
        self.path = PathUtils.normalizeRemotePath(path)
        self.vcsType = vcsType
    }
}

public struct SSHRemoteScanResult: Equatable, Sendable {
    public var host: SSHHostConfig
    public var resolvedRootPath: String
    public var availability: SSHRemoteToolAvailability
    public var discoveredRepositories: [SSHRemoteDiscoveredRepo]
    public var skippedGitCount: Int
    public var skippedSvnCount: Int
    public var warnings: [String]

    public init(
        host: SSHHostConfig,
        resolvedRootPath: String,
        availability: SSHRemoteToolAvailability,
        discoveredRepositories: [SSHRemoteDiscoveredRepo],
        skippedGitCount: Int = 0,
        skippedSvnCount: Int = 0,
        warnings: [String] = []
    ) {
        self.host = host
        self.resolvedRootPath = PathUtils.normalizeRemotePath(resolvedRootPath)
        self.availability = availability
        self.discoveredRepositories = discoveredRepositories
        self.skippedGitCount = skippedGitCount
        self.skippedSvnCount = skippedSvnCount
        self.warnings = warnings
    }
}

public struct SSHRemoteProbeResult: Equatable, Sendable {
    public var repository: SSHRemoteDiscoveredRepo?
    public var resolvedPath: String
    public var availability: SSHRemoteToolAvailability
    public var warning: String?

    public init(
        repository: SSHRemoteDiscoveredRepo?,
        resolvedPath: String,
        availability: SSHRemoteToolAvailability,
        warning: String? = nil
    ) {
        self.repository = repository
        self.resolvedPath = PathUtils.normalizeRemotePath(resolvedPath)
        self.availability = availability
        self.warning = warning
    }
}

public enum SSHWorkspaceScanner {
    public static func scan(
        host: SSHHostConfig,
        rootPath: String,
        maxDepth: Int = 3,
        runner: SSHCommandRunner? = nil
    ) async throws -> SSHRemoteScanResult {
        let clampedDepth = max(1, min(maxDepth, 8))
        let trimmedRoot = rootPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRoot.isEmpty else {
            throw VcsError.invalidState("Remote directory path cannot be empty.")
        }

        let effectiveRunner = runner ?? SSHCommandRunner(hostConfig: host)
        let qRoot = SSHCommandRunner.shellQuote(trimmedRoot)

        let script = """
        \(SSHCommandRunner.remotePathPrefix)
        if [ -n "${ZSH_VERSION:-}" ]; then setopt nonomatch 2>/dev/null || true; fi
        RAW_ROOT=\(qRoot)
        case "$RAW_ROOT" in
          "~") TARGET="$HOME" ;;
          "~/"*) TARGET="$HOME/${RAW_ROOT#"~/"}" ;;
          *) TARGET="$RAW_ROOT" ;;
        esac
        if [ ! -d "$TARGET" ]; then
          printf 'ERR_NOT_FOUND\t%s\n' "$RAW_ROOT"
          exit 0
        fi
        ROOT=$(CDPATH= cd -- "$TARGET" 2>/dev/null && pwd -P)
        if [ -z "$ROOT" ]; then
          printf 'ERR_NOT_FOUND\t%s\n' "$RAW_ROOT"
          exit 0
        fi
        printf 'ROOT\t%s\n' "$ROOT"

        HAS_GIT=0
        HAS_SVN=0
        command -v git >/dev/null 2>&1 && HAS_GIT=1
        command -v svn >/dev/null 2>&1 && HAS_SVN=1
        printf 'TOOL\tgit\t%s\n' "$HAS_GIT"
        printf 'TOOL\tsvn\t%s\n' "$HAS_SVN"

        scan_dir() {
          case "$1" in
            /) P="" ;;
            *) P="$1" ;;
          esac
          if [ -e "$P/.git" ]; then
            printf 'REPO\tgit\t%s\n' "$1"
            return 0
          fi
          if [ -e "$P/.svn" ]; then
            printf 'REPO\tsvn\t%s\n' "$1"
            return 0
          fi
          if [ "$2" -ge "$3" ]; then
            return 0
          fi
          for entry in "$P"/*; do
            [ -e "$entry" ] || [ -L "$entry" ] || continue
            [ -L "$entry" ] && continue
            [ -d "$entry" ] || continue
            name=${entry##*/}
            case "$name" in
              node_modules|build|DerivedData|Pods|target) continue ;;
            esac
            scan_dir "$entry" "$(($2 + 1))" "$3"
          done
        }

        scan_dir "$ROOT" 0 \(clampedDepth)
        """

        let out = try await effectiveRunner.runRawScript(script)
        guard out.exitCode == 0 else {
            let detail = out.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            throw VcsError.commandFailed(
                command: "ssh scan \(host.displayLabel)",
                exitCode: out.exitCode,
                stderr: detail.isEmpty ? "SSH command failed" : detail,
                stdout: out.stdoutString
            )
        }
        return try parseScanOutput(out.stdoutString, host: host)
    }

    public static func parseScanOutput(_ stdout: String, host: SSHHostConfig) throws -> SSHRemoteScanResult {
        var resolvedRoot: String?
        var hasGit = false
        var hasSvn = false
        var rawGitPaths: [String] = []
        var rawSvnPaths: [String] = []
        var missingPath: String?

        for lineSub in stdout.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = lineSub.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard let tag = parts.first else { continue }
            switch tag {
            case "ERR_NOT_FOUND":
                missingPath = parts.count > 1 ? parts[1] : ""
            case "ROOT":
                if parts.count > 1 {
                    resolvedRoot = PathUtils.normalizeRemotePath(parts[1])
                }
            case "TOOL":
                if parts.count >= 3 {
                    let installed = parts[2].trimmingCharacters(in: .whitespacesAndNewlines) == "1"
                    if parts[1] == "git" {
                        hasGit = installed
                    } else if parts[1] == "svn" {
                        hasSvn = installed
                    }
                }
            case "REPO":
                if parts.count >= 3 {
                    let repoPath = PathUtils.normalizeRemotePath(parts[2])
                    if parts[1] == "git" {
                        rawGitPaths.append(repoPath)
                    } else if parts[1] == "svn" {
                        rawSvnPaths.append(repoPath)
                    }
                }
            default:
                break
            }
        }

        if let missingPath {
            throw VcsError.invalidState("Remote directory does not exist on \(host.displayLabel): \(missingPath)")
        }

        guard let root = resolvedRoot, !root.isEmpty else {
            throw VcsError.invalidState("Failed to resolve remote directory path on \(host.displayLabel).")
        }

        let availability = SSHRemoteToolAvailability(hasGit: hasGit, hasSvn: hasSvn)
        var discovered: [SSHRemoteDiscoveredRepo] = []
        var skippedGit = 0
        var skippedSvn = 0
        var warnings: [String] = []

        if hasGit {
            discovered.append(contentsOf: rawGitPaths.map { SSHRemoteDiscoveredRepo(path: $0, vcsType: .git) })
        } else {
            skippedGit = rawGitPaths.count
        }

        if hasSvn {
            discovered.append(contentsOf: rawSvnPaths.map { SSHRemoteDiscoveredRepo(path: $0, vcsType: .svn) })
        } else {
            skippedSvn = rawSvnPaths.count
        }

        let isZh = isChineseUI()
        if !hasGit && !hasSvn {
            if isZh {
                warnings.append("远端主机 \(host.displayLabel) 未安装 git 和 svn，已跳过该目录下的全部仓库（Git: \(skippedGit) 个，SVN: \(skippedSvn) 个）。")
            } else {
                warnings.append("Remote host \(host.displayLabel) has neither git nor svn installed; skipped all repositories (Git: \(skippedGit), SVN: \(skippedSvn)).")
            }
        } else {
            if !hasGit {
                if skippedGit > 0 {
                    warnings.append(isZh
                        ? "远端主机 \(host.displayLabel) 未安装 git，已跳过 \(skippedGit) 个 Git 仓库。"
                        : "Remote host \(host.displayLabel) does not have git installed; skipped \(skippedGit) Git repository(ies).")
                } else {
                    warnings.append(isZh
                        ? "远端主机 \(host.displayLabel) 未安装 git，Git 仓库将被跳过。"
                        : "Remote host \(host.displayLabel) does not have git installed; Git repositories will be skipped.")
                }
            }
            if !hasSvn {
                if skippedSvn > 0 {
                    warnings.append(isZh
                        ? "远端主机 \(host.displayLabel) 未安装 svn，已跳过 \(skippedSvn) 个 SVN 工作副本。"
                        : "Remote host \(host.displayLabel) does not have svn installed; skipped \(skippedSvn) SVN working copy(ies).")
                } else {
                    warnings.append(isZh
                        ? "远端主机 \(host.displayLabel) 未安装 svn，SVN 工作副本将被跳过。"
                        : "Remote host \(host.displayLabel) does not have svn installed; SVN working copies will be skipped.")
                }
            }
        }

        return SSHRemoteScanResult(
            host: host,
            resolvedRootPath: root,
            availability: availability,
            discoveredRepositories: discovered,
            skippedGitCount: skippedGit,
            skippedSvnCount: skippedSvn,
            warnings: warnings
        )
    }

    public static func probeSingleRepository(
        host: SSHHostConfig,
        path: String,
        runner: SSHCommandRunner? = nil
    ) async throws -> SSHRemoteProbeResult {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw VcsError.invalidState("Remote repository path cannot be empty.")
        }

        let effectiveRunner = runner ?? SSHCommandRunner(hostConfig: host)
        let qPath = SSHCommandRunner.shellQuote(trimmed)

        let script = """
        \(SSHCommandRunner.remotePathPrefix)
        RAW_PATH=\(qPath)
        case "$RAW_PATH" in
          "~") TARGET="$HOME" ;;
          "~/"*) TARGET="$HOME/${RAW_PATH#"~/"}" ;;
          *) TARGET="$RAW_PATH" ;;
        esac
        if [ ! -e "$TARGET" ]; then
          printf 'ERR_NOT_FOUND\t%s\n' "$RAW_PATH"
          exit 0
        fi
        if [ -f "$TARGET" ]; then
          TARGET=$(dirname -- "$TARGET")
        fi
        RESOLVED=$(CDPATH= cd -- "$TARGET" 2>/dev/null && pwd -P)
        if [ -z "$RESOLVED" ]; then
          printf 'ERR_NOT_FOUND\t%s\n' "$RAW_PATH"
          exit 0
        fi
        printf 'ROOT\t%s\n' "$RESOLVED"

        HAS_GIT=0
        HAS_SVN=0
        command -v git >/dev/null 2>&1 && HAS_GIT=1
        command -v svn >/dev/null 2>&1 && HAS_SVN=1
        printf 'TOOL\tgit\t%s\n' "$HAS_GIT"
        printf 'TOOL\tsvn\t%s\n' "$HAS_SVN"

        GIT_ROOT=""
        if [ "$HAS_GIT" -eq 1 ]; then
          GIT_ROOT=$(git -C "$RESOLVED" rev-parse --show-toplevel 2>/dev/null || true)
        fi
        if [ -n "$GIT_ROOT" ]; then
          printf 'DETECTED\tgit\t%s\n' "$GIT_ROOT"
          exit 0
        fi

        SVN_ROOT=""
        if [ "$HAS_SVN" -eq 1 ]; then
          SVN_ROOT=$(svn info --show-item wc-root "$RESOLVED" 2>/dev/null || true)
        fi
        if [ -n "$SVN_ROOT" ]; then
          printf 'DETECTED\tsvn\t%s\n' "$SVN_ROOT"
          exit 0
        fi

        CUR="$RESOLVED"
        while true; do
          case "$CUR" in
            /) P="" ;;
            *) P="$CUR" ;;
          esac
          if [ -e "$P/.git" ]; then
            printf 'MARKER\tgit\t%s\n' "$CUR"
            exit 0
          fi
          if [ -e "$P/.svn" ]; then
            printf 'MARKER\tsvn\t%s\n' "$CUR"
            exit 0
          fi
          [ "$CUR" = "/" ] && break
          CUR=$(dirname -- "$CUR")
        done
        """

        let out = try await effectiveRunner.runRawScript(script)
        guard out.exitCode == 0 else {
            let detail = out.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            throw VcsError.commandFailed(
                command: "ssh probe \(host.displayLabel)",
                exitCode: out.exitCode,
                stderr: detail.isEmpty ? "SSH command failed" : detail,
                stdout: out.stdoutString
            )
        }

        return try parseProbeOutput(out.stdoutString, host: host)
    }

    public static func parseProbeOutput(_ stdout: String, host: SSHHostConfig) throws -> SSHRemoteProbeResult {
        var resolvedPath: String?
        var missingPath: String?
        var hasGit = false
        var hasSvn = false
        var detectedType: VcsType?
        var detectedPath: String?
        var markerType: VcsType?
        var markerPath: String?

        for lineSub in stdout.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = lineSub.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard let tag = parts.first else { continue }
            switch tag {
            case "ERR_NOT_FOUND":
                missingPath = parts.count > 1 ? parts[1] : ""
            case "ROOT":
                if parts.count > 1 { resolvedPath = PathUtils.normalizeRemotePath(parts[1]) }
            case "TOOL":
                if parts.count >= 3 {
                    let installed = parts[2].trimmingCharacters(in: .whitespacesAndNewlines) == "1"
                    if parts[1] == "git" { hasGit = installed }
                    else if parts[1] == "svn" { hasSvn = installed }
                }
            case "DETECTED":
                if parts.count >= 3 {
                    detectedType = parts[1] == "svn" ? .svn : .git
                    detectedPath = PathUtils.normalizeRemotePath(parts[2])
                }
            case "MARKER":
                if parts.count >= 3 {
                    markerType = parts[1] == "svn" ? .svn : .git
                    markerPath = PathUtils.normalizeRemotePath(parts[2])
                }
            default:
                break
            }
        }

        if let missingPath {
            throw VcsError.invalidState("Remote path does not exist on \(host.displayLabel): \(missingPath)")
        }
        guard let root = resolvedPath, !root.isEmpty else {
            throw VcsError.invalidState("Failed to resolve remote path on \(host.displayLabel).")
        }

        let availability = SSHRemoteToolAvailability(hasGit: hasGit, hasSvn: hasSvn)
        let isZh = isChineseUI()

        if let detectedType, let detectedPath {
            return SSHRemoteProbeResult(
                repository: SSHRemoteDiscoveredRepo(path: detectedPath, vcsType: detectedType),
                resolvedPath: detectedPath,
                availability: availability
            )
        }

        if let markerType, let markerPath {
            let warning: String
            if markerType == .git {
                warning = isZh
                    ? "远端主机 \(host.displayLabel) 未安装 git，已跳过 Git 仓库：\(markerPath)"
                    : "Remote host \(host.displayLabel) does not have git installed; skipped Git repository at \(markerPath)."
            } else {
                warning = isZh
                    ? "远端主机 \(host.displayLabel) 未安装 svn，已跳过 SVN 工作副本：\(markerPath)"
                    : "Remote host \(host.displayLabel) does not have svn installed; skipped SVN working copy at \(markerPath)."
            }
            return SSHRemoteProbeResult(repository: nil, resolvedPath: markerPath, availability: availability, warning: warning)
        }

        if !hasGit && !hasSvn {
            let warning = isZh
                ? "远端主机 \(host.displayLabel) 未安装 git 和 svn，已跳过。"
                : "Remote host \(host.displayLabel) has neither git nor svn installed; skipped."
            return SSHRemoteProbeResult(repository: nil, resolvedPath: root, availability: availability, warning: warning)
        }

        throw VcsError.invalidRepository("\(host.displayLabel):\(root)")
    }

    private static func isChineseUI() -> Bool {
        let lang = SharedStorage.shared.loadConfig().preferences.language
        switch lang {
        case .zhHans:
            return true
        case .en:
            return false
        case .system:
            return (Locale.preferredLanguages.first ?? "en").hasPrefix("zh")
        }
    }
}
