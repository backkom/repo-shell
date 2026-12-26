import Foundation
import RepoShellShared

public struct RemoteCredentialTarget: Hashable, Sendable {
    public let scheme: String
    public let authority: String
    public var username: String

    public init?(url: String) {
        guard let parts = URLComponents(string: url),
              let scheme = parts.scheme?.lowercased(), ["http", "https", "svn"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.password == nil else { return nil }
        self.scheme = scheme
        let formattedHost = (host.contains(":") && !host.hasPrefix("[")) ? "[\(host)]" : host
        let defaultPort: Int? = switch scheme {
        case "http": 80
        case "https": 443
        case "svn": 3690
        default: nil
        }
        let portSuffix = parts.port.flatMap { $0 == defaultPort ? nil : ":\($0)" } ?? ""
        self.authority = formattedHost + portSuffix
        self.username = parts.user ?? ""
    }
}

public struct RemoteCredentialHandler: Sendable {
    public let request: @Sendable (RemoteCredentialTarget, String?) async throws -> AskpassIPCResponse
    public let accepted: @Sendable (RemoteCredentialTarget, AskpassIPCResponse) async -> Void

    public init(
        request: @escaping @Sendable (RemoteCredentialTarget, String?) async throws -> AskpassIPCResponse,
        accepted: @escaping @Sendable (RemoteCredentialTarget, AskpassIPCResponse) async -> Void
    ) {
        self.request = request
        self.accepted = accepted
    }
}

struct GitCredentialRunResult: Sendable {
    let output: ProcessOutput
    let rejectedHelperCredentials: [String: String]
    let rejectedNativeTargets: Set<String>

    var hasRejections: Bool {
        !rejectedHelperCredentials.isEmpty || !rejectedNativeTargets.isEmpty
    }
}

private final class ExchangeRuntimeState: @unchecked Sendable {
    private let lock = NSLock()
    private var processExited = false
    private var userCancelled = false
    private var activeGetTask: Task<AskpassIPCResponse, Error>?

    func isProcessExited() -> Bool {
        lock.withLock { processExited }
    }

    func setActiveGet(_ task: Task<AskpassIPCResponse, Error>) -> Bool {
        let shouldCancel = lock.withLock { () -> Bool in
            if processExited {
                return true
            }
            activeGetTask = task
            return false
        }
        if shouldCancel {
            task.cancel()
            return false
        }
        return true
    }

    func clearActiveGet() {
        lock.withLock {
            activeGetTask = nil
        }
    }

    func markProcessExited() {
        let taskToCancel = lock.withLock { () -> Task<AskpassIPCResponse, Error>? in
            processExited = true
            let task = activeGetTask
            activeGetTask = nil
            return task
        }
        taskToCancel?.cancel()
    }

    func markUserCancelled() {
        lock.withLock {
            userCancelled = true
        }
    }

    func isUserCancelled() -> Bool {
        lock.withLock { userCancelled }
    }
}

// Git reads the helper's request on stdin. FD 3 carries only replies from the SSH client.
// The per-command marker separates helper events from ordinary progress output.
struct GitCredentialExchange: Sendable {
    let handler: RemoteCredentialHandler
    let marker = "reposhell-\(UUID().uuidString)"
    let skipNative: Bool

    func run(
        previousFailures: [String: String],
        onOutputLine: (@Sendable (String, Bool) -> Void)?,
        execute: @Sendable (Pipe, @escaping @Sendable (String, Bool) -> Void) async throws -> ProcessOutput
    ) async throws -> GitCredentialRunResult {
        let input = Pipe()
        let writer = input.fileHandleForWriting
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        let state = ExchangeRuntimeState()
        let (events, channel) = AsyncStream<String>.makeStream()
        let responder = Task { () -> ([String: String], Set<String>) in
            defer { try? writer.close() }
            var pending: [String: (RemoteCredentialTarget, AskpassIPCResponse)] = [:]
            var rejectedHelper: [String: String] = [:]
            var rejectedNative: Set<String> = []
            for await line in events {
                let fields = line.components(separatedBy: "\t")
                guard fields.count == 4, var target = RemoteCredentialTarget(url: fields[2]) else {
                    throw VcsError.invalidState("Invalid Git credential request")
                }
                let key = "\(target.scheme)://\(target.authority)"
                target.username = fields[3]
                switch fields[1] {
                case "get":
                    if state.isProcessExited() {
                        break
                    }
                    let getTask = Task {
                        try await handler.request(target, previousFailures[key])
                    }
                    guard state.setActiveGet(getTask) else {
                        break
                    }
                    let response: AskpassIPCResponse
                    do {
                        response = try await getTask.value
                        state.clearActiveGet()
                    } catch is CancellationError {
                        state.clearActiveGet()
                        if state.isProcessExited() {
                            break
                        }
                        state.markUserCancelled()
                        try? writer.close()
                        throw VcsError.cancelled
                    } catch VcsError.cancelled {
                        state.clearActiveGet()
                        if state.isProcessExited() {
                            break
                        }
                        state.markUserCancelled()
                        try? writer.close()
                        throw VcsError.cancelled
                    } catch {
                        state.clearActiveGet()
                        throw error
                    }
                    guard response.approved else {
                        state.markUserCancelled()
                        try? writer.close()
                        throw VcsError.cancelled
                    }
                    guard !response.username.isEmpty, !response.secret.isEmpty,
                          !response.username.contains(where: { $0.isNewline || $0 == "\0" }),
                          !response.secret.contains(where: { $0.isNewline || $0 == "\0" }) else {
                        throw VcsError.invalidState("Invalid Git credential")
                    }
                    pending[key] = (target, response)
                    let reply = "username=\(response.username)\npassword=\(response.secret)\n\n"
                    do {
                        try writer.write(contentsOf: Data(reply.utf8))
                    } catch {
                        if state.isProcessExited() {
                            break
                        }
                        throw error
                    }
                case "store":
                    if let (server, response) = pending.removeValue(forKey: key) {
                        await handler.accepted(server, response)
                    }
                case "erase":
                    if let (_, response) = pending.removeValue(forKey: key) {
                        rejectedHelper[key] = response.username
                    } else {
                        rejectedNative.insert(key)
                    }
                default:
                    break
                }
            }
            return (rejectedHelper, rejectedNative)
        }
        defer {
            state.markProcessExited()
            channel.finish()
            responder.cancel()
        }
        let result = try await execute(input) { line, isError in
            if isError && line.hasPrefix(marker + "\t") {
                channel.yield(line)
            } else if !state.isUserCancelled() {
                onOutputLine?(line, isError)
            }
        }
        state.markProcessExited()
        channel.finish()
        let (rejectedHelper, rejectedNative) = try await responder.value
        let stderr = result.stderrString.components(separatedBy: "\n")
            .filter { !$0.hasPrefix(marker + "\t") }.joined(separator: "\n")
        let clean = ProcessOutput(exitCode: result.exitCode, stdoutData: result.stdoutData, stderrData: Data(stderr.utf8))
        return GitCredentialRunResult(
            output: clean,
            rejectedHelperCredentials: rejectedHelper,
            rejectedNativeTargets: rejectedNative
        )
    }

    var helper: String {
        #"""
        !f() {
          set +x
          request=$(cat)
          if [ "$1" = get ] && [ "\#(skipNative ? "1" : "0")" = 0 ]; then
            # Drop the command-scoped override before asking the host's own helpers.
            if native=$(unset GIT_CONFIG_PARAMETERS; printf '%s\n\n' "$request" | GIT_TERMINAL_PROMPT=0 GIT_ASKPASS= SSH_ASKPASS= git -c core.askPass= credential fill 2>/dev/null); then
              printf '%s\n' "$native"
              return
            fi
          fi
          protocol=$(printf '%s\n' "$request" | sed -n 's/^protocol=//p')
          host=$(printf '%s\n' "$request" | sed -n 's/^host=//p')
          username=$(printf '%s\n' "$request" | sed -n 's/^username=//p')
          case "$protocol" in http|https) ;; *) return ;; esac
          printf '\n\#(marker)\t%s\t%s://%s\t%s\n' "$1" "$protocol" "$host" "$username" >&2
          if [ "$1" = get ]; then
            while IFS= read -r answer <&3 && [ -n "$answer" ]; do
              printf '%s\n' "$answer"
            done
          fi
        }; f
        """#
    }
}
