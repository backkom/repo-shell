import Cocoa
import SwiftUI
import RepoShellShared
import RepoShellVcs
import RepoShellServices

@MainActor
final class RemoteSession: ObservableObject, Identifiable {
    let id: UUID
    let hostConfig: SSHHostConfig
    let repoPath: String
    let vcsType: VcsType
    let sshRunner: SSHCommandRunner
    let credentials: RemoteCredentialHandler
    let gitProvider: GitProvider
    let svnProvider: SvnProvider

    @Published private(set) var isConnected: Bool = true

    init(
        id: UUID = UUID(),
        hostConfig: SSHHostConfig,
        repoPath: String,
        vcsType: VcsType,
        preferencesProvider: @escaping @Sendable () -> AppPreferences = { SharedStorage.shared.loadConfig().preferences }
    ) {
        self.id = id
        self.hostConfig = hostConfig
        self.repoPath = PathUtils.normalizeRemotePath(repoPath)
        self.vcsType = vcsType
        let runner = SSHCommandRunner(hostConfig: hostConfig)
        self.sshRunner = runner
        let credentials = AppContainer.shared.authManager.remoteCredentials(
            host: hostConfig, vcs: vcsType, path: self.repoPath,
            prompt: { request in
                await AppContainer.shared.windowCoordinator.promptAskpass(request: request, remoteWorkspace: true)
            },
            saveFailed: {
                AlertHelper.showInfo(L("Authentication succeeded", "认证成功"),
                                     message: L("Could not save credentials to Keychain.", "无法将凭据保存到钥匙串。"))
            }
        )
        self.credentials = credentials
        self.gitProvider = GitProvider(backend: SSHGitExecutionBackend(hostConfig: hostConfig, runner: runner, credentials: credentials))
        self.svnProvider = SvnProvider(
            backend: SSHSvnExecutionBackend(hostConfig: hostConfig, runner: runner),
            preferencesProvider: preferencesProvider
        )
    }

    nonisolated var displayHostLabel: String {
        hostConfig.displayLabel
    }

    nonisolated var storageKey: String {
        "ssh://\(hostConfig.normalizedKey)\(repoPath)"
    }

    func markDisconnected() {
        isConnected = false
    }

    func markConnected() {
        isConnected = true
    }

    func windowOpened(key: String) {}
    func windowClosed(key: String) {}
    func beginOperation() {}
    func endOperation() {}
}

struct GitWorkspaceContext: Equatable {
    let repoPath: String
    let remoteSession: RemoteSession?

    init(repoPath: String, remoteSession: RemoteSession? = nil) {
        self.repoPath = remoteSession != nil
            ? PathUtils.normalizeRemotePath(repoPath)
            : PathUtils.normalize(repoPath)
        self.remoteSession = remoteSession
    }

    static func == (lhs: GitWorkspaceContext, rhs: GitWorkspaceContext) -> Bool {
        lhs.repoPath == rhs.repoPath && lhs.remoteSession?.storageKey == rhs.remoteSession?.storageKey
    }

    var isRemote: Bool {
        remoteSession != nil
    }

    @MainActor
    var gitProvider: GitProvider {
        remoteSession?.gitProvider ?? AppContainer.shared.gitProvider
    }

    @MainActor
    var svnProvider: SvnProvider {
        remoteSession?.svnProvider ?? AppContainer.shared.svnProvider
    }

    var windowKeyScope: String {
        if let remoteSession {
            return "remote-\(remoteSession.storageKey)"
        }
        return repoPath
    }

    var storageScopeKey: String {
        if let remoteSession {
            return remoteSession.storageKey
        }
        return repoPath
    }

    var displayRepoTitle: String {
        let name = URL(fileURLWithPath: repoPath).lastPathComponent
        if let remoteSession {
            return "\(name) [\(remoteSession.displayHostLabel)]"
        }
        return name
    }

    @MainActor
    var authEnv: [String: String] {
        isRemote ? [:] : AppContainer.shared.authEnv(for: repoPath)
    }

    @MainActor
    func triggerLocalRefreshIfNeeded() {
        if let remoteSession {
            AppContainer.shared.refreshRemoteRepositoryStatus(for: remoteSession)
        } else {
            AppContainer.shared.triggerRefresh(repoPath: repoPath)
        }
    }
}

struct RemoteSessionBanner: View {
    @ObservedObject var session: RemoteSession

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "network")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(session.isConnected ? .accentColor : .red)

                Text("SSH")
                    .font(.system(size: 10, weight: .bold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background((session.isConnected ? Color.accentColor : Color.red).opacity(0.15))
                    .foregroundColor(session.isConnected ? .accentColor : .red)
                    .cornerRadius(4)

                Text(session.displayHostLabel)
                    .font(.caption.weight(.semibold))

                Text(session.repoPath)
                    .font(.caption.monospaced())
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer()

                HStack(spacing: 5) {
                    Circle()
                        .fill(session.isConnected ? Color.green : Color.red)
                        .frame(width: 7, height: 7)
                    Text(session.isConnected ? L("SSH Remote", "SSH 远程") : L("Unreachable", "连接异常"))
                        .font(.caption2.weight(.medium))
                        .foregroundColor(session.isConnected ? .secondary : .red)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background((session.isConnected ? Color.accentColor : Color.red).opacity(0.08))

            Divider()
        }
    }
}
