import Foundation
import RepoShellShared

public final class SSHGitExecutionBackend: GitExecutionBackend, @unchecked Sendable {
    public let isRemote: Bool = true

    public let hostConfig: SSHHostConfig
    private let runner: SSHCommandRunner
    private let credentials: RemoteCredentialHandler?

    public init(hostConfig: SSHHostConfig, runner: SSHCommandRunner? = nil, credentials: RemoteCredentialHandler? = nil) {
        self.hostConfig = hostConfig
        self.runner = runner ?? SSHCommandRunner(hostConfig: hostConfig)
        self.credentials = credentials
    }

    static func gitCommandNeedsRemoteCredentials(_ arguments: [String]) -> Bool {
        var i = 0
        while i < arguments.count {
            let arg = arguments[i]
            if arg == "-c" || arg == "-C" || arg == "--git-dir" || arg == "--work-tree" {
                i += 2
                continue
            }
            if arg == "--" {
                i += 1
                break
            }
            if arg.hasPrefix("-") {
                i += 1
                continue
            }
            break
        }
        guard i < arguments.count else { return false }
        let cmd = arguments[i]
        let subcmd = i + 1 < arguments.count ? arguments[i + 1] : nil
        return ["fetch", "pull", "push", "clone", "ls-remote"].contains(cmd)
            || (cmd == "submodule" && (subcmd == "add" || subcmd == "update"))
    }

    public func runGit(
        repoPath: String?,
        arguments: [String],
        extraEnv: [String: String] = [:],
        standardInput: Data? = nil,
        onOutputLine: (@Sendable (String, Bool) -> Void)? = nil
    ) async throws -> ProcessOutput {
        var env = extraEnv
        env["GIT_TERMINAL_PROMPT"] = "0"
        if let credentials, standardInput == nil, Self.gitCommandNeedsRemoteCredentials(arguments) {
            var rejected: [String: String] = [:]
            var skipNative = false
            var retriedControlSocket = false
            var attempt = 0
            let maxAttempts = 4
            while attempt < maxAttempts {
                let exchange = GitCredentialExchange(handler: credentials, skipNative: skipNative)
                let options = ["-c", "credential.helper=", "-c", "credential.helper=\(exchange.helper)",
                               "-c", "fetch.parallel=1", "-c", "submodule.fetchJobs=1"]
                let script = SSHCommandRunner.buildCommandScript(
                    executable: "git", arguments: options + arguments,
                    workingDirectory: repoPath, environment: env
                ) + " 3<&0 </dev/null"
                let outcome = try await exchange.run(previousFailures: rejected, onOutputLine: onOutputLine) { input, callback in
                    try await self.runner.runRawScript(script, interactiveInput: input, onOutputLine: callback)
                }
                if outcome.output.exitCode == 255
                    && !retriedControlSocket
                    && runner.shouldRetryStaleControlSocket(stderr: outcome.output.stderrString) {
                    retriedControlSocket = true
                    continue
                }
                guard outcome.output.exitCode != 0, outcome.hasRejections, attempt < maxAttempts - 1 else {
                    return outcome.output
                }
                for (key, username) in outcome.rejectedHelperCredentials {
                    rejected[key] = username
                }
                skipNative = true
                attempt += 1
            }
        }
        return try await runner.runExecutable(
            "git",
            arguments: arguments,
            workingDirectory: repoPath,
            environment: env,
            standardInput: standardInput,
            onOutputLine: onOutputLine
        )
    }

    public func detectRepoState(repoPath: String) async -> VcsRepoState {
        let norm = PathUtils.normalizeRemotePath(repoPath)
        let qRepo = SSHCommandRunner.shellQuote(norm)
        let script = """
        \(SSHCommandRunner.remotePathPrefix)
        REPO=\(qRepo)
        DOTGIT="$REPO/.git"
        GITDIR=""
        if [ -d "$DOTGIT" ]; then
          GITDIR="$DOTGIT"
        elif [ -f "$DOTGIT" ]; then
          LINE=$(head -n 1 -- "$DOTGIT" 2>/dev/null)
          case "$LINE" in
            gitdir:*)
              TARGET=${LINE#gitdir:}
              TARGET=$(printf '%s' "$TARGET" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
              case "$TARGET" in
                /*) GITDIR="$TARGET" ;;
                *) GITDIR="$REPO/$TARGET" ;;
              esac
              ;;
          esac
        fi
        if [ -z "$GITDIR" ]; then
          echo "normal"
          exit 0
        fi
        if [ -e "$GITDIR/MERGE_HEAD" ]; then
          echo "merging"
        elif [ -e "$GITDIR/rebase-merge" ] || [ -e "$GITDIR/rebase-apply" ]; then
          echo "rebasing"
        elif [ -e "$GITDIR/CHERRY_PICK_HEAD" ]; then
          echo "cherryPicking"
        elif [ -e "$GITDIR/REVERT_HEAD" ]; then
          echo "reverting"
        elif [ -e "$GITDIR/BISECT_LOG" ]; then
          echo "bisecting"
        else
          echo "normal"
        fi
        """
        guard let out = try? await runner.runRawScript(script), out.exitCode == 0 else {
            return .normal
        }
        let raw = out.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        return VcsRepoState(rawValue: raw) ?? .normal
    }

    public func statFiles(paths: [String]) async -> [String: GitFileStat] {
        guard !paths.isEmpty else { return [:] }
        var lines: [String] = [SSHCommandRunner.remotePathPrefix]
        for (idx, raw) in paths.enumerated() {
            let norm = PathUtils.normalizeRemotePath(raw)
            let q = SSHCommandRunner.shellQuote(norm)
            lines.append("""
            P=\(q)
            if [ -e "$P" ]; then
              if [ -d "$P" ]; then ISDIR=1; else ISDIR=0; fi
              INFO=$(stat -f '%z %m' "$P" 2>/dev/null || stat -c '%s %Y' "$P" 2>/dev/null || echo '0 0')
              set -- $INFO
              printf '%d\t1\t%s\t%s\t%s\n' \(idx) "$ISDIR" "${1:-0}" "${2:-0}"
            else
              printf '%d\t0\t0\t0\t0\n' \(idx)
            fi
            """)
        }
        let script = lines.joined(separator: "\n")
        guard let out = try? await runner.runRawScript(script), out.exitCode == 0 else {
            return [:]
        }

        var result: [String: GitFileStat] = [:]
        result.reserveCapacity(paths.count)
        for row in out.stdoutString.split(separator: "\n") {
            let cols = row.split(separator: "\t", omittingEmptySubsequences: false)
            guard cols.count >= 5, let idx = Int(cols[0]), idx >= 0, idx < paths.count else { continue }
            let path = paths[idx]
            let exists = cols[1] == "1"
            let isDir = cols[2] == "1"
            let size = Int64(cols[3])
            let ts = TimeInterval(cols[4]).map { Date(timeIntervalSince1970: $0) }
            result[path] = GitFileStat(
                exists: exists,
                isDirectory: isDir,
                fileSize: exists && !isDir ? size : nil,
                modificationDate: exists ? ts : nil
            )
        }
        return result
    }

    public func fileExists(paths: [String]) async -> [String: Bool] {
        guard !paths.isEmpty else { return [:] }
        var lines: [String] = [SSHCommandRunner.remotePathPrefix]
        for (idx, raw) in paths.enumerated() {
            let q = SSHCommandRunner.shellQuote(PathUtils.normalizeRemotePath(raw))
            lines.append("if [ -e \(q) ]; then printf '%d\\t1\\n' \(idx); else printf '%d\\t0\\n' \(idx); fi")
        }
        guard let out = try? await runner.runRawScript(lines.joined(separator: "\n")), out.exitCode == 0 else {
            return [:]
        }
        var result: [String: Bool] = [:]
        for row in out.stdoutString.split(separator: "\n") {
            let cols = row.split(separator: "\t")
            guard cols.count == 2, let idx = Int(cols[0]), idx >= 0, idx < paths.count else { continue }
            result[paths[idx]] = cols[1] == "1"
        }
        return result
    }

    public func readFile(path: String, maxBytes: Int) async throws -> Data? {
        let norm = PathUtils.normalizeRemotePath(path)
        let q = SSHCommandRunner.shellQuote(norm)
        let limit = max(0, maxBytes)
        let script = """
        \(SSHCommandRunner.remotePathPrefix)
        P=\(q)
        [ -f "$P" ] || exit 44
        exec head -c \(limit) < "$P"
        """
        let out = try await runner.runRawScript(script)
        if out.exitCode == 44 {
            return nil
        }
        guard out.exitCode == 0 else {
            throw VcsError.commandFailed(
                command: "ssh readFile \(norm)",
                exitCode: out.exitCode,
                stderr: out.stderrString,
                stdout: out.stdoutString
            )
        }
        return out.stdoutData
    }

    public func writeFile(path: String, data: Data) async throws {
        let norm = PathUtils.normalizeRemotePath(path)
        let q = SSHCommandRunner.shellQuote(norm)
        let script = """
        \(SSHCommandRunner.remotePathPrefix)
        P=\(q)
        mkdir -p -- "$(dirname -- "$P")" && cat > "$P"
        """
        let out = try await runner.runRawScript(script, standardInput: data)
        guard out.exitCode == 0 else {
            throw VcsError.commandFailed(
                command: "ssh writeFile \(norm)",
                exitCode: out.exitCode,
                stderr: out.stderrString,
                stdout: out.stdoutString
            )
        }
    }

    public func deleteFiles(paths: [String], insideRepo: String, useTrash: Bool) async throws {
        let normRepo = PathUtils.normalizeRemotePath(insideRepo)
        let normalizedTargets = paths.map { PathUtils.normalizeRemotePath($0) }.filter { !$0.isEmpty }
        guard !normalizedTargets.isEmpty else { return }

        for target in normalizedTargets {
            guard PathUtils.isPath(target, insideOrEqualTo: normRepo) else {
                throw VcsError.invalidState("Refusing to delete path outside repository root: \(target)")
            }
            if target == normRepo {
                throw VcsError.invalidState("Refusing to delete repository root directly: \(target)")
            }
        }

        let quoted = normalizedTargets.map { SSHCommandRunner.shellQuote($0) }.joined(separator: " ")
        let script = """
        \(SSHCommandRunner.remotePathPrefix)
        exec rm -rf -- \(quoted)
        """
        let out = try await runner.runRawScript(script)
        guard out.exitCode == 0 else {
            throw VcsError.commandFailed(
                command: "ssh deleteFiles",
                exitCode: out.exitCode,
                stderr: out.stderrString,
                stdout: out.stdoutString
            )
        }
    }
}
