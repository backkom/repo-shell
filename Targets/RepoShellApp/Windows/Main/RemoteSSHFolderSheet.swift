import SwiftUI
import RepoShellShared
import RepoShellVcs

enum RemoteSSHAddMode: Equatable {
    case workspaceFolder
    case singleRepository
}

struct RemoteSSHAddModeItem: Identifiable, Equatable {
    let id = UUID()
    let mode: RemoteSSHAddMode
}

struct RemoteSSHFolderSheet: View {
    let mode: RemoteSSHAddMode
    let onCompletedScan: (SSHRemoteScanResult, Int) -> Void
    let onCompletedSingleRepo: (SSHHostConfig, SSHRemoteDiscoveredRepo, String?) -> Void
    let onCancel: () -> Void

    @State private var hostText: String = ""
    @State private var userText: String = ""
    @State private var portText: String = ""
    @State private var identityFile: String = ""
    @State private var remotePath: String = "~"
    @State private var maxDepth: Int = 3
    @State private var showAdvanced: Bool = false
    @State private var configHosts: [SSHConfigHostEntry] = []
    @State private var isRunning: Bool = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "network")
                    .font(.title2)
                    .foregroundColor(.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(mode == .workspaceFolder
                         ? L("Add Remote SSH Workspace Folder", "添加远程 SSH 工作区扫描目录")
                         : L("Add Single Remote SSH Repository", "添加单个远程 SSH 版本库"))
                        .font(.headline)
                    Text(L("Connect over local SSH to discover and manage remote Git / SVN repositories in GUI windows.",
                           "通过本机 SSH 连接目标主机，并在本地工作副本列表中拉起 Git / SVN 图形界面。"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .padding()

            Divider()

            Form {
                Section(header: Text(L("SSH Target", "SSH 目标主机"))) {
                    HStack(spacing: 8) {
                        TextField(L("Host alias or user@host (e.g. mac-mini)", "主机别名或 user@host（如 mac-mini）"), text: $hostText)
                            .textFieldStyle(.roundedBorder)

                        if !configHosts.isEmpty {
                            Menu(L("~/.ssh/config", "~/.ssh/config")) {
                                ForEach(configHosts) { entry in
                                    Button {
                                        hostText = entry.alias
                                        userText = ""
                                        portText = ""
                                        identityFile = ""
                                        errorMessage = nil
                                    } label: {
                                        Text(sshEntryLabel(entry))
                                    }
                                }
                            }
                            .menuStyle(.borderedButton)
                            .fixedSize()
                        }
                    }

                    DisclosureGroup(L("Connection Overrides (Optional)", "高级连接参数（可选，~/.ssh/config 未配置时填写）"), isExpanded: $showAdvanced) {
                        TextField(L("User (optional):", "用户名（可选）："), text: $userText)
                            .textFieldStyle(.roundedBorder)
                        TextField(L("Port (optional, e.g. 22):", "端口（可选，默认 22）："), text: $portText)
                            .textFieldStyle(.roundedBorder)
                        HStack {
                            TextField(L("Identity File (optional):", "私钥路径（可选）："), text: $identityFile)
                                .textFieldStyle(.roundedBorder)
                            Button(L("Browse…", "浏览…")) {
                                if let url = AlertHelper.pickFile(title: L("Select SSH Private Key", "选择 SSH 私钥")) {
                                    identityFile = url.path
                                }
                            }
                        }
                    }
                }

                Section(header: Text(L("Remote Directory", "远端目录"))) {
                    TextField(
                        mode == .workspaceFolder
                            ? L("Parent folder on remote host (e.g. ~ or /Users/dev/code)", "远端父目录（如 ~ 或 /Users/dev/code）")
                            : L("Repository path on remote host (e.g. ~/my-repo)", "远端版本库路径（如 ~/my-repo）"),
                        text: $remotePath
                    )
                    .textFieldStyle(.roundedBorder)

                    if mode == .workspaceFolder {
                        Stepper(
                            String(format: L("Scan Depth: %d", "扫描深度: %d"), maxDepth),
                            value: $maxDepth,
                            in: 1...5
                        )
                    }
                }
            }
            .formStyle(.grouped)

            if let errorMessage, !errorMessage.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundColor(.red)
                        .textSelection(.enabled)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }

            Divider()

            HStack {
                Text(L("Requires passwordless SSH key / ssh-agent. Missing git or svn on remote host will be reported and skipped.",
                       "需要本机已配置 SSH 免密登录；若远端缺少 git 或 svn，会给出提示并跳过对应仓库。"))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(2)

                Spacer()

                Button(L("Cancel", "取消"), action: onCancel)
                    .keyboardShortcut(.escape, modifiers: [])
                    .disabled(isRunning)

                Button {
                    submit()
                } label: {
                    HStack(spacing: 6) {
                        if isRunning {
                            ProgressView().controlSize(.small)
                        }
                        Text(mode == .workspaceFolder
                             ? L("Scan & Add", "扫描并添加")
                             : L("Connect & Add", "连接并添加"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(isRunning || trimmedHost.isEmpty || trimmedRemotePath.isEmpty)
            }
            .padding()
        }
        .frame(width: 540, height: showAdvanced ? 490 : 400)
        .onAppear {
            configHosts = SSHConfigParser.parseDefaultConfig()
        }
    }

    private var trimmedHost: String {
        hostText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedRemotePath: String {
        remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func sshEntryLabel(_ entry: SSHConfigHostEntry) -> String {
        var details: [String] = []
        if let u = entry.user, !u.isEmpty { details.append(u) }
        if let h = entry.hostName, !h.isEmpty { details.append(h) }
        if let p = entry.port, p != 22 { details.append(":\(p)") }
        if details.isEmpty {
            return entry.alias
        }
        return "\(entry.alias) (\(details.joined(separator: " / ")))"
    }

    private func buildHostConfig() throws -> SSHHostConfig {
        let portTrimmed = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedPort: Int?
        if portTrimmed.isEmpty {
            parsedPort = nil
        } else if let p = Int(portTrimmed), (1...65535).contains(p) {
            parsedPort = p
        } else {
            throw VcsError.invalidState(L("SSH port must be between 1 and 65535.", "SSH 端口必须在 1 到 65535 之间。"))
        }

        let cfg = SSHHostConfig(
            host: trimmedHost,
            user: userText,
            port: parsedPort,
            identityFile: identityFile
        )
        guard !cfg.host.isEmpty else {
            throw VcsError.invalidState(L("SSH host cannot be empty.", "SSH 主机不能为空。"))
        }
        return cfg
    }

    private func submit() {
        errorMessage = nil
        let hostConfig: SSHHostConfig
        do {
            hostConfig = try buildHostConfig()
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        isRunning = true
        let targetPath = trimmedRemotePath
        let depth = maxDepth
        let currentMode = mode

        Task { @MainActor in
            defer { isRunning = false }
            do {
                switch currentMode {
                case .workspaceFolder:
                    let result = try await SSHWorkspaceScanner.scan(
                        host: hostConfig,
                        rootPath: targetPath,
                        maxDepth: depth
                    )
                    onCompletedScan(result, depth)

                case .singleRepository:
                    let probe = try await SSHWorkspaceScanner.probeSingleRepository(
                        host: hostConfig,
                        path: targetPath
                    )
                    if let repo = probe.repository {
                        onCompletedSingleRepo(hostConfig, repo, probe.warning)
                    } else if let warning = probe.warning {
                        errorMessage = warning
                    } else {
                        errorMessage = L("The selected remote folder is not a Git or SVN repository.", "所选远端目录不是有效的 Git 或 SVN 版本库。")
                    }
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
