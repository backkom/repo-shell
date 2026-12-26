import Foundation
import CryptoKit
import RepoShellShared

public final class SSHConnectionPool: @unchecked Sendable {
    public static let shared = SSHConnectionPool()

    private struct SocketEntry {
        let socketPath: String
        let destination: String
        let port: Int?
        let identityFile: String
    }

    private let lock = NSLock()
    private var entries: [String: SocketEntry] = [:]

    public init() {}

    public func socketPath(for hostConfig: SSHHostConfig) -> String {
        let digest = SHA256.hash(data: Data(hostConfig.normalizedKey.utf8))
        let hex = digest.prefix(6).map { String(format: "%02x", $0) }.joined()
        let path = "/tmp/rs-ssh-\(hex).sock"
        lock.withLock {
            entries[hostConfig.normalizedKey] = SocketEntry(
                socketPath: path,
                destination: hostConfig.sshDestination,
                port: hostConfig.port,
                identityFile: hostConfig.identityFile
            )
        }
        return path
    }

    public func removeSocketIfExists(at socketPath: String) {
        try? FileManager.default.removeItem(atPath: socketPath)
    }

    public func close(for hostConfig: SSHHostConfig) {
        let entry = lock.withLock { entries.removeValue(forKey: hostConfig.normalizedKey) }
        if let entry {
            terminateControlSocket(entry)
        }
    }

    public func closeAll() {
        let allEntries = lock.withLock { () -> [SocketEntry] in
            let copy = Array(entries.values)
            entries.removeAll()
            return copy
        }
        for entry in allEntries {
            terminateControlSocket(entry)
        }
    }

    private func terminateControlSocket(_ entry: SocketEntry) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        var args = [
            "-O", "exit",
            "-o", "ControlPath=\(entry.socketPath)",
            "-o", "LogLevel=ERROR"
        ]
        if let port = entry.port {
            args.append(contentsOf: ["-p", String(port)])
        }
        if !entry.identityFile.isEmpty {
            let expanded = (entry.identityFile as NSString).expandingTildeInPath
            args.append(contentsOf: ["-i", expanded])
        }
        args.append(entry.destination)
        proc.arguments = args
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()
        removeSocketIfExists(at: entry.socketPath)
    }
}

public final class SSHCommandRunner: @unchecked Sendable {
    public static let remotePathPrefix = "export PATH=\"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH\""

    public let hostConfig: SSHHostConfig
    private let pool: SSHConnectionPool

    public init(hostConfig: SSHHostConfig, pool: SSHConnectionPool = .shared) {
        self.hostConfig = hostConfig
        self.pool = pool
    }

    public static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func isValidEnvKey(_ key: String) -> Bool {
        guard let first = key.unicodeScalars.first else { return false }
        let isFirstValid = (first >= "A" && first <= "Z")
            || (first >= "a" && first <= "z")
            || first == "_"
        guard isFirstValid else { return false }
        return key.unicodeScalars.allSatisfy {
            ($0 >= "A" && $0 <= "Z")
                || ($0 >= "a" && $0 <= "z")
                || ($0 >= "0" && $0 <= "9")
                || $0 == "_"
        }
    }

    public static func buildCommandScript(
        executable: String,
        arguments: [String],
        workingDirectory: String?,
        environment: [String: String] = [:]
    ) -> String {
        var segments: [String] = [remotePathPrefix]

        if let rawWD = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawWD.isEmpty {
            let normWD = PathUtils.normalizeRemotePath(rawWD)
            segments.append("cd -- \(shellQuote(normWD))")
        }

        var envTokens: [String] = ["LC_ALL=en_US.UTF-8"]
        for key in environment.keys.sorted() {
            guard key != "LC_ALL", isValidEnvKey(key), let val = environment[key] else { continue }
            envTokens.append("\(key)=\(shellQuote(val))")
        }

        let cmdTokens = ([executable] + arguments).map { shellQuote($0) }.joined(separator: " ")
        segments.append("exec env \(envTokens.joined(separator: " ")) \(cmdTokens)")
        return segments.joined(separator: " && ")
    }

    public func runRawScript(
        _ script: String,
        standardInput: Data? = nil,
        interactiveInput: Pipe? = nil,
        onOutputLine: (@Sendable (String, Bool) -> Void)? = nil
    ) async throws -> ProcessOutput {
        try Task.checkCancellation()
        let sockPath = pool.socketPath(for: hostConfig)
        let args = sshArguments(controlPath: sockPath, remoteCommand: script)
        let sshURL = URL(fileURLWithPath: "/usr/bin/ssh")

        let firstOutput = try await ProcessRunner.run(
            executableURL: sshURL,
            arguments: args,
            workingDirectory: nil,
            environment: nil,
            standardInputData: standardInput,
            interactiveInput: interactiveInput,
            onOutputLine: onOutputLine
        )

        if firstOutput.exitCode == 255 && shouldRetryStaleControlSocket(stderr: firstOutput.stderrString) {
            pool.removeSocketIfExists(at: sockPath)
            if interactiveInput == nil {
                return try await ProcessRunner.run(
                    executableURL: sshURL,
                    arguments: args,
                    workingDirectory: nil,
                    environment: nil,
                    standardInputData: standardInput,
                    onOutputLine: onOutputLine
                )
            }
        }

        return firstOutput
    }

    public func runExecutable(
        _ executable: String,
        arguments: [String],
        workingDirectory: String?,
        environment: [String: String] = [:],
        standardInput: Data? = nil,
        onOutputLine: (@Sendable (String, Bool) -> Void)? = nil
    ) async throws -> ProcessOutput {
        let script = Self.buildCommandScript(
            executable: executable,
            arguments: arguments,
            workingDirectory: workingDirectory,
            environment: environment
        )
        return try await runRawScript(
            script,
            standardInput: standardInput,
            onOutputLine: onOutputLine
        )
    }

    private func sshArguments(controlPath: String, remoteCommand: String) -> [String] {
        var args: [String] = [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=30",
            "-o", "ServerAliveCountMax=3",
            "-o", "ControlMaster=auto",
            "-o", "ControlPath=\(controlPath)",
            "-o", "ControlPersist=120",
            "-o", "LogLevel=ERROR",
            "-T"
        ]
        if let port = hostConfig.port {
            args.append(contentsOf: ["-p", String(port)])
        }
        if !hostConfig.identityFile.isEmpty {
            let expanded = (hostConfig.identityFile as NSString).expandingTildeInPath
            args.append(contentsOf: ["-i", expanded])
        }
        args.append(hostConfig.sshDestination)
        args.append(remoteCommand)
        return args
    }

    func shouldRetryStaleControlSocket(stderr: String) -> Bool {
        let lower = stderr.lowercased()
        let controlIndicators = [
            "control socket",
            "controlpath",
            "mux_client",
            "shared connection",
            "muxserver"
        ]
        return controlIndicators.contains { lower.contains($0) }
    }
}
