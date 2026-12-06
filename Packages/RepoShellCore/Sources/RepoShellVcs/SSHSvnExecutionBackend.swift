import Foundation
import RepoShellShared

public final class SSHSvnExecutionBackend: SvnExecutionBackend, @unchecked Sendable {
    public let isRemote: Bool = true

    public let hostConfig: SSHHostConfig
    private let runner: SSHCommandRunner

    public init(hostConfig: SSHHostConfig, runner: SSHCommandRunner? = nil) {
        self.hostConfig = hostConfig
        self.runner = runner ?? SSHCommandRunner(hostConfig: hostConfig)
    }

    public func resolvedBinaryDisplay(toolName: String) -> String {
        "ssh:\(toolName)"
    }

    public func hasSvnmucc() async -> Bool {
        let script = """
        \(SSHCommandRunner.remotePathPrefix)
        command -v svnmucc >/dev/null 2>&1
        """
        guard let out = try? await runner.runRawScript(script) else {
            return false
        }
        return out.exitCode == 0
    }

    public func runTool(
        toolName: String,
        arguments: [String],
        workingDirectory: String?,
        environment: [String: String],
        standardInput: Data? = nil,
        onOutputLine: (@Sendable (String, Bool) -> Void)? = nil
    ) async throws -> ProcessOutput {
        try await runner.runExecutable(
            toolName,
            arguments: arguments,
            workingDirectory: workingDirectory,
            environment: environment,
            standardInput: standardInput,
            onOutputLine: onOutputLine
        )
    }

    public func runToolWithTempFileArgument(
        toolName: String,
        argumentsBeforeFile: [String],
        argumentsAfterFile: [String],
        fileContent: String,
        workingDirectory: String?,
        environment: [String: String],
        onOutputLine: (@Sendable (String, Bool) -> Void)? = nil
    ) async throws -> ProcessOutput {
        try Task.checkCancellation()
        var parts: [String] = [SSHCommandRunner.remotePathPrefix]
        if let rawWD = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawWD.isEmpty {
            let normWD = PathUtils.normalizeRemotePath(rawWD)
            parts.append("cd -- \(SSHCommandRunner.shellQuote(normWD))")
        }

        var envTokens: [String] = ["LC_ALL=en_US.UTF-8"]
        for key in environment.keys.sorted() {
            guard key != "LC_ALL", SSHCommandRunner.isValidEnvKey(key), let val = environment[key] else { continue }
            envTokens.append("\(key)=\(SSHCommandRunner.shellQuote(val))")
        }

        let beforeTokens = ([toolName] + argumentsBeforeFile).map { SSHCommandRunner.shellQuote($0) }.joined(separator: " ")
        let afterTokens = argumentsAfterFile.map { SSHCommandRunner.shellQuote($0) }.joined(separator: " ")
        let cmdLine = afterTokens.isEmpty
            ? "env \(envTokens.joined(separator: " ")) \(beforeTokens) \"$TMPFILE\""
            : "env \(envTokens.joined(separator: " ")) \(beforeTokens) \"$TMPFILE\" \(afterTokens)"

        let setupBlock = parts.joined(separator: " && ")
        let script = """
        \(setupBlock) && \
        TMPFILE=$(mktemp /tmp/rs-svn-arg.XXXXXX) && \
        trap 'rm -f "$TMPFILE"' EXIT && \
        cat > "$TMPFILE" && \
        \(cmdLine)
        """

        return try await runner.runRawScript(
            script,
            standardInput: Data(fileContent.utf8),
            onOutputLine: onOutputLine
        )
    }

    public func runSvnRawToFile(
        arguments: [String],
        workingDirectory: String?,
        environment: [String: String],
        outputFileURL: URL
    ) async throws -> ProcessOutput {
        let out = try await runTool(
            toolName: "svn",
            arguments: arguments,
            workingDirectory: workingDirectory,
            environment: environment
        )
        if out.exitCode == 0 {
            let fm = FileManager.default
            let parent = outputFileURL.deletingLastPathComponent()
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            try out.stdoutData.write(to: outputFileURL, options: .atomic)
        }
        return out
    }

    public func pathExists(_ path: String) async -> Bool {
        let norm = PathUtils.normalizeRemotePath(path)
        let script = """
        \(SSHCommandRunner.remotePathPrefix)
        [ -e \(SSHCommandRunner.shellQuote(norm)) ]
        """
        guard let out = try? await runner.runRawScript(script) else { return false }
        return out.exitCode == 0
    }

    public func pathIsDirectory(_ path: String) async -> Bool {
        let norm = PathUtils.normalizeRemotePath(path)
        let script = """
        \(SSHCommandRunner.remotePathPrefix)
        [ -d \(SSHCommandRunner.shellQuote(norm)) ]
        """
        guard let out = try? await runner.runRawScript(script) else { return false }
        return out.exitCode == 0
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
