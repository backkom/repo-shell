import SwiftUI
import UniformTypeIdentifiers
import RepoShellShared

enum RepoHostFilter: Hashable {
    case local
    case remote(String)
}

private struct RemoteHostFilterOption: Identifiable, Equatable {
    var id: String { normalizedKey }
    let normalizedKey: String
    let displayLabel: String
    let count: Int
}

struct RepositoriesTabView: View {
    @ObservedObject private var appContainer = AppContainer.shared
    @ObservedObject private var repoManager = AppContainer.shared.repositoryManager
    @State private var selectedHostFilter: RepoHostFilter = .local
    @State private var selectedRepoID: UUID?
    @State private var searchText: String = ""
    @State private var isDropTargeted = false
    @State private var remoteAddSheet: RemoteSSHAddModeItem?
    @State private var isRescanning = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        hostFilterButton(
                            title: L("Local", "本机"),
                            systemImage: "desktopcomputer",
                            count: localRepoCount,
                            isSelected: selectedHostFilter == .local
                        ) {
                            selectedHostFilter = .local
                        }
                        ForEach(remoteHostOptions) { option in
                            hostFilterButton(
                                title: option.displayLabel,
                                systemImage: "network",
                                count: option.count,
                                isSelected: selectedHostFilter == .remote(option.normalizedKey)
                            ) {
                                selectedHostFilter = .remote(option.normalizedKey)
                            }
                        }
                    }
                    .padding(3)
                    .background(Color(nsColor: .quaternaryLabelColor).opacity(0.22))
                    .cornerRadius(7)
                }
                .onChange(of: selectedHostFilter) { _ in
                    if let selectedRepoID, !filteredRepositories.contains(where: { $0.id == selectedRepoID }) {
                        self.selectedRepoID = nil
                    }
                }
                .onChange(of: remoteHostOptions.map(\.normalizedKey)) { keys in
                    if case .remote(let key) = selectedHostFilter, !keys.contains(key) {
                        selectedHostFilter = .local
                    }
                }

                Spacer(minLength: 8)

                SearchInputField(
                    placeholder: L("Filter repositories…", "筛选版本库…"),
                    text: $searchText,
                    width: 210
                )
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.4))

            Divider()

            // Monitored Repositories List
            List(selection: $selectedRepoID) {
                Section(header: HStack {
                    Text(currentSectionTitle)
                    Spacer()
                    Text("\(filteredRepositories.count)")
                        .foregroundColor(.secondary)
                        .font(.caption.monospacedDigit())
                }) {
                    if filteredRepositories.isEmpty {
                        EmptyStateBox(
                            systemImage: "rectangle.stack",
                            title: searchText.isEmpty
                                ? L("No Repositories", "暂无工作副本")
                                : L("No Matching Repositories", "无匹配的版本库"),
                            subtitle: L(
                                "Drop Git or SVN repositories here, or click + below to add local or remote SSH folders.",
                                "可将 Git 或 SVN 工作副本拖放到此处，或点击下方 + 添加本地或远程 SSH 目录。"
                            )
                        )
                        .frame(minHeight: 130)
                    } else {
                        ForEach(filteredRepositories) { repo in
                            RepositoryRowView(
                                repo: repo,
                                snapshot: appContainer.statusSnapshot(for: repo),
                                isSelected: selectedRepoID == repo.id,
                                onSetStarCount: { count in
                                    withAnimation(.easeInOut(duration: 0.18)) {
                                        repoManager.setStarCount(id: repo.id, count: count)
                                    }
                                },
                                onDoubleClick: {
                                    openAction(repo.vcsType == .svn ? .svnCommit : .gitCommit, repo: repo)
                                }
                            )
                            .tag(repo.id)
                            .contentShape(Rectangle())
                            .contextMenu {
                                repoContextMenu(for: repo)
                            }
                        }
                    }
                }

                Section(header: HStack(spacing: 10) {
                    Text(L("Workspace Auto-Discovery Folders", "工作区自动扫描目录"))
                    Spacer()
                    if isRescanning {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Button(L("Add Local Folder…", "添加本地目录…")) {
                        if let url = AlertHelper.pickFolder(title: L("Select Workspace Parent Folder", "选择工作区父目录")) {
                            _ = repoManager.addWorkspaceRoot(at: url.path, maxDepth: 3)
                            AppContainer.shared.statusEngine.rebuildWatchersAndRefreshAll()
                        }
                    }
                    .buttonStyle(.link)
                    Button(L("Add Remote SSH…", "添加远程 SSH 目录…")) {
                        remoteAddSheet = RemoteSSHAddModeItem(mode: .workspaceFolder)
                    }
                    .buttonStyle(.link)
                    Button(L("Rescan", "重新扫描")) {
                        rescanAllWorkspaces()
                    }
                    .buttonStyle(.link)
                    .disabled(isRescanning)
                }) {
                    if repoManager.config.workspaceRoots.isEmpty {
                        Text(L("No workspace folders configured.", "未配置自动扫描父目录。"))
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(repoManager.config.workspaceRoots) { root in
                            HStack {
                                Image(systemName: root.isRemote ? "network" : "folder.fill")
                                    .foregroundColor(.accentColor)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(URL(fileURLWithPath: root.path).lastPathComponent.isEmpty ? root.path : URL(fileURLWithPath: root.path).lastPathComponent)
                                            .fontWeight(.medium)
                                        if let host = root.remoteHost {
                                            Text("SSH")
                                                .font(.system(size: 9.5, weight: .bold))
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.accentColor.opacity(0.14))
                                                .foregroundColor(.accentColor)
                                                .cornerRadius(3)
                                            Text(host.displayLabel)
                                                .font(.caption.weight(.medium))
                                                .foregroundColor(.accentColor)
                                        }
                                    }
                                    Text(root.path)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                Text(L("Depth: \(root.maxDepth)", "深度: \(root.maxDepth)"))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                if root.isRemote {
                                    Button {
                                        rescanSingleRemoteRoot(root)
                                    } label: {
                                        Image(systemName: "arrow.clockwise")
                                            .foregroundColor(.accentColor)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(isRescanning)
                                    .help(L("Rescan Remote Folder", "重新扫描此远端目录"))
                                }
                                Button {
                                    repoManager.removeWorkspaceRoot(id: root.id)
                                    AppContainer.shared.statusEngine.rebuildWatchersAndRefreshAll()
                                } label: {
                                    Image(systemName: "trash")
                                        .foregroundColor(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                if !repoManager.config.excludedPaths.isEmpty {
                    Section(header: Text(L("Excluded Paths", "已排除路径"))) {
                        ForEach(repoManager.config.excludedPaths, id: \.self) { path in
                            HStack {
                                Image(systemName: "eye.slash")
                                    .foregroundColor(.secondary)
                                Text(path)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Button(L("Remove", "移除")) {
                                    repoManager.removeExclusion(path: path)
                                    if path.hasPrefix("ssh://") {
                                        rescanAllWorkspaces()
                                    } else {
                                        _ = repoManager.rescanWorkspaceRoots()
                                        AppContainer.shared.statusEngine.rebuildWatchersAndRefreshAll()
                                    }
                                }
                                .buttonStyle(.link)
                            }
                        }
                    }
                }
            }
            .listStyle(.inset)
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.accentColor, lineWidth: isDropTargeted ? 2 : 0)
                    .padding(4)
            )
            .onDrop(of: [UTType.fileURL], isTargeted: $isDropTargeted) { providers in
                handleDrop(providers: providers)
            }

            Divider()

            // Bottom Action Bar
            HStack(spacing: 8) {
                Menu {
                    Button(L("Add Existing Git / SVN Repository…", "添加现有 Git / SVN 版本库…")) {
                        if let url = AlertHelper.pickFolder(title: L("Select Git or SVN Repository", "选择 Git 或 SVN 版本库")) {
                            Task {
                                do {
                                    let entry = try await repoManager.addRepository(at: url.path)
                                    selectedHostFilter = .local
                                    selectedRepoID = entry.id
                                    AppContainer.shared.triggerRefresh(repoPath: entry.path)
                                } catch {
                                    AlertHelper.showError(error)
                                }
                            }
                        }
                    }
                    Button(L("Add Workspace Parent Folder…", "添加本地工作区扫描目录…")) {
                        if let url = AlertHelper.pickFolder(title: L("Select Workspace Parent Folder", "选择工作区父目录")) {
                            _ = repoManager.addWorkspaceRoot(at: url.path, maxDepth: 3)
                            AppContainer.shared.statusEngine.rebuildWatchersAndRefreshAll()
                        }
                    }
                    Button(L("Add Remote SSH Workspace Folder…", "添加远程 SSH 工作区扫描目录…")) {
                        remoteAddSheet = RemoteSSHAddModeItem(mode: .workspaceFolder)
                    }
                    Button(L("Add Single Remote SSH Repository…", "添加单个远程 SSH 版本库…")) {
                        remoteAddSheet = RemoteSSHAddModeItem(mode: .singleRepository)
                    }
                    Divider()
                    Button(L("Clone Existing Git Repository…", "克隆现有 Git 版本库…")) {
                        let home = FileManager.default.homeDirectoryForCurrentUser.path
                        AppContainer.shared.windowCoordinator.dispatch(action: .gitClone, repoPath: nil, targetDir: home, selectedPaths: [])
                    }
                    Button(L("Create New Git Repository…", "创建新的 Git 版本库…")) {
                        if let url = AlertHelper.pickFolder(title: L("Choose Folder for New Repository", "选择新建版本库目录")) {
                            AppContainer.shared.windowCoordinator.dispatch(action: .gitInit, repoPath: nil, targetDir: url.path, selectedPaths: [url.path])
                        }
                    }
                    Divider()
                    Button(L("Open SVN Repo-browser…", "打开 SVN 版本库浏览器…")) {
                        AppContainer.shared.windowCoordinator.openSvnRepoBrowser(repoPath: nil, initialURL: "", forceNewWindow: true)
                    }
                    Button(L("SVN Checkout…", "SVN 签出…")) {
                        let home = FileManager.default.homeDirectoryForCurrentUser.path
                        AppContainer.shared.windowCoordinator.dispatch(action: .svnCheckout, repoPath: nil, targetDir: home, selectedPaths: [])
                    }
                    Button(L("Create New SVN Repository…", "创建新的 SVN 版本库…")) {
                        if let url = AlertHelper.pickFolder(title: L("Choose Folder for New SVN Repository", "选择新建 SVN 版本库目录")) {
                            AppContainer.shared.windowCoordinator.dispatch(action: .svnCreateRepo, repoPath: nil, targetDir: url.path, selectedPaths: [url.path])
                        }
                    }
                    Button(L("SVN Import…", "SVN 导入…")) {
                        if let url = AlertHelper.pickFolder(title: L("Select Folder to Import to SVN", "选择要导入到 SVN 的目录")) {
                            AppContainer.shared.windowCoordinator.dispatch(action: .svnImport, repoPath: nil, targetDir: url.path, selectedPaths: [url.path])
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                        .frame(width: 22, height: 22)
                }
                .menuStyle(.borderlessButton)
                .frame(width: 34)
                .help(L("Add Repository or Workspace", "添加版本库或工作区"))

                Button {
                    if let id = selectedRepoID {
                        repoManager.removeRepository(id: id)
                        selectedRepoID = nil
                    }
                } label: {
                    Image(systemName: "minus")
                        .frame(width: 22, height: 22)
                }
                .disabled(selectedRepoID == nil)
                .help(L("Remove Selected Repository", "移除选中版本库"))

                Button {
                    if let repo = selectedRepo {
                        AppContainer.shared.windowCoordinator.openAuthConfig(for: repo.path)
                    }
                } label: {
                    Image(systemName: "key.fill")
                        .frame(width: 22, height: 22)
                }
                .disabled(selectedRepoID == nil || selectedRepo?.isRemote == true)
                .help(L("Configure Authentication", "配置身份验证"))

                Spacer()

                if let repo = selectedRepo {
                    if repo.vcsType == .svn {
                        Button(L("Update…", "更新…")) {
                            openAction(.svnUpdate, repo: repo)
                        }
                        Button(L("Commit…", "提交…")) {
                            openAction(.svnCommit, repo: repo)
                        }
                    } else {
                        Button(L("Commit…", "提交…")) {
                            openAction(.gitCommit, repo: repo)
                        }
                    }
                    Button(L("Show Log", "显示日志")) {
                        openAction(.showLog, repo: repo)
                    }
                    Button(L("Modifications", "检测改动")) {
                        openAction(.checkForModifications, repo: repo)
                    }
                    if !(repo.vcsType == .svn && repo.isRemote) {
                        Button(L("Repo-browser", "版本库浏览器")) {
                            openAction(.repoBrowser, repo: repo)
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .onAppear {
            appContainer.reloadStatusSnapshot(for: nil)
            appContainer.triggerRefresh(repoPath: nil)
            appContainer.refreshAllRemoteRepositoriesStatus()
        }
        .sheet(item: $remoteAddSheet) { item in
            RemoteSSHFolderSheet(
                mode: item.mode,
                onCompletedScan: { result, depth in
                    remoteAddSheet = nil
                    let repos = repoManager.applyRemoteScanResult(result, maxDepth: depth)
                    let matchingRemoteRepos = repos.filter {
                        $0.remoteHost == result.host && $0.parentRootPath == result.resolvedRootPath
                    }
                    selectedHostFilter = .remote(result.host.normalizedKey)
                    for repo in matchingRemoteRepos {
                        appContainer.refreshRemoteRepositoryStatus(repo: repo)
                    }
                    if !result.warnings.isEmpty {
                        AlertHelper.showInfo(
                            L("Remote SSH Scan Notice", "远程 SSH 扫描提示"),
                            message: result.warnings.joined(separator: "\n")
                        )
                    }
                },
                onCompletedSingleRepo: { host, disc, warning in
                    remoteAddSheet = nil
                    let entry = repoManager.addRemoteRepository(host: host, path: disc.path, vcsType: disc.vcsType)
                    selectedHostFilter = .remote(host.normalizedKey)
                    selectedRepoID = entry.id
                    appContainer.refreshRemoteRepositoryStatus(repo: entry)
                    if let warning, !warning.isEmpty {
                        AlertHelper.showInfo(L("Remote SSH Notice", "远程 SSH 提示"), message: warning)
                    }
                },
                onCancel: {
                    remoteAddSheet = nil
                }
            )
        }
    }

    private var allRepositories: [RepositoryEntry] {
        RepositoryEntry.sortedForDisplay(repoManager.config.repositories)
    }

    private var localRepoCount: Int {
        repoManager.config.repositories.filter { !$0.isRemote }.count
    }

    private var remoteHostOptions: [RemoteHostFilterOption] {
        var hostsByKey: [String: String] = [:]
        for root in repoManager.config.workspaceRoots {
            if let host = root.remoteHost {
                hostsByKey[host.normalizedKey] = host.displayLabel
            }
        }
        var countsByKey: [String: Int] = [:]
        for repo in repoManager.config.repositories {
            if let host = repo.remoteHost {
                hostsByKey[host.normalizedKey] = host.displayLabel
                countsByKey[host.normalizedKey, default: 0] += 1
            }
        }
        return hostsByKey.map { key, label in
            RemoteHostFilterOption(
                normalizedKey: key,
                displayLabel: label,
                count: countsByKey[key, default: 0]
            )
        }
        .sorted {
            $0.displayLabel.localizedCaseInsensitiveCompare($1.displayLabel) == .orderedAscending
        }
    }

    private var currentSectionTitle: String {
        switch selectedHostFilter {
        case .local:
            return L("Local Repositories", "本机工作副本")
        case .remote(let key):
            return remoteHostOptions.first(where: { $0.normalizedKey == key })?.displayLabel ?? key
        }
    }

    private var filteredRepositories: [RepositoryEntry] {
        let hostFiltered: [RepositoryEntry]
        switch selectedHostFilter {
        case .local:
            hostFiltered = allRepositories.filter { !$0.isRemote }
        case .remote(let key):
            hostFiltered = allRepositories.filter { $0.remoteHost?.normalizedKey == key }
        }
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return hostFiltered }
        return hostFiltered.filter {
            $0.name.localizedCaseInsensitiveContains(q)
                || $0.path.localizedCaseInsensitiveContains(q)
                || $0.displayPath.localizedCaseInsensitiveContains(q)
                || $0.vcsType.displayName.localizedCaseInsensitiveContains(q)
        }
    }

    private var selectedRepo: RepositoryEntry? {
        filteredRepositories.first { $0.id == selectedRepoID }
    }

    @ViewBuilder
    private func hostFilterButton(
        title: String,
        systemImage: String?,
        count: Int,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 11))
                }
                Text("\(title) (\(count))")
                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(isSelected ? Color.accentColor : Color.clear)
            .foregroundColor(isSelected ? .white : .primary)
            .cornerRadius(5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func openAction(_ action: MenuAction, repo: RepositoryEntry) {
        let session = appContainer.remoteSession(for: repo)
        AppContainer.shared.windowCoordinator.dispatch(
            action: action,
            repoPath: repo.path,
            targetDir: repo.path,
            selectedPaths: [repo.path],
            remoteSession: session
        )
    }

    private func rescanAllWorkspaces() {
        _ = repoManager.rescanWorkspaceRoots()
        AppContainer.shared.statusEngine.rebuildWatchersAndRefreshAll()

        let hasRemoteRoots = repoManager.config.workspaceRoots.contains { $0.enabled && $0.isRemote }
        guard hasRemoteRoots else { return }

        isRescanning = true
        Task { @MainActor in
            defer { isRescanning = false }
            let outcome = await repoManager.rescanAllRemoteWorkspaceRoots()
            appContainer.refreshAllRemoteRepositoriesStatus()

            var messages: [String] = []
            for res in outcome.results {
                messages.append(contentsOf: res.warnings)
            }
            for (root, err) in outcome.failures {
                messages.append(String(format: L("Failed to scan %@: %@", "扫描 %@ 失败：%@"), root.displayLabel, err))
            }
            if !messages.isEmpty {
                AlertHelper.showInfo(
                    L("Remote SSH Rescan Notice", "远程 SSH 重新扫描提示"),
                    message: messages.joined(separator: "\n\n")
                )
            }
        }
    }

    private func rescanSingleRemoteRoot(_ root: WorkspaceScanRoot) {
        isRescanning = true
        Task { @MainActor in
            defer { isRescanning = false }
            do {
                let res = try await repoManager.rescanRemoteWorkspaceRoot(root)
                let matching = repoManager.config.repositories.filter {
                    $0.remoteHost == res.host && $0.parentRootPath == res.resolvedRootPath
                }
                for repo in matching {
                    appContainer.refreshRemoteRepositoryStatus(repo: repo)
                }
                if !res.warnings.isEmpty {
                    AlertHelper.showInfo(
                        L("Remote SSH Scan Notice", "远程 SSH 扫描提示"),
                        message: res.warnings.joined(separator: "\n")
                    )
                }
            } catch {
                AlertHelper.showError(error)
            }
        }
    }

    @ViewBuilder
    private func repoContextMenu(for repo: RepositoryEntry) -> some View {
        if repo.vcsType == .svn {
            Button(L("SVN Update…", "SVN 更新…")) { openAction(.svnUpdate, repo: repo) }
            Button(L("Update to Revision…", "更新至指定版本…")) { openAction(.svnUpdateToRevision, repo: repo) }
            Button(L("SVN Commit…", "SVN 提交…")) { openAction(.svnCommit, repo: repo) }
            Divider()
            Button(L("Show Log", "显示日志")) { openAction(.showLog, repo: repo) }
            Button(L("Check for Modifications", "检测改动")) { openAction(.checkForModifications, repo: repo) }
            if !repo.isRemote {
                Button(L("Repo-browser", "版本库浏览器")) { openAction(.repoBrowser, repo: repo) }
            }
            Divider()
            if !repo.isRemote {
                Button(L("Branch / Tag…", "分支 / 标签…")) { openAction(.svnBranchTag, repo: repo) }
                Button(L("Switch…", "切换 (Switch)…")) { openAction(.svnSwitch, repo: repo) }
                Button(L("SVN Merge…", "SVN 合并…")) { openAction(.svnMerge, repo: repo) }
                Button(L("Compare Revisions…", "比较版本…")) { openAction(.compareRevisions, repo: repo) }
                Button(L("Export…", "导出…")) { openAction(.export, repo: repo) }
                Divider()
                Button(L("Get Lock…", "获取锁…")) { openAction(.svnLock, repo: repo) }
                Button(L("Release Lock…", "释放锁…")) { openAction(.svnUnlock, repo: repo) }
                Button(L("Properties…", "属性…")) { openAction(.svnProperties, repo: repo) }
            }
            Button(L("Revert…", "复原…")) { openAction(.revert, repo: repo) }
            Divider()
            if !repo.isRemote {
                Button(L("Create Patch…", "创建补丁…")) { openAction(.svnCreatePatch, repo: repo) }
                Button(L("Apply Patch…", "应用补丁…")) { openAction(.svnApplyPatch, repo: repo) }
                Button(L("Relocate…", "重定位…")) { openAction(.svnRelocate, repo: repo) }
                Divider()
            }
            Button(L("SVN Info", "SVN 信息")) { openAction(.svnInfo, repo: repo) }
            if !repo.isRemote {
                Button(L("Configure Authentication…", "配置身份验证…")) {
                    AppContainer.shared.windowCoordinator.openAuthConfig(for: repo.path)
                }
            }
            Button(L("Clean up…", "清理 (Clean up)…")) { openAction(.svnCleanup, repo: repo) }
            Button(L("Upgrade Working Copy…", "升级工作副本…")) { openAction(.svnUpgrade, repo: repo) }
            Divider()
            if repo.isRemote {
                Button(L("Refresh Status", "刷新状态")) {
                    appContainer.refreshRemoteRepositoryStatus(repo: repo)
                }
            } else {
                Button(L("Reveal in Finder", "在访达中显示")) {
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: repo.path)
                }
            }
            Button(L("Copy Path", "拷贝路径")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(repo.path, forType: .string)
            }
            Divider()
            starContextMenu(for: repo)
            Divider()
            Button(L("Remove", "移除")) {
                repoManager.removeRepository(id: repo.id)
            }
        } else {
            Button(L("Git Commit…", "Git 提交…")) { openAction(.gitCommit, repo: repo) }
            Button(L("Git Pull…", "Git 拉取…")) { openAction(.gitPull, repo: repo) }
            Button(L("Git Fetch…", "Git 获取…")) { openAction(.gitFetch, repo: repo) }
            Button(L("Git Push…", "Git 推送…")) { openAction(.gitPush, repo: repo) }
            Divider()
            Button(L("Show Log", "显示日志")) { openAction(.showLog, repo: repo) }
            Button(L("Check for Modifications", "检测改动")) { openAction(.checkForModifications, repo: repo) }
            Button(L("Repo-browser", "版本库浏览器")) { openAction(.repoBrowser, repo: repo) }
            Button(L("Browse References", "浏览引用")) { openAction(.browseReferences, repo: repo) }
            if !repo.isRemote {
                Button(L("Show RefLog", "显示操作日志 (RefLog)")) { openAction(.showRefLog, repo: repo) }
            }
            Divider()
            Button(L("Checkout / Switch…", "签出 / 切换…")) { openAction(.checkout, repo: repo) }
            Button(L("Stash Save…", "储藏…")) { openAction(.stashPush, repo: repo) }
            Button(L("Stash List", "储藏列表")) { openAction(.stashList, repo: repo) }
            if !repo.isRemote {
                Button(L("Manage Submodules…", "管理子模块…")) { openAction(.submoduleManage, repo: repo) }
            }
            Button(L("Revert…", "复原…")) { openAction(.revert, repo: repo) }
            Divider()
            if !repo.isRemote {
                Button(L("Repo Info", "版本库信息")) { openAction(.repoInfo, repo: repo) }
                Button(L("Configure Authentication…", "配置身份验证…")) {
                    AppContainer.shared.windowCoordinator.openAuthConfig(for: repo.path)
                }
            }
            Button(L("Cleanup (git gc)", "清理 (git gc)")) { openAction(.cleanup, repo: repo) }
            Divider()
            if repo.isRemote {
                Button(L("Refresh Status", "刷新状态")) {
                    appContainer.refreshRemoteRepositoryStatus(repo: repo)
                }
            } else {
                Button(L("Reveal in Finder", "在访达中显示")) {
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: repo.path)
                }
            }
            Button(L("Copy Path", "拷贝路径")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(repo.path, forType: .string)
            }
            Divider()
            starContextMenu(for: repo)
            Divider()
            Button(L("Remove", "移除")) {
                repoManager.removeRepository(id: repo.id)
            }
        }
    }

    @ViewBuilder
    private func starContextMenu(for repo: RepositoryEntry) -> some View {
        Menu(L("Star Priority", "星标置顶")) {
            ForEach([3, 2, 1], id: \.self) { level in
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        repoManager.setStarCount(id: repo.id, count: level)
                    }
                } label: {
                    let stars = String(repeating: "★", count: level) + String(repeating: "☆", count: 3 - level)
                    let prefix = repo.starCount == level ? "✓ " : "    "
                    Text("\(prefix)\(stars)")
                }
            }
            Divider()
            Button(L("Clear Stars", "取消星标")) {
                withAnimation(.easeInOut(duration: 0.18)) {
                    repoManager.setStarCount(id: repo.id, count: 0)
                }
            }
            .disabled(repo.starCount == 0)
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        var handled = false
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                handled = true
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    guard let data = item as? Data,
                          let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                    Task { @MainActor in
                        if let entry = try? await repoManager.addRepository(at: url.path) {
                            selectedHostFilter = .local
                            selectedRepoID = entry.id
                            AppContainer.shared.triggerRefresh(repoPath: entry.path)
                        }
                    }
                }
            }
        }
        return handled
    }
}

private struct RepositoryRowView: View {
    let repo: RepositoryEntry
    let snapshot: RepoStatusSnapshot?
    let isSelected: Bool
    let onSetStarCount: (Int) -> Void
    let onDoubleClick: () -> Void
    @State private var hoveredStarLevel: Int? = nil
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.controlActiveState) private var controlActiveState

    private var isActivelySelected: Bool {
        isSelected && controlActiveState != .inactive
    }

    private var vcsBadgeForeground: Color {
        if isActivelySelected { return .white }
        return repo.vcsType == .svn ? .purple : .accentColor
    }

    private var vcsBadgeBackground: Color {
        if isActivelySelected { return Color.white.opacity(0.22) }
        return (repo.vcsType == .svn ? Color.purple : Color.accentColor).opacity(0.12)
    }

    private var cleanBadgeForeground: Color {
        if isActivelySelected { return .white }
        return colorScheme == .dark
            ? Color(red: 0.38, green: 0.80, blue: 0.64)
            : Color(red: 0.11, green: 0.49, blue: 0.37)
    }

    private var cleanBadgeBackground: Color {
        if isActivelySelected { return Color.white.opacity(0.20) }
        return colorScheme == .dark
            ? Color(red: 0.32, green: 0.78, blue: 0.60).opacity(0.16)
            : Color(red: 0.12, green: 0.55, blue: 0.41).opacity(0.10)
    }

    private var changedBadgeForeground: Color {
        if isActivelySelected { return .white }
        return colorScheme == .dark
            ? Color(red: 0.98, green: 0.52, blue: 0.42)
            : Color(red: 0.78, green: 0.28, blue: 0.18)
    }

    private var changedBadgeBackground: Color {
        if isActivelySelected { return Color.white.opacity(0.22) }
        return colorScheme == .dark
            ? Color(red: 0.95, green: 0.46, blue: 0.36).opacity(0.18)
            : Color(red: 0.86, green: 0.33, blue: 0.22).opacity(0.11)
    }

    var body: some View {
        let dirtyCount = snapshot?.fileStatuses.values.filter { $0.isActionableChange }.count ?? 0
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: repo.vcsType == .git ? "arrow.triangle.branch" : "server.rack")
                    .foregroundColor(vcsBadgeForeground)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(repo.name)
                            .fontWeight(.medium)
                        Text(repo.vcsType.displayName)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(vcsBadgeBackground)
                            .foregroundColor(vcsBadgeForeground)
                            .cornerRadius(3)
                        if let remoteHost = repo.remoteHost {
                            HStack(spacing: 3) {
                                Image(systemName: "network")
                                    .font(.system(size: 8.5, weight: .semibold))
                                Text(remoteHost.displayLabel)
                                    .font(.caption2.weight(.medium))
                            }
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(isActivelySelected ? Color.white.opacity(0.22) : Color.blue.opacity(0.12))
                            .foregroundColor(isActivelySelected ? .white : .blue)
                            .cornerRadius(3)
                        }
                        if let branch = snapshot?.branchName, !branch.isEmpty {
                            Text(branch)
                                .font(.caption)
                                .foregroundColor(isActivelySelected ? .white.opacity(0.85) : .secondary)
                        }
                        if let state = snapshot?.repoState, state != .normal {
                            Text(state.rawValue.uppercased())
                                .font(.system(size: 9.5, weight: .bold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(changedBadgeBackground)
                                .foregroundColor(changedBadgeForeground)
                                .cornerRadius(3)
                        }
                        if repo.isAutoDiscovered {
                            Text(L("Auto", "自动发现"))
                                .font(.caption2)
                                .foregroundColor(isActivelySelected ? .white.opacity(0.80) : .secondary)
                        }
                    }
                    Text(repo.displayPath)
                        .font(.caption)
                        .foregroundColor(isActivelySelected ? .white.opacity(0.85) : .secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                if snapshot != nil {
                    Text(dirtyCount == 0 ? L("Clean", "干净") : String(format: L("%d changed", "%d 项改动"), dirtyCount))
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(dirtyCount == 0 ? cleanBadgeBackground : changedBadgeBackground)
                        .foregroundColor(dirtyCount == 0 ? cleanBadgeForeground : changedBadgeForeground)
                        .cornerRadius(4)
                }
            }
            .padding(.vertical, 2)
            .onListRowDoubleClick(perform: onDoubleClick)

            HStack(spacing: 1) {
                let effectiveLevel = hoveredStarLevel ?? repo.starCount
                ForEach(1...3, id: \.self) { level in
                    let isFilled = level <= effectiveLevel
                    Button {
                        onSetStarCount(repo.starCount == level ? 0 : level)
                    } label: {
                        Image(systemName: isFilled ? "star.fill" : "star")
                            .font(.system(size: 12))
                            .foregroundColor(
                                isFilled
                                    ? Color(red: 0.96, green: 0.68, blue: 0.08)
                                    : (isActivelySelected
                                        ? Color.white.opacity(0.55)
                                        : Color.secondary.opacity(0.38))
                            )
                            .frame(width: 17, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        if hovering {
                            hoveredStarLevel = level
                        } else if hoveredStarLevel == level {
                            hoveredStarLevel = nil
                        }
                    }
                    .help(
                        repo.starCount == level
                            ? String(format: L("Click to clear %d-star priority", "点击取消 %d 星置顶"), level)
                            : String(format: L("Set %d-star priority", "设为 %d 星置顶"), level)
                    )
                }
            }
        }
    }
}
