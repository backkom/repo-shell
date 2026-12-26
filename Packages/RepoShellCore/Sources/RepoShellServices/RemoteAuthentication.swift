import Foundation
import RepoShellShared
import RepoShellVcs

struct RemoteSecretStore: Sendable {
    let read: @Sendable (String, String) -> String?
    let save: @Sendable (String, String, String) -> Bool
    let delete: @Sendable (String, String) -> Void

    static let keychain = RemoteSecretStore(
        read: { service, account in
            KeychainStore.readSecret(service: service, account: account)
        },
        save: { secret, service, account in
            KeychainStore.saveSecret(secret, service: service, account: account)
        },
        delete: { service, account in
            KeychainStore.deleteSecret(service: service, account: account)
        }
    )
}

struct RemoteCredentialScope {
    let server: String
    let repository: String
    let username: String
    private let store: RemoteSecretStore

    init(
        host: SSHHostConfig,
        vcs: VcsType,
        path: String,
        target: RemoteCredentialTarget,
        store: RemoteSecretStore = .keychain
    ) {
        let normalizedPath = PathUtils.normalizeRemotePath(path)
        let fields = [host.user, host.host.lowercased(), String(host.port ?? 22), host.identityFile,
                      vcs.rawValue, target.scheme, target.authority]
        server = fields.map { "\($0.utf8.count):\($0)" }.joined()
        repository = server + "/repo/\(normalizedPath.utf8.count):" + normalizedPath
        username = target.username
        self.store = store
    }

    private static let service = "com.leaf.reposhell.remote-auth"

    func saved() -> AskpassIPCResponse? {
        for scope in [repository, server] {
            if !username.isEmpty {
                if let secret = store.read(Self.service, scope + "/user/" + username) {
                    return AskpassIPCResponse(approved: true, username: username, secret: secret)
                }
                continue
            }
            guard let account = store.read(Self.service, scope),
                  let secret = store.read(Self.service, scope + "/user/" + account) else {
                continue
            }
            return AskpassIPCResponse(approved: true, username: account, secret: secret)
        }
        return nil
    }

    func save(_ response: AskpassIPCResponse) -> Bool {
        let shared = response.shareAcrossRepositories == true
        let scope = shared ? server : repository
        guard store.save(response.secret, Self.service, scope + "/user/" + response.username),
              store.save(response.username, Self.service, scope)
        else { return false }
        if shared {
            if let oldAccount = store.read(Self.service, repository) {
                store.delete(Self.service, repository + "/user/" + oldAccount)
            }
            store.delete(Self.service, repository + "/user/" + response.username)
            store.delete(Self.service, repository)
        }
        return true
    }
}

extension AuthManager {
    public func remoteCredentials(
        host: SSHHostConfig, vcs: VcsType, path: String,
        prompt: @escaping @MainActor @Sendable (AskpassIPCRequest) async -> AskpassIPCResponse,
        saveFailed: @escaping @MainActor @Sendable () -> Void
    ) -> RemoteCredentialHandler {
        RemoteCredentialHandler { target, rejectedUsername in
            let scope = RemoteCredentialScope(host: host, vcs: vcs, path: path, target: target)
            if rejectedUsername == nil, let saved = scope.saved() {
                return saved
            }
            let request = AskpassIPCRequest(
                kind: .credential,
                prompt: "\(vcs == .git ? "Git" : "SVN") · \(host.displayLabel)",
                repoPath: path,
                remoteHost: target.authority,
                protocolName: target.scheme,
                defaultUsername: (rejectedUsername.flatMap { $0.isEmpty ? nil : $0 }) ?? target.username,
                isRetry: rejectedUsername != nil
            )
            let response = await prompt(request)
            guard response.approved else { throw VcsError.cancelled }
            return response
        } accepted: { target, response in
            guard response.saveToKeychain else { return }
            let scope = RemoteCredentialScope(host: host, vcs: vcs, path: path, target: target)
            if !scope.save(response) { await saveFailed() }
        }
    }
}
