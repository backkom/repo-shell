import Cocoa
import SwiftUI
import RepoShellShared
import RepoShellVcs
import RepoShellServices

@MainActor
final class WindowCoordinator {
    private var controllers: [String: HostedWindowController] = [:]
    private var activeAskpassFinishers: [String: (AskpassIPCResponse) -> Void] = [:]

    func openMainWindow(selectedTab: MainTab = .repositories) {
        let key = "main-window"
        if let existing = controllers[key] {
            existing.showAndFocus()
            return
        }
        let view = MainWindowView(initialTab: selectedTab)
        let ctrl = HostedWindowController(
            title: AppConstants.appName,
            size: NSSize(width: 760, height: 540),
            minSize: NSSize(width: 660, height: 460),
            autosaveName: "RepoShellMainWindow",
            rootView: view
        ) { [weak self] in
            self?.controllers.removeValue(forKey: key)
        }
        controllers[key] = ctrl
        ctrl.showAndFocus()
    }

    func openUpdateWindow() {
        let key = "software-update"
        if let existing = controllers[key] {
            existing.showAndFocus()
            return
        }
        let ctrl = HostedWindowController(
            title: L("Software Update", "软件更新"),
            size: NSSize(width: 520, height: 380),
            minSize: NSSize(width: 460, height: 320),
            rootView: UpdateWindowView()
        ) { [weak self] in
            self?.controllers.removeValue(forKey: key)
        }
        controllers[key] = ctrl
        ctrl.showAndFocus()
    }

    func openSetupWizard() {
        let key = "setup-wizard"
        if let existing = controllers[key] {
            existing.showAndFocus()
            return
        }
        let view = SetupWizardView { [weak self] in
            self?.controllers[key]?.close()
            self?.openMainWindow(selectedTab: .repositories)
        }
        let ctrl = HostedWindowController(
            title: L("RepoShell Setup Wizard", "RepoShell 设置向导"),
            size: NSSize(width: 600, height: 440),
            minSize: NSSize(width: 540, height: 400),
            rootView: view
        ) { [weak self] in
            self?.controllers.removeValue(forKey: key)
        }
        controllers[key] = ctrl
        ctrl.showAndFocus()
    }

    func handleActionPayload(id: UUID) {
        guard let payload = AppContainer.shared.storage.loadAndConsumeActionPayload(id: id),
              let action = MenuAction(rawValue: payload.actionRawValue) else {
            return
        }
        dispatch(
            action: action,
            repoPath: payload.repoPath,
            targetDir: payload.targetDirectoryPath,
            selectedPaths: payload.selectedPaths
        )
    }

    func handleURL(_ url: URL) {
        guard url.scheme?.lowercased() == AppConstants.urlScheme else { return }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = components?.queryItems ?? []

        if url.host == "action",
           let idStr = queryItems.first(where: { $0.name == "payloadId" })?.value,
           let uuid = UUID(uuidString: idStr) {
            handleActionPayload(id: uuid)
            return
        }

        if url.host == "vscode" {
            handleVSCodeRequest(queryItems)
            return
        }

        if url.host == "quickaction",
           let actRaw = queryItems.first(where: { $0.name == "action" })?.value,
           let action = MenuAction(rawValue: actRaw) {
            let baseDir = queryItems.first(where: { $0.name == "baseDir" })?.value ?? ""
            let paths = queryItems.filter { $0.name == "path" }.compactMap { $0.value }
            let config = AppContainer.shared.repositoryManager.currentConfigSnapshot()
            let lookup = paths.first ?? baseDir
            let matchedRepo = config.matchingRepository(for: lookup)
            dispatch(
                action: action,
                repoPath: matchedRepo?.path,
                targetDir: baseDir,
                selectedPaths: paths
            )
        }
    }

    private func handleVSCodeRequest(_ queryItems: [URLQueryItem]) {
        let actions = queryItems.filter { $0.name == "action" }
        guard actions.count == 1 else { return }
        let action: MenuAction
        switch actions[0].value {
        case "update": action = .gitPull
        case "commit": action = .gitCommit
        case "log": action = .showLog
        default: return
        }

        let pathItems = queryItems.filter { $0.name == "path" }
        let paths = pathItems.compactMap(\.value)
        guard !paths.isEmpty, paths.count == pathItems.count,
              paths.allSatisfy({ $0.hasPrefix("/") && !$0.utf8.contains(0) }) else { return }

        Task {
            let container = AppContainer.shared
            let config = container.repositoryManager.currentConfigSnapshot()
            let fileManager = FileManager.default
            var repo: String?
            var vcsType: VcsType?
            var targets: [String] = []
            for path in paths {
                let url = URL(fileURLWithPath: PathUtils.normalize(path))
                var isDirectory: ObjCBool = false
                guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                    AlertHelper.showInfo(L("File or Folder Not Found", "找不到文件或文件夹"), message: url.path)
                    return
                }
                let directory = (isDirectory.boolValue ? url : url.deletingLastPathComponent()).resolvingSymlinksInPath()
                let target = isDirectory.boolValue ? directory.path : directory.appendingPathComponent(url.lastPathComponent).path
                if targets.contains(target) { continue }

                async let gitRoot = container.gitProvider.detectRepositoryRoot(for: directory.path)
                async let svnRoot = container.svnProvider.detectRepositoryRoot(for: directory.path)
                let roots: [(path: String?, type: VcsType)] = [(await gitRoot, .git), (await svnRoot, .svn)]
                let configured = config.matchingRepository(for: target)
                let match = roots.compactMap { candidate -> (path: String, type: VcsType)? in
                    guard let root = candidate.path, PathUtils.isPath(target, insideOrEqualTo: root) else { return nil }
                    return (root, candidate.type)
                }.max { lhs, rhs in
                    if lhs.path != rhs.path { return lhs.path.count < rhs.path.count }
                    let preferredType = configured?.path == lhs.path ? configured?.vcsType : .git
                    return lhs.type != preferredType && rhs.type == preferredType
                }
                guard let match else {
                    AlertHelper.showInfo(L("No Git or SVN Working Copy Found", "找不到 Git 或 SVN 工作副本"), message: target)
                    return
                }
                guard repo == nil || (repo == match.path && vcsType == match.type) else {
                    AlertHelper.showInfo(
                        L("Select Items from One Working Copy", "请选择同一个工作副本中的项目"),
                        message: L("Run the command separately for each working copy.", "请在各工作副本中分别运行该命令。")
                    )
                    return
                }
                repo = match.path
                vcsType = match.type
                targets.append(target)
            }

            guard let repo, let vcsType else { return }
            if action == .gitPull && vcsType == .svn {
                NSApp.activate(ignoringOtherApps: true)
                guard AlertHelper.confirm(
                    title: L("SVN Update", "SVN 更新"),
                    message: targets.joined(separator: "\n"),
                    confirmTitle: L("Update", "更新")
                ) else { return }
            }
            dispatch(action: action, repoPath: repo, targetDir: repo, selectedPaths: targets, localVcsType: vcsType)
        }
    }

    func dispatch(
        action: MenuAction,
        repoPath: String?,
        targetDir: String,
        selectedPaths: [String],
        remoteSession: RemoteSession? = nil,
        localVcsType: VcsType? = nil
    ) {
        let container = AppContainer.shared
        let resolveTargetRepo: () -> String? = {
            if let remoteSession {
                return repoPath ?? remoteSession.repoPath
            }
            return self.resolveRepo(repoPath, targetDir: targetDir, selectedPaths: selectedPaths)
        }
        let resolvedVcsType: (String) -> VcsType = { repo in
            remoteSession?.vcsType ?? localVcsType ?? self.vcsType(for: repo)
        }

        switch action {
        case .showApp:
            openMainWindow(selectedTab: .repositories)

        case .upgradeApp:
            container.updateController.startUpgrade()

        case .addRepository:
            let candidate = selectedPaths.first ?? targetDir
            Task {
                do {
                    let entry = try await container.repositoryManager.addRepository(at: candidate)
                    container.triggerRefresh(repoPath: entry.path)
                    openMainWindow(selectedTab: .repositories)
                } catch {
                    AlertHelper.showError(error)
                }
            }

        case .excludeRepository:
            if let repo = repoPath ?? selectedPaths.first {
                if AlertHelper.confirm(
                    title: L("Exclude Repository", "排除版本库"),
                    message: String(format: L("Exclude \"%@\" from RepoShell monitoring?", "确定要将“%@”排除出 RepoShell 监控吗？"), repo)
                ) {
                    container.repositoryManager.excludeRepository(at: repo)
                }
            }

        case .refresh:
            container.triggerRefresh(repoPath: repoPath)

        case .gitClone:
            presentWindow(
                key: "clone-\(targetDir)",
                title: L("Git Clone", "Git 克隆"),
                size: NSSize(width: 540, height: 340),
                view: CloneWindowView(initialParentDir: targetDir)
            )

        case .gitInit:
            let dir = selectedPaths.first ?? targetDir
            presentWindow(
                key: "init-\(dir)",
                title: L("Create Git Repository", "创建 Git 版本库"),
                size: NSSize(width: 480, height: 220),
                view: CreateRepoWindowView(initialPath: dir)
            )

        case .gitCommit:
            guard let repo = resolveTargetRepo() else { return }
            if resolvedVcsType(repo) == .svn {
                dispatch(action: .svnCommit, repoPath: repo, targetDir: targetDir, selectedPaths: selectedPaths, remoteSession: remoteSession)
                return
            }
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            presentWindow(
                key: "commit-\(ctx.windowKeyScope)",
                title: L("Git Commit", "Git 提交") + " — \(ctx.displayRepoTitle)",
                size: NSSize(width: 820, height: 600),
                autosave: "CommitWindow",
                remoteSession: remoteSession,
                view: CommitWindowView(repoPath: repo, preselectedPaths: selectedPaths, remoteSession: remoteSession)
            )

        case .gitPull:
            guard let repo = resolveTargetRepo() else { return }
            if resolvedVcsType(repo) == .svn {
                dispatch(action: .svnUpdate, repoPath: repo, targetDir: targetDir, selectedPaths: selectedPaths, remoteSession: remoteSession)
                return
            }
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            presentWindow(
                key: "pull-\(ctx.windowKeyScope)",
                title: L("Git Pull", "Git 拉取") + " — \(ctx.displayRepoTitle)",
                size: NSSize(width: 520, height: 390),
                remoteSession: remoteSession,
                view: PullWindowView(repoPath: repo, remoteSession: remoteSession)
            )

        case .gitFetch:
            guard let repo = resolveTargetRepo() else { return }
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            presentWindow(
                key: "fetch-\(ctx.windowKeyScope)",
                title: L("Git Fetch", "Git 获取") + " — \(ctx.displayRepoTitle)",
                size: NSSize(width: 480, height: 290),
                remoteSession: remoteSession,
                view: FetchWindowView(repoPath: repo, remoteSession: remoteSession)
            )

        case .gitPush:
            guard let repo = resolveTargetRepo() else { return }
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            presentWindow(
                key: "push-\(ctx.windowKeyScope)",
                title: L("Git Push", "Git 推送") + " — \(ctx.displayRepoTitle)",
                size: NSSize(width: 620, height: 480),
                remoteSession: remoteSession,
                view: PushWindowView(repoPath: repo, remoteSession: remoteSession)
            )

        case .showLog:
            guard let repo = resolveTargetRepo() else { return }
            let normSelected = selectedPaths.first.map {
                remoteSession != nil ? PathUtils.normalizeRemotePath($0) : PathUtils.normalize($0)
            }
            let filterPath = selectedPaths.count == 1 && normSelected != repo ? selectedPaths[0] : nil
            if resolvedVcsType(repo) == .svn {
                openSvnLog(repoPath: repo, target: filterPath, remoteSession: remoteSession)
            } else {
                let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
                presentWindow(
                    key: "log-\(ctx.windowKeyScope)-\(filterPath ?? "")",
                    title: L("Show Log", "显示日志") + " — \(ctx.displayRepoTitle)",
                    size: NSSize(width: 960, height: 680),
                    autosave: "LogWindow",
                    remoteSession: remoteSession,
                    view: LogWindowView(repoPath: repo, initialPathFilter: filterPath, remoteSession: remoteSession)
                )
            }

        case .checkForModifications:
            guard let repo = resolveTargetRepo() else { return }
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            if resolvedVcsType(repo) == .svn {
                presentWindow(
                    key: "svn-modifications-\(ctx.windowKeyScope)",
                    title: L("Check for Modifications", "检测改动") + " — \(ctx.displayRepoTitle)",
                    size: NSSize(width: 860, height: 560),
                    autosave: "SvnModificationsWindow",
                    remoteSession: remoteSession,
                    view: SvnModificationsWindowView(repoPath: repo, remoteSession: remoteSession)
                )
            } else {
                presentWindow(
                    key: "modifications-\(ctx.windowKeyScope)",
                    title: L("Check for Modifications", "检测改动") + " — \(ctx.displayRepoTitle)",
                    size: NSSize(width: 840, height: 560),
                    autosave: "ModificationsWindow",
                    remoteSession: remoteSession,
                    view: ModificationsWindowView(repoPath: repo, remoteSession: remoteSession)
                )
            }

        case .browseReferences:
            guard let repo = resolveTargetRepo() else { return }
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            presentWindow(
                key: "refs-\(ctx.windowKeyScope)",
                title: L("Browse References", "浏览引用") + " — \(ctx.displayRepoTitle)",
                size: NSSize(width: 780, height: 520),
                remoteSession: remoteSession,
                view: ReferencesWindowView(repoPath: repo, remoteSession: remoteSession)
            )

        case .stashPush:
            guard let repo = resolveTargetRepo() else { return }
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            presentWindow(
                key: "stash-save-\(ctx.windowKeyScope)",
                title: L("Stash Save", "储藏") + " — \(ctx.displayRepoTitle)",
                size: NSSize(width: 640, height: 470),
                remoteSession: remoteSession,
                view: StashSaveWindowView(repoPath: repo, preselectedPaths: selectedPaths, remoteSession: remoteSession)
            )

        case .stashList:
            guard let repo = resolveTargetRepo() else { return }
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            presentWindow(
                key: "stash-list-\(ctx.windowKeyScope)",
                title: L("Stash List", "储藏列表") + " — \(ctx.displayRepoTitle)",
                size: NSSize(width: 740, height: 460),
                remoteSession: remoteSession,
                view: StashListWindowView(repoPath: repo, remoteSession: remoteSession)
            )

        case .repoBrowser:
            guard let repo = resolveTargetRepo() else { return }
            openRepoBrowser(repoPath: repo, revision: "HEAD", remoteSession: remoteSession)

        case .resolveConflicts:
            guard let repo = resolveTargetRepo() else { return }
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            if resolvedVcsType(repo) == .svn {
                let key = "svn-resolve-\(ctx.windowKeyScope)"
                presentWindow(
                    key: key,
                    title: L("Resolve Conflicts", "解决冲突") + " — \(ctx.displayRepoTitle)",
                    size: NSSize(width: 680, height: 460),
                    remoteSession: remoteSession,
                    view: SvnResolveConflictsWindowView(repoPath: repo, preselectedPaths: selectedPaths, windowKey: key, remoteSession: remoteSession)
                )
            } else {
                presentWindow(
                    key: "resolve-\(ctx.windowKeyScope)",
                    title: L("Resolve Conflicts", "解决冲突") + " — \(ctx.displayRepoTitle)",
                    size: NSSize(width: 680, height: 460),
                    remoteSession: remoteSession,
                    view: ResolveWindowView(repoPath: repo, remoteSession: remoteSession)
                )
            }

        case .revert:
            guard let repo = resolveTargetRepo() else { return }
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            if resolvedVcsType(repo) == .svn {
                let key = "svn-revert-\(ctx.windowKeyScope)"
                presentWindow(
                    key: key,
                    title: L("SVN Revert", "SVN 复原") + " — \(ctx.displayRepoTitle)",
                    size: NSSize(width: 660, height: 440),
                    remoteSession: remoteSession,
                    view: SvnRevertWindowView(repoPath: repo, preselectedPaths: selectedPaths, windowKey: key, remoteSession: remoteSession)
                )
            } else {
                presentWindow(
                    key: "revert-\(ctx.windowKeyScope)",
                    title: L("Revert", "复原") + " — \(ctx.displayRepoTitle)",
                    size: NSSize(width: 680, height: 460),
                    remoteSession: remoteSession,
                    view: RevertWindowView(repoPath: repo, preselectedPaths: selectedPaths, remoteSession: remoteSession)
                )
            }

        case .checkout:
            guard let repo = resolveTargetRepo() else { return }
            if resolvedVcsType(repo) == .svn {
                dispatch(action: .svnSwitch, repoPath: repo, targetDir: targetDir, selectedPaths: selectedPaths, remoteSession: remoteSession)
                return
            }
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            presentWindow(
                key: "checkout-\(ctx.windowKeyScope)",
                title: L("Checkout / Switch", "签出 / 切换") + " — \(ctx.displayRepoTitle)",
                size: NSSize(width: 500, height: 370),
                remoteSession: remoteSession,
                view: SwitchCheckoutWindowView(repoPath: repo, remoteSession: remoteSession)
            )

        case .createBranch:
            guard let repo = resolveTargetRepo() else { return }
            if resolvedVcsType(repo) == .svn {
                dispatch(action: .svnBranchTag, repoPath: repo, targetDir: targetDir, selectedPaths: selectedPaths, remoteSession: remoteSession)
                return
            }
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            presentWindow(
                key: "create-branch-\(ctx.windowKeyScope)",
                title: L("Create Branch", "创建分支") + " — \(ctx.displayRepoTitle)",
                size: NSSize(width: 480, height: 310),
                remoteSession: remoteSession,
                view: CreateBranchWindowView(repoPath: repo, remoteSession: remoteSession)
            )

        case .createTag:
            guard let repo = resolveTargetRepo() else { return }
            if resolvedVcsType(repo) == .svn {
                dispatch(action: .svnBranchTag, repoPath: repo, targetDir: targetDir, selectedPaths: selectedPaths, remoteSession: remoteSession)
                return
            }
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            presentWindow(
                key: "create-tag-\(ctx.windowKeyScope)",
                title: L("Create Tag", "创建标签") + " — \(ctx.displayRepoTitle)",
                size: NSSize(width: 480, height: 330),
                remoteSession: remoteSession,
                view: CreateTagWindowView(repoPath: repo, remoteSession: remoteSession)
            )

        case .merge:
            guard let repo = resolveTargetRepo() else { return }
            if resolvedVcsType(repo) == .svn {
                dispatch(action: .svnMerge, repoPath: repo, targetDir: targetDir, selectedPaths: selectedPaths)
                return
            }
            presentWindow(
                key: "merge-\(repo)",
                title: L("Merge", "合并") + " — \(URL(fileURLWithPath: repo).lastPathComponent)",
                size: NSSize(width: 520, height: 420),
                view: MergeWindowView(repoPath: repo)
            )

        case .abortMerge:
            guard let repo = resolveTargetRepo() else { return }
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            if AlertHelper.confirm(
                title: L("Abort Merge", "放弃合并"),
                message: L("Abort the current merge and reset working tree?", "确定要放弃当前合并并恢复工作目录吗？")
            ) {
                runTaskWithProgress(title: L("Abort Merge", "放弃合并"), repoPath: repo, remoteSession: remoteSession) { _ in
                    try await ctx.gitProvider.abortMerge(repoPath: repo)
                }
            }

        case .reset:
            guard let repo = resolveTargetRepo() else { return }
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            presentWindow(
                key: "reset-\(ctx.windowKeyScope)",
                title: L("Reset", "重置") + " — \(ctx.displayRepoTitle)",
                size: NSSize(width: 520, height: 360),
                remoteSession: remoteSession,
                view: ResetWindowView(repoPath: repo, remoteSession: remoteSession)
            )

        case .export:
            guard let repo = resolveTargetRepo() else { return }
            if resolvedVcsType(repo) == .svn {
                let source = selectedPaths.first ?? repo
                openSvnExport(source: source, repoPath: repo, revision: "WORKING")
            } else {
                let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
                presentWindow(
                    key: "export-\(ctx.windowKeyScope)",
                    title: L("Export", "导出") + " — \(ctx.displayRepoTitle)",
                    size: NSSize(width: 500, height: 300),
                    remoteSession: remoteSession,
                    view: ExportWindowView(repoPath: repo, remoteSession: remoteSession)
                )
            }

        case .diff:
            guard let repo = resolveTargetRepo() else { return }
            if resolvedVcsType(repo) == .svn {
                let target = selectedPaths.first ?? targetDir
                if let remoteSession {
                    Task {
                        let isDir = await remoteSession.svnProvider.backend.pathIsDirectory(target)
                        if isDir {
                            do {
                                let diff = try await remoteSession.svnProvider.diffText(repoPath: repo, paths: selectedPaths)
                                if diff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    AlertHelper.showInfo(L("No Differences", "无差异"), message: L("No textual changes found in selected folder.", "所选目录没有文本差异。"))
                                } else {
                                    let tmp = FileManager.default.temporaryDirectory
                                        .appendingPathComponent("svn-diff-\(UUID().uuidString.prefix(6)).diff")
                                    try diff.write(to: tmp, atomically: true, encoding: .utf8)
                                    NSWorkspace.shared.open(tmp)
                                }
                            } catch {
                                AlertHelper.showError(error)
                            }
                        } else {
                            openDiffWithRevision(repoPath: repo, filePath: target, revision: "BASE", rightTitle: L("Working Copy", "工作副本"), vcsType: .svn, remoteSession: remoteSession)
                        }
                    }
                } else {
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: target, isDirectory: &isDir), isDir.boolValue {
                        Task {
                            do {
                                let diff = try await container.svnProvider.diffText(repoPath: repo, paths: selectedPaths)
                                if diff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    AlertHelper.showInfo(L("No Differences", "无差异"), message: L("No textual changes found in selected folder.", "所选目录没有文本差异。"))
                                } else {
                                    let tmp = FileManager.default.temporaryDirectory
                                        .appendingPathComponent("svn-diff-\(UUID().uuidString.prefix(6)).diff")
                                    try diff.write(to: tmp, atomically: true, encoding: .utf8)
                                    NSWorkspace.shared.open(tmp)
                                }
                            } catch {
                                AlertHelper.showError(error)
                            }
                        }
                    } else {
                        openDiffWithRevision(repoPath: repo, filePath: target, revision: "BASE", rightTitle: L("Working Copy", "工作副本"))
                    }
                }
            } else if let file = selectedPaths.first {
                openDiffWithRevision(repoPath: repo, filePath: file, revision: "HEAD", rightTitle: L("Working Tree", "工作区"), remoteSession: remoteSession)
            }

        case .diffPrevious:
            guard let repo = resolveTargetRepo(),
                  let file = selectedPaths.first else { return }
            openDiffPreviousVersion(repoPath: repo, filePath: file, remoteSession: remoteSession)

        case .diffLater:
            guard let file = selectedPaths.first else { return }
            try? container.diffToolManager.saveDiffLater(filePath: file)

        case .diffWithLater:
            guard let file = selectedPaths.first,
                  let later = container.diffToolManager.loadDiffLater() else { return }
            launchDiffFiles(leftPath: later.filePath, rightPath: file, leftTitle: later.fileName, rightTitle: URL(fileURLWithPath: file).lastPathComponent)

        case .add:
            guard let repo = resolveTargetRepo() else { return }
            let isSvn = resolvedVcsType(repo) == .svn
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            runTaskWithProgress(title: isSvn ? L("SVN Add", "SVN 添加") : L("Git Add", "添加文件"), repoPath: repo, remoteSession: remoteSession) { _ in
                if isSvn {
                    return try await ctx.svnProvider.add(repoPath: repo, paths: selectedPaths)
                }
                return try await ctx.gitProvider.add(repoPath: repo, paths: selectedPaths)
            }

        case .delete:
            guard let repo = resolveTargetRepo() else { return }
            let isSvn = resolvedVcsType(repo) == .svn
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            if AlertHelper.confirm(
                title: L("Delete Files", "删除文件"),
                message: isSvn
                    ? L("Schedule selected items for SVN deletion and remove local copies?", "确定从 SVN 版本控制和工作副本删除所选文件吗？")
                    : L("Remove selected files from Git and working directory?", "确定要从 Git 和工作区删除所选文件吗？")
            ) {
                runTaskWithProgress(title: L("Delete", "删除"), repoPath: repo, remoteSession: remoteSession) { _ in
                    if isSvn {
                        return try await ctx.svnProvider.remove(repoPath: repo, paths: selectedPaths, keepLocal: false)
                    }
                    return try await ctx.gitProvider.remove(repoPath: repo, paths: selectedPaths, keepLocal: false)
                }
            }

        case .deleteKeepLocal:
            guard let repo = resolveTargetRepo() else { return }
            let isSvn = resolvedVcsType(repo) == .svn
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            runTaskWithProgress(title: L("Delete (Keep Local)", "删除（保留拷贝）"), repoPath: repo, remoteSession: remoteSession) { _ in
                if isSvn {
                    return try await ctx.svnProvider.remove(repoPath: repo, paths: selectedPaths, keepLocal: true)
                }
                return try await ctx.gitProvider.remove(repoPath: repo, paths: selectedPaths, keepLocal: true)
            }

        case .rename:
            guard let repo = resolveTargetRepo(),
                  let file = selectedPaths.first else { return }
            if resolvedVcsType(repo) == .svn {
                presentWindow(
                    key: "svn-move-\(file)",
                    title: L("SVN Rename", "SVN 重命名"),
                    size: NSSize(width: 480, height: 220),
                    view: SvnMoveRenameWindowView(repoPath: repo, sourcePath: file, isMove: false)
                )
            } else {
                presentWindow(
                    key: "rename-\(file)",
                    title: L("Rename", "重命名"),
                    size: NSSize(width: 460, height: 180),
                    view: RenameWindowView(repoPath: repo, sourcePath: file)
                )
            }

        case .addToIgnore:
            guard let repo = resolveTargetRepo() else { return }
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            if resolvedVcsType(repo) == .svn {
                let key = "svn-ignore-\(ctx.windowKeyScope)"
                presentWindow(
                    key: key,
                    title: L("Add to Ignore List", "添加到忽略清单") + (remoteSession != nil ? " — \(ctx.displayRepoTitle)" : ""),
                    size: NSSize(width: 500, height: 260),
                    remoteSession: remoteSession,
                    view: SvnAddToIgnoreWindowView(repoPath: repo, targetPaths: selectedPaths, windowKey: key, remoteSession: remoteSession)
                )
            } else {
                presentWindow(
                    key: "ignore-\(ctx.windowKeyScope)",
                    title: L("Add to Ignore List", "添加到忽略清单"),
                    size: NSSize(width: 480, height: 240),
                    remoteSession: remoteSession,
                    view: IgnoreWindowView(repoPath: repo, targetPaths: selectedPaths, remoteSession: remoteSession)
                )
            }

        case .repoInfo:
            guard let repo = resolveTargetRepo() else { return }
            if resolvedVcsType(repo) == .svn {
                dispatch(action: .svnInfo, repoPath: repo, targetDir: targetDir, selectedPaths: selectedPaths, remoteSession: remoteSession)
                return
            }
            presentWindow(
                key: "info-\(repo)",
                title: L("Repo Info", "版本库信息") + " — \(URL(fileURLWithPath: repo).lastPathComponent)",
                size: NSSize(width: 680, height: 500),
                view: RepoInfoWindowView(repoPath: repo)
            )

        case .cleanup:
            guard let repo = resolveTargetRepo() else { return }
            if resolvedVcsType(repo) == .svn {
                dispatch(action: .svnCleanup, repoPath: repo, targetDir: targetDir, selectedPaths: selectedPaths, remoteSession: remoteSession)
                return
            }
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            runTaskWithProgress(title: L("Cleanup (git gc)", "清理 (git gc)"), repoPath: repo, remoteSession: remoteSession) { _ in
                try await ctx.gitProvider.cleanup(repoPath: repo)
            }

        case .rebase:
            guard let repo = resolveTargetRepo() else { return }
            presentWindow(
                key: "rebase-\(repo)",
                title: L("Interactive Rebase", "交互式变基 (Rebase)") + " — \(URL(fileURLWithPath: repo).lastPathComponent)",
                size: NSSize(width: 820, height: 560),
                view: RebaseWindowView(repoPath: repo)
            )

        case .cherryPick:
            guard let repo = resolveTargetRepo() else { return }
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            presentWindow(
                key: "cherrypick-\(ctx.windowKeyScope)",
                title: L("Cherry-Pick", "摘取 (Cherry-Pick)") + " — \(ctx.displayRepoTitle)",
                size: NSSize(width: 760, height: 500),
                remoteSession: remoteSession,
                view: CherryPickWindowView(repoPath: repo, remoteSession: remoteSession)
            )

        case .showRefLog:
            guard let repo = resolveTargetRepo() else { return }
            presentWindow(
                key: "reflog-\(repo)",
                title: L("RefLog", "操作日志 (RefLog)") + " — \(URL(fileURLWithPath: repo).lastPathComponent)",
                size: NSSize(width: 860, height: 560),
                view: RefLogWindowView(repoPath: repo)
            )

        case .compareRevisions:
            guard let repo = resolveTargetRepo() else { return }
            openCompareRevisions(repoPath: repo, rev1: resolvedVcsType(repo) == .svn ? "1" : "HEAD~1", rev2: "HEAD", remoteSession: remoteSession)

        case .blame:
            guard let repo = resolveTargetRepo(),
                  let file = selectedPaths.first else { return }
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            if resolvedVcsType(repo) == .svn {
                let key = "blame-dlg-\(ctx.windowKeyScope)-\(file)"
                presentWindow(
                    key: key,
                    title: L("SVN Blame", "SVN 追溯") + (remoteSession != nil ? " — \(ctx.displayRepoTitle)" : ""),
                    size: NSSize(width: 460, height: 240),
                    remoteSession: remoteSession,
                    view: SvnBlameDialogView(repoPath: repo, filePath: file, windowKey: key, remoteSession: remoteSession)
                )
            } else {
                let key = "blame-dlg-\(ctx.windowKeyScope)-\(file)"
                presentWindow(
                    key: key,
                    title: L("Git Blame", "Git 追溯") + (remoteSession != nil ? " — \(ctx.displayRepoTitle)" : ""),
                    size: NSSize(width: 460, height: 240),
                    remoteSession: remoteSession,
                    view: BlameDialogView(repoPath: repo, filePath: file, windowKey: key, remoteSession: remoteSession)
                )
            }

        case .submoduleAdd:
            guard let repo = resolveRepo(repoPath, targetDir: targetDir, selectedPaths: selectedPaths) else { return }
            presentWindow(
                key: "sub-add-\(repo)",
                title: L("Add Submodule", "新增子模块"),
                size: NSSize(width: 500, height: 260),
                view: AddSubmoduleWindowView(repoPath: repo)
            )

        case .submoduleUpdate:
            guard let repo = resolveRepo(repoPath, targetDir: targetDir, selectedPaths: selectedPaths) else { return }
            presentWindow(
                key: "sub-update-\(repo)",
                title: L("Update Submodules", "更新子模块"),
                size: NSSize(width: 580, height: 420),
                view: UpdateSubmoduleWindowView(repoPath: repo)
            )

        case .submoduleManage:
            guard let repo = resolveRepo(repoPath, targetDir: targetDir, selectedPaths: selectedPaths) else { return }
            presentWindow(
                key: "sub-manage-\(repo)",
                title: L("Submodules", "管理子模块") + " — \(URL(fileURLWithPath: repo).lastPathComponent)",
                size: NSSize(width: 680, height: 440),
                view: SubmodulesWindowView(repoPath: repo)
            )

        // MARK: - V2 SVN Explicit Actions

        case .svnCommit:
            guard let repo = resolveTargetRepo() else { return }
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            let repoRoot = remoteSession != nil ? PathUtils.normalizeRemotePath(repo) : PathUtils.normalize(repo)
            let targets = Set(selectedPaths.map { remoteSession != nil ? PathUtils.normalizeRemotePath($0) : PathUtils.normalize($0) })
                .filter { PathUtils.isPath($0, insideOrEqualTo: repoRoot) }
            let scopePaths: [String]
            if remoteSession != nil {
                scopePaths = []
            } else {
                let hasSelectedDirectory = targets.contains { path in
                    var isDirectory: ObjCBool = false
                    return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
                }
                scopePaths = hasSelectedDirectory && !targets.contains(repoRoot) ? targets.sorted() : []
            }
            let windowKey = (["svn-commit-\(ctx.windowKeyScope)"] + scopePaths).joined(separator: "\0")
            presentWindow(
                key: windowKey,
                title: L("SVN Commit", "SVN 提交") + " — \(ctx.displayRepoTitle)",
                size: NSSize(width: 820, height: 600),
                autosave: "SvnCommitWindow",
                remoteSession: remoteSession,
                view: SvnCommitWindowView(
                    repoPath: repo,
                    preselectedPaths: selectedPaths,
                    scopePaths: scopePaths,
                    windowKey: windowKey,
                    remoteSession: remoteSession
                )
            )

        case .svnCheckout:
            openSvnCheckout(parentDir: targetDir)

        case .svnCreateRepo:
            let dir = selectedPaths.first ?? targetDir
            presentWindow(
                key: "svn-create-\(dir)",
                title: L("Create SVN Repository", "创建 SVN 版本库"),
                size: NSSize(width: 500, height: 240),
                view: SvnCreateRepoWindowView(initialPath: dir)
            )

        case .svnImport:
            let dir = selectedPaths.first ?? targetDir
            presentWindow(
                key: "svn-import-\(dir)",
                title: L("SVN Import", "SVN 导入"),
                size: NSSize(width: 540, height: 320),
                view: SvnImportWindowView(initialLocalPath: dir)
            )

        case .svnUpdate:
            guard let repo = resolveTargetRepo() else { return }
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            let updateTargets = selectedPaths.isEmpty ? [targetDir] : selectedPaths
            runTaskWithProgress(
                title: L("SVN Update", "SVN 更新") + " — \(ctx.displayRepoTitle)",
                repoPath: repo,
                remoteSession: remoteSession
            ) { onLine in
                try await container.runSvnInteractive(repoPath: repo, remoteSession: remoteSession) { env, auth in
                    try await ctx.svnProvider.update(
                        repoPath: repo,
                        options: SvnUpdateOptions(paths: updateTargets),
                        environment: env,
                        auth: auth,
                        onOutputLine: { line, _ in onLine(line) }
                    )
                }
            }

        case .svnUpdateToRevision:
            guard let repo = resolveTargetRepo() else { return }
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            let key = "svn-uprev-\(ctx.windowKeyScope)"
            presentWindow(
                key: key,
                title: L("Update to Revision", "更新至指定版本") + " — \(ctx.displayRepoTitle)",
                size: NSSize(width: 520, height: 390),
                remoteSession: remoteSession,
                view: SvnUpdateToRevisionWindowView(repoPath: repo, selectedPaths: selectedPaths, windowKey: key, remoteSession: remoteSession)
            )

        case .svnBranchTag:
            guard let repo = resolveRepo(repoPath, targetDir: targetDir, selectedPaths: selectedPaths) else { return }
            openSvnBranchTag(repoPath: repo, windowKeyOverride: "svn-branch-\(repo)")

        case .svnSwitch:
            guard let repo = resolveRepo(repoPath, targetDir: targetDir, selectedPaths: selectedPaths) else { return }
            presentWindow(
                key: "svn-switch-\(repo)",
                title: L("SVN Switch", "SVN 切换") + " — \(URL(fileURLWithPath: repo).lastPathComponent)",
                size: NSSize(width: 540, height: 350),
                view: SvnSwitchWindowView(repoPath: repo)
            )

        case .svnMerge:
            guard let repo = resolveRepo(repoPath, targetDir: targetDir, selectedPaths: selectedPaths) else { return }
            presentWindow(
                key: "svn-merge-\(repo)",
                title: L("SVN Merge", "SVN 合并") + " — \(URL(fileURLWithPath: repo).lastPathComponent)",
                size: NSSize(width: 600, height: 500),
                view: SvnMergeWindowView(repoPath: repo)
            )

        case .svnMove:
            guard let repo = resolveRepo(repoPath, targetDir: targetDir, selectedPaths: selectedPaths),
                  let src = selectedPaths.first else { return }
            presentWindow(
                key: "svn-move-\(src)",
                title: L("SVN Move", "SVN 移动"),
                size: NSSize(width: 480, height: 220),
                view: SvnMoveRenameWindowView(repoPath: repo, sourcePath: src, isMove: true)
            )

        case .svnCleanup:
            guard let repo = resolveTargetRepo() else { return }
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            let key = "svn-cleanup-\(ctx.windowKeyScope)"
            presentWindow(
                key: key,
                title: L("SVN Clean up", "SVN 清理") + " — \(ctx.displayRepoTitle)",
                size: NSSize(width: 520, height: 310),
                remoteSession: remoteSession,
                view: SvnCleanupWindowView(repoPath: repo, targetPaths: selectedPaths, windowKey: key, remoteSession: remoteSession)
            )

        case .svnInfo:
            guard let repo = resolveTargetRepo() else { return }
            let target = selectedPaths.first ?? repo
            openSvnInfo(repoPath: repo, target: target, isRemoteURL: false, remoteSession: remoteSession)

        case .svnUpgrade:
            guard let repo = resolveTargetRepo() else { return }
            let ctx = GitWorkspaceContext(repoPath: repo, remoteSession: remoteSession)
            if AlertHelper.confirm(
                title: L("Upgrade Working Copy", "升级工作副本"),
                message: L("Upgrade working copy metadata format to match your installed Subversion version?", "确定要升级此工作副本格式以匹配当前 Subversion 版本吗？")
            ) {
                runTaskWithProgress(title: L("SVN Upgrade", "SVN 升级工作副本") + (remoteSession != nil ? " — \(ctx.displayRepoTitle)" : ""), repoPath: repo, remoteSession: remoteSession) { onLine in
                    try await ctx.svnProvider.upgradeWorkingCopy(
                        repoPath: repo,
                        onOutputLine: { line, _ in onLine(line) }
                    )
                }
            }

        case .svnLock:
            guard let repo = resolveRepo(repoPath, targetDir: targetDir, selectedPaths: selectedPaths) else { return }
            let targets = selectedPaths.isEmpty ? [targetDir] : selectedPaths
            presentWindow(
                key: "svn-lock-\(repo)",
                title: L("Get Lock", "获取锁") + " — \(URL(fileURLWithPath: repo).lastPathComponent)",
                size: NSSize(width: 480, height: 230),
                view: SvnLockUnlockWindowView(repoPath: repo, targetPaths: targets, isUnlock: false)
            )

        case .svnUnlock:
            guard let repo = resolveRepo(repoPath, targetDir: targetDir, selectedPaths: selectedPaths) else { return }
            let targets = selectedPaths.isEmpty ? [targetDir] : selectedPaths
            presentWindow(
                key: "svn-unlock-\(repo)",
                title: L("Release Lock", "释放锁") + " — \(URL(fileURLWithPath: repo).lastPathComponent)",
                size: NSSize(width: 480, height: 210),
                view: SvnLockUnlockWindowView(repoPath: repo, targetPaths: targets, isUnlock: true)
            )

        case .svnProperties:
            guard let repo = resolveRepo(repoPath, targetDir: targetDir, selectedPaths: selectedPaths) else { return }
            let target = selectedPaths.first ?? repo
            openSvnProperties(repoPath: repo, target: target, isRemoteURL: false)

        case .svnRelocate:
            guard let repo = resolveRepo(repoPath, targetDir: targetDir, selectedPaths: selectedPaths) else { return }
            presentWindow(
                key: "svn-relocate-\(repo)",
                title: L("SVN Relocate", "SVN 重定位") + " — \(URL(fileURLWithPath: repo).lastPathComponent)",
                size: NSSize(width: 520, height: 220),
                view: SvnRelocateWindowView(repoPath: repo)
            )

        case .svnCreatePatch:
            guard let repo = resolveRepo(repoPath, targetDir: targetDir, selectedPaths: selectedPaths) else { return }
            presentWindow(
                key: "svn-mkpatch-\(repo)",
                title: L("Create Patch", "创建补丁") + " — \(URL(fileURLWithPath: repo).lastPathComponent)",
                size: NSSize(width: 520, height: 230),
                view: SvnCreatePatchWindowView(repoPath: repo, targetPaths: selectedPaths)
            )

        case .svnApplyPatch:
            guard let repo = resolveRepo(repoPath, targetDir: targetDir, selectedPaths: selectedPaths) else { return }
            presentWindow(
                key: "svn-appatch-\(repo)",
                title: L("Apply Patch", "应用补丁") + " — \(URL(fileURLWithPath: repo).lastPathComponent)",
                size: NSSize(width: 520, height: 270),
                view: SvnApplyPatchWindowView(repoPath: repo)
            )
        }
    }

    // MARK: - Helper Presentation Methods

    func presentWindow<V: View>(
        key: String,
        title: String,
        size: NSSize,
        autosave: String? = nil,
        remoteSession: RemoteSession? = nil,
        view: V
    ) {
        if let existing = controllers[key] {
            existing.showAndFocus()
            return
        }
        remoteSession?.windowOpened(key: key)
        let ctrl = HostedWindowController(
            title: title,
            size: size,
            autosaveName: autosave,
            rootView: view
        ) { [weak self] in
            self?.controllers.removeValue(forKey: key)
            remoteSession?.windowClosed(key: key)
        }
        controllers[key] = ctrl
        ctrl.showAndFocus()
    }

    func closeWindow(key: String) {
        controllers[key]?.close()
    }

    func openAuthConfig(for repoPath: String) {
        presentWindow(
            key: "auth-\(repoPath)",
            title: L("Authentication", "配置身份验证") + " — \(URL(fileURLWithPath: repoPath).lastPathComponent)",
            size: NSSize(width: 500, height: 340),
            view: AuthenticationConfigView(repoPath: repoPath)
        )
    }

    func openChangelists(repoPath: String, remoteSession: RemoteSession? = nil) {
        let ctx = GitWorkspaceContext(repoPath: repoPath, remoteSession: remoteSession)
        let key = "changelists-\(ctx.windowKeyScope)"
        presentWindow(
            key: key,
            title: L("Manage Changelists", "管理变更列表") + (remoteSession != nil ? " — \(ctx.displayRepoTitle)" : ""),
            size: NSSize(width: 480, height: 360),
            remoteSession: remoteSession,
            view: ChangelistsWindowView(repoPath: ctx.storageScopeKey, windowKey: key)
        )
    }

    func openHiddenFiles(repoPath: String, remoteSession: RemoteSession? = nil) {
        let ctx = GitWorkspaceContext(repoPath: repoPath, remoteSession: remoteSession)
        let key = "hidden-files-\(ctx.windowKeyScope)"
        presentWindow(
            key: key,
            title: L("Hidden Files", "隐藏文件规则") + (remoteSession != nil ? " — \(ctx.displayRepoTitle)" : ""),
            size: NSSize(width: 520, height: 380),
            remoteSession: remoteSession,
            view: HiddenFilesWindowView(repoPath: ctx.storageScopeKey, windowKey: key)
        )
    }

    func openEditNotes(repoPath: String, commitHash: String, currentNote: String, remoteSession: RemoteSession? = nil) {
        let ctx = GitWorkspaceContext(repoPath: repoPath, remoteSession: remoteSession)
        let key = "notes-\(ctx.windowKeyScope)-\(commitHash)"
        presentWindow(
            key: key,
            title: L("Edit Commit Notes", "编辑备注") + (remoteSession != nil ? " — \(ctx.displayRepoTitle)" : ""),
            size: NSSize(width: 500, height: 320),
            remoteSession: remoteSession,
            view: EditNotesWindowView(repoPath: repoPath, commitHash: commitHash, initialNote: currentNote, windowKey: key, remoteSession: remoteSession)
        )
    }

    func openEditCommitMessage(repoPath: String, initialMessage: String, remoteSession: RemoteSession? = nil, onSaved: @escaping () -> Void) {
        let ctx = GitWorkspaceContext(repoPath: repoPath, remoteSession: remoteSession)
        let key = "edit-msg-\(ctx.windowKeyScope)"
        presentWindow(
            key: key,
            title: L("Edit Commit Message", "编辑日志信息") + (remoteSession != nil ? " — \(ctx.displayRepoTitle)" : ""),
            size: NSSize(width: 500, height: 300),
            remoteSession: remoteSession,
            view: EditCommitMessageWindowView(repoPath: repoPath, initialMessage: initialMessage, windowKey: key, remoteSession: remoteSession, onSaved: onSaved)
        )
    }

    func openBlameResult(
        repoPath: String,
        filePath: String,
        revision: String,
        ignoreWhitespace: Bool,
        hideAuthorAndDate: Bool,
        vcsType: VcsType? = nil,
        remoteSession: RemoteSession? = nil
    ) {
        let isRemoteSvn = remoteSession == nil && SvnURLHelper.isRemoteURL(filePath)
        let resolvedType: VcsType = remoteSession?.vcsType ?? vcsType ?? (isRemoteSvn ? .svn : self.vcsType(for: repoPath))
        let displayName = isRemoteSvn ? SvnURLHelper.displayName(of: filePath) : URL(fileURLWithPath: filePath).lastPathComponent
        let ctx = GitWorkspaceContext(repoPath: repoPath, remoteSession: remoteSession)
        presentWindow(
            key: "blame-res-\(ctx.windowKeyScope)-\(filePath)-\(revision)",
            title: L("Blame", "追溯") + ": \(displayName) (\(revision))" + (remoteSession != nil ? " [\(remoteSession!.displayHostLabel)]" : ""),
            size: NSSize(width: 920, height: 620),
            remoteSession: remoteSession,
            view: BlameResultWindowView(
                repoPath: repoPath,
                filePath: filePath,
                revision: revision,
                ignoreWhitespace: ignoreWhitespace,
                hideAuthorAndDate: hideAuthorAndDate,
                vcsType: resolvedType,
                remoteSession: remoteSession
            )
        )
    }

    func openCherryPickWithCommits(repoPath: String, commits: [VcsCommit], remoteSession: RemoteSession? = nil) {
        let items = commits.enumerated().map { idx, c in
            GitCherryPickItem(order: idx + 1, hash: c.hash, shortHash: c.shortHash, author: c.author, date: c.date, message: c.subject)
        }
        let ctx = GitWorkspaceContext(repoPath: repoPath, remoteSession: remoteSession)
        let key = "cherrypick-\(ctx.windowKeyScope)-\(UUID().uuidString)"
        presentWindow(
            key: key,
            title: L("Cherry-Pick", "摘取 (Cherry-Pick)") + " — \(ctx.displayRepoTitle)",
            size: NSSize(width: 760, height: 500),
            remoteSession: remoteSession,
            view: CherryPickWindowView(repoPath: repoPath, initialItems: items, windowKey: key, remoteSession: remoteSession)
        )
    }

    func openCompareRevisions(repoPath: String, rev1: String, rev2: String, remoteSession: RemoteSession? = nil) {
        if remoteSession == nil && vcsType(for: repoPath) == .svn {
            presentWindow(
                key: "svn-compare-\(repoPath)-\(rev1)-\(rev2)",
                title: L("Compare Revisions", "比较版本") + " — r\(rev1) ↔ r\(rev2)",
                size: NSSize(width: 780, height: 540),
                view: SvnCompareRevisionsWindowView(repoPath: repoPath, initialRev1: rev1, initialRev2: rev2)
            )
        } else {
            let ctx = GitWorkspaceContext(repoPath: repoPath, remoteSession: remoteSession)
            let key = "compare-\(ctx.windowKeyScope)-\(rev1)-\(rev2)"
            let suffix = remoteSession != nil ? " [\(remoteSession!.displayHostLabel)]" : ""
            presentWindow(
                key: key,
                title: L("Compare Revisions", "比较版本") + " — \(rev1.prefix(7)) ↔ \(rev2.prefix(7))\(suffix)",
                size: NSSize(width: 780, height: 540),
                remoteSession: remoteSession,
                view: CompareRevisionsWindowView(repoPath: repoPath, initialRev1: rev1, initialRev2: rev2, windowKey: key, remoteSession: remoteSession)
            )
        }
    }

    func openSvnCompareURLs(
        repoPath: String?,
        url1: String,
        rev1: String = "HEAD",
        url2: String,
        rev2: String = "HEAD",
        remoteSession: RemoteSession? = nil
    ) {
        let titleName = "\(SvnURLHelper.displayName(of: url1))@\(rev1) ↔ \(SvnURLHelper.displayName(of: url2))@\(rev2)"
        let hostSuffix = remoteSession.map { " [\($0.displayHostLabel)]" } ?? ""
        let scope = remoteSession?.storageKey ?? "local"
        presentWindow(
            key: "svn-compare-urls-\(scope)-\(url1)-\(rev1)-\(url2)-\(rev2)",
            title: L("Compare URLs", "路径对比") + " — \(titleName)\(hostSuffix)",
            size: NSSize(width: 820, height: 560),
            remoteSession: remoteSession,
            view: SvnCompareRevisionsWindowView(
                repoPath: repoPath,
                initialRev1: rev1,
                initialRev2: rev2,
                url1: url1,
                url2: url2,
                remoteSession: remoteSession
            )
        )
    }

    func openRepoBrowser(repoPath: String, revision: String, remoteSession: RemoteSession? = nil) {
        if remoteSession == nil && vcsType(for: repoPath) == .svn {
            openSvnRepoBrowser(repoPath: repoPath, revision: revision)
        } else {
            let ctx = GitWorkspaceContext(repoPath: repoPath, remoteSession: remoteSession)
            let suffix = remoteSession != nil ? " [\(remoteSession!.displayHostLabel)]" : ""
            presentWindow(
                key: "browser-\(ctx.windowKeyScope)-\(revision)",
                title: L("Repo-browser", "版本库浏览器") + " (\(revision))\(suffix)",
                size: NSSize(width: 820, height: 560),
                remoteSession: remoteSession,
                view: RepoBrowserWindowView(repoPath: repoPath, initialRevision: revision, remoteSession: remoteSession)
            )
        }
    }

    func openSvnRepoBrowser(
        repoPath: String? = nil,
        initialURL: String = "",
        revision: String = "HEAD",
        forceNewWindow: Bool = false
    ) {
        let validRepo = repoPath.flatMap { (!$0.isEmpty && !SvnURLHelper.isRemoteURL($0)) ? $0 : nil }
        let key = forceNewWindow
            ? "svn-browser-\(UUID().uuidString)"
            : "svn-browser-\(validRepo ?? initialURL)-\(revision)"
        let titleSuffix = initialURL.isEmpty ? "" : " — \(SvnURLHelper.displayName(of: initialURL))"
        presentWindow(
            key: key,
            title: L("Repo-browser", "版本库浏览器") + " (\(revision))" + titleSuffix,
            size: NSSize(width: 920, height: 620),
            view: SvnRepoBrowserWindowView(repoPath: validRepo, initialURL: initialURL, initialRevision: revision)
        )
    }

    func openSvnLog(repoPath: String?, target: String?, remoteSession: RemoteSession? = nil) {
        let validRepo = repoPath.flatMap { (!$0.isEmpty && (remoteSession != nil || !SvnURLHelper.isRemoteURL($0))) ? $0 : nil }
        let hostSuffix = remoteSession.map { " [\($0.displayHostLabel)]" } ?? ""
        let suffix: String
        if let target, SvnURLHelper.isRemoteURL(target) {
            suffix = " — \(SvnURLHelper.displayName(of: target))\(hostSuffix)"
        } else if let validRepo {
            suffix = " — \(URL(fileURLWithPath: validRepo).lastPathComponent)\(hostSuffix)"
        } else {
            suffix = hostSuffix
        }
        let scopePrefix = remoteSession.map { "\($0.storageKey)-" } ?? ""
        presentWindow(
            key: "svn-log-\(scopePrefix)\(validRepo ?? "")-\(target ?? "")",
            title: L("Show Log", "显示日志") + suffix,
            size: NSSize(width: 960, height: 680),
            autosave: "SvnLogWindow",
            remoteSession: remoteSession,
            view: SvnLogWindowView(repoPath: validRepo, initialPathFilter: target, remoteSession: remoteSession)
        )
    }

    func openSvnRemoteMerge(
        repoPath: String?,
        initialSourceURL: String = "",
        initialTargetURL: String = "",
        initialRevisionRange: String = "",
        initialReverseMerge: Bool = false,
        lockTarget: Bool? = nil,
        onCommitted: (() -> Void)? = nil
    ) {
        let validRepo = repoPath.flatMap { (!$0.isEmpty && !SvnURLHelper.isRemoteURL($0)) ? $0 : nil }
        let trimmedTarget = initialTargetURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveLockTarget = lockTarget ?? !trimmedTarget.isEmpty
        let windowKey = "svn-remote-merge-\(UUID().uuidString)"
        let title = trimmedTarget.isEmpty
            ? L("SVN Remote Merge (No Checkout)", "SVN 远端合并（免签出）")
            : L("SVN Remote Merge", "SVN 远端合并") + " → \(SvnURLHelper.displayName(of: trimmedTarget))"
        presentWindow(
            key: windowKey,
            title: title,
            size: NSSize(width: 1080, height: 720),
            autosave: "SvnRemoteMergeWindow",
            view: SvnRemoteMergeWindowView(
                windowKey: windowKey,
                repoPath: validRepo,
                initialSourceURL: initialSourceURL,
                initialTargetURL: initialTargetURL,
                initialRevisionRange: initialRevisionRange,
                initialReverseMerge: initialReverseMerge,
                lockTarget: effectiveLockTarget,
                onCommitted: onCommitted
            )
        )
    }

    func openSvnProperties(
        repoPath: String?,
        target: String,
        isRemoteURL: Bool,
        onModified: (() -> Void)? = nil
    ) {
        let validRepo = repoPath.flatMap { (!$0.isEmpty && !SvnURLHelper.isRemoteURL($0)) ? $0 : nil }
        let effectiveRemote = isRemoteURL || SvnURLHelper.isRemoteURL(target)
        let titleName = effectiveRemote ? SvnURLHelper.displayName(of: target) : URL(fileURLWithPath: target).lastPathComponent
        presentWindow(
            key: "svn-props-\(target)",
            title: L("Properties", "属性") + " — \(titleName)",
            size: NSSize(width: 720, height: 490),
            view: SvnPropertiesWindowView(
                repoPath: validRepo,
                target: target,
                isRemoteURL: effectiveRemote,
                onModified: onModified
            )
        )
    }

    func openSvnInfo(repoPath: String?, target: String, isRemoteURL: Bool = false, remoteSession: RemoteSession? = nil) {
        let validRepo = repoPath.flatMap { (!$0.isEmpty && (remoteSession != nil || !SvnURLHelper.isRemoteURL($0))) ? $0 : nil }
        let effectiveRemote = isRemoteURL || SvnURLHelper.isRemoteURL(target)
        let titleName = effectiveRemote ? SvnURLHelper.displayName(of: target) : URL(fileURLWithPath: target).lastPathComponent
        let hostSuffix = remoteSession.map { " [\($0.displayHostLabel)]" } ?? ""
        let scopePrefix = remoteSession.map { "\($0.storageKey)-" } ?? ""
        let key = "svn-info-\(scopePrefix)\(target)"
        presentWindow(
            key: key,
            title: L("SVN Info", "SVN 信息") + " — \(titleName)\(hostSuffix)",
            size: NSSize(width: 620, height: 470),
            remoteSession: remoteSession,
            view: SvnInfoWindowView(repoPath: validRepo, targetPath: target, isRemoteURL: effectiveRemote, windowKey: key, remoteSession: remoteSession)
        )
    }

    func openSvnBranchTag(
        repoPath: String?,
        initialSourceURL: String? = nil,
        initialRepoRootURL: String? = nil,
        initialRevision: String = "HEAD",
        windowKeyOverride: String? = nil,
        onCompleted: (() -> Void)? = nil
    ) {
        let validRepo = repoPath.flatMap { (!$0.isEmpty && !SvnURLHelper.isRemoteURL($0)) ? $0 : nil }
        let key = windowKeyOverride ?? "svn-branch-\(initialSourceURL ?? validRepo ?? UUID().uuidString)"
        let titleSuffix = initialSourceURL.map { " — \(SvnURLHelper.displayName(of: $0))" }
            ?? validRepo.map { " — \(URL(fileURLWithPath: $0).lastPathComponent)" }
            ?? ""
        presentWindow(
            key: key,
            title: L("SVN Branch / Tag", "SVN 分支 / 标签") + titleSuffix,
            size: NSSize(width: 580, height: 450),
            view: SvnBranchTagWindowView(
                repoPath: validRepo,
                initialSourceURL: initialSourceURL,
                initialRepoRootURL: initialRepoRootURL,
                initialRevision: initialRevision,
                windowKey: key,
                onCompleted: onCompleted
            )
        )
    }

    func openSvnCheckout(parentDir: String? = nil, initialURL: String = "") {
        let dir = parentDir ?? FileManager.default.homeDirectoryForCurrentUser.path
        presentWindow(
            key: "svn-checkout-\(dir)",
            title: L("SVN Checkout", "SVN 签出"),
            size: NSSize(width: 560, height: 420),
            view: SvnCheckoutWindowView(initialParentDir: dir, initialURL: initialURL)
        )
    }

    func openSvnExport(source: String, repoPath: String? = nil, revision: String = "WORKING") {
        presentWindow(
            key: "svn-export-\(source)",
            title: L("SVN Export", "SVN 导出"),
            size: NSSize(width: 520, height: 320),
            view: SvnExportWindowView(sourcePathOrURL: source, repoPath: repoPath, initialRevision: revision)
        )
    }

    func openRemotes(repoPath: String, remoteSession: RemoteSession? = nil) {
        let ctx = GitWorkspaceContext(repoPath: repoPath, remoteSession: remoteSession)
        presentWindow(
            key: "remotes-\(ctx.windowKeyScope)",
            title: L("Manage Remotes", "管理远程") + " — \(ctx.displayRepoTitle)",
            size: NSSize(width: 580, height: 380),
            remoteSession: remoteSession,
            view: RemotesWindowView(repoPath: repoPath, remoteSession: remoteSession)
        )
    }

    func openImageDiff(leftPath: String, rightPath: String, leftTitle: String, rightTitle: String) {
        presentWindow(
            key: "imgdiff-\(UUID().uuidString)",
            title: L("Image Comparison", "图片对比") + " — \(URL(fileURLWithPath: rightPath).lastPathComponent)",
            size: NSSize(width: 860, height: 600),
            view: ImageDiffWindowView(leftPath: leftPath, rightPath: rightPath, leftTitle: leftTitle, rightTitle: rightTitle)
        )
    }

    // MARK: - Diff & Task Helpers

    func openDiffWithRevision(
        repoPath: String,
        filePath: String,
        revision: String,
        rightTitle: String,
        vcsType: VcsType? = nil,
        remoteSession: RemoteSession? = nil
    ) {
        let isRemoteSvn = SvnURLHelper.isRemoteURL(filePath)
        let effectiveType = remoteSession?.vcsType ?? vcsType ?? (isRemoteSvn ? .svn : self.vcsType(for: repoPath))
        let isSvn = effectiveType == .svn
        let ctx = GitWorkspaceContext(repoPath: repoPath, remoteSession: remoteSession)
        remoteSession?.beginOperation()
        Task {
            defer { remoteSession?.endOperation() }
            let ext = URL(fileURLWithPath: filePath).pathExtension
            let name = URL(fileURLWithPath: filePath).deletingPathExtension().lastPathComponent
            let suffix = ext.isEmpty ? "" : ".\(ext)"
            let tempFile = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(name)_\(revision.prefix(7))_\(UUID().uuidString.prefix(6))\(suffix)")
            do {
                if isSvn {
                    let validRepo = (repoPath.isEmpty || (remoteSession == nil && SvnURLHelper.isRemoteURL(repoPath))) ? nil : repoPath
                    try await AppContainer.shared.runSvnInteractive(
                        repoPath: validRepo,
                        targetURL: isRemoteSvn ? filePath : nil,
                        remoteSession: remoteSession
                    ) { env, auth in
                        try await ctx.svnProvider.extractFile(
                            repoPath: validRepo ?? "",
                            path: filePath,
                            revision: revision,
                            to: tempFile.path,
                            environment: env,
                            auth: auth
                        )
                    }
                    if let remoteSession, !isRemoteSvn {
                        let rightTempFile = FileManager.default.temporaryDirectory
                            .appendingPathComponent("\(name)_WT_\(UUID().uuidString.prefix(6))\(suffix)")
                        if let workingData = try await remoteSession.svnProvider.readWorkingFile(path: filePath) {
                            try workingData.write(to: rightTempFile, options: .atomic)
                        } else {
                            try Data().write(to: rightTempFile, options: .atomic)
                        }
                        launchDiffFiles(
                            leftPath: tempFile.path,
                            rightPath: rightTempFile.path,
                            leftTitle: revision,
                            rightTitle: "\(rightTitle) [\(remoteSession.displayHostLabel)]"
                        )
                    } else {
                        launchDiffFiles(leftPath: tempFile.path, rightPath: filePath, leftTitle: revision, rightTitle: rightTitle)
                    }
                } else if let remoteSession {
                    try await ctx.gitProvider.extractFile(repoPath: repoPath, path: filePath, revision: revision, to: tempFile.path)
                    let rightTempFile = FileManager.default.temporaryDirectory
                        .appendingPathComponent("\(name)_WT_\(UUID().uuidString.prefix(6))\(suffix)")
                    if let workingData = try await ctx.gitProvider.readWorkingFile(path: filePath) {
                        try workingData.write(to: rightTempFile, options: .atomic)
                    } else {
                        try Data().write(to: rightTempFile, options: .atomic)
                    }
                    launchDiffFiles(
                        leftPath: tempFile.path,
                        rightPath: rightTempFile.path,
                        leftTitle: revision,
                        rightTitle: "\(rightTitle) [\(remoteSession.displayHostLabel)]"
                    )
                } else {
                    try await ctx.gitProvider.extractFile(repoPath: repoPath, path: filePath, revision: revision, to: tempFile.path)
                    launchDiffFiles(leftPath: tempFile.path, rightPath: filePath, leftTitle: revision, rightTitle: rightTitle)
                }
            } catch {
                AlertHelper.showError(error)
            }
        }
    }

    func openDiffBetweenRevisions(
        repoPath: String,
        filePath: String,
        leftRev: String?,
        rightRev: String,
        vcsType: VcsType? = nil,
        remoteSession: RemoteSession? = nil,
        gitChange: VcsChangedPath? = nil
    ) {
        if let leftRev, SvnURLHelper.isRemoteURL(filePath) {
            openDiffBetweenURLs(repoPath: repoPath, leftURL: filePath, leftRev: leftRev, rightURL: filePath, rightRev: rightRev, remoteSession: remoteSession)
            return
        }
        let isSvn = (remoteSession?.vcsType ?? vcsType ?? self.vcsType(for: repoPath)) == .svn
        let ctx = GitWorkspaceContext(repoPath: repoPath, remoteSession: remoteSession)
        remoteSession?.beginOperation()
        Task {
            defer { remoteSession?.endOperation() }
            let ext = URL(fileURLWithPath: filePath).pathExtension
            let name = URL(fileURLWithPath: filePath).deletingPathExtension().lastPathComponent
            let suffix = ext.isEmpty ? "" : ".\(ext)"
            let leftTitle = leftRev ?? L("Before First Commit", "首次提交前")
            let tempLeft = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(name)_\(leftRev.map { String($0.prefix(7)) } ?? "empty")_\(UUID().uuidString.prefix(6))\(suffix)")
            let tempRight = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(name)_\(rightRev.prefix(7))_\(UUID().uuidString.prefix(6))\(suffix)")
            do {
                if isSvn {
                    guard let leftRev else { return }
                    let validRepo = (repoPath.isEmpty || (remoteSession == nil && SvnURLHelper.isRemoteURL(repoPath))) ? nil : repoPath
                    try await AppContainer.shared.runSvnInteractive(
                        repoPath: validRepo,
                        targetURL: (remoteSession == nil && SvnURLHelper.isRemoteURL(repoPath)) ? repoPath : nil,
                        remoteSession: remoteSession
                    ) { env, auth in
                        try await ctx.svnProvider.extractFile(
                            repoPath: validRepo ?? "",
                            path: filePath,
                            revision: leftRev,
                            to: tempLeft.path,
                            environment: env,
                            auth: auth
                        )
                        try await ctx.svnProvider.extractFile(
                            repoPath: validRepo ?? "",
                            path: filePath,
                            revision: rightRev,
                            to: tempRight.path,
                            environment: env,
                            auth: auth
                        )
                    }
                } else {
                    if let leftRev, gitChange?.action != "A" {
                        let leftPath = gitChange?.copyFromPath ?? filePath
                        try await ctx.gitProvider.extractFile(repoPath: repoPath, path: leftPath, revision: leftRev, to: tempLeft.path)
                    } else {
                        try Data().write(to: tempLeft, options: .atomic)
                    }
                    if gitChange?.action == "D" {
                        try Data().write(to: tempRight, options: .atomic)
                    } else {
                        try await ctx.gitProvider.extractFile(repoPath: repoPath, path: filePath, revision: rightRev, to: tempRight.path)
                    }
                }
                launchDiffFiles(leftPath: tempLeft.path, rightPath: tempRight.path, leftTitle: leftTitle, rightTitle: rightRev)
            } catch {
                try? FileManager.default.removeItem(at: tempLeft)
                try? FileManager.default.removeItem(at: tempRight)
                AlertHelper.showError(error)
            }
        }
    }

    func openDiffBetweenURLs(
        repoPath: String?,
        leftURL: String,
        leftRev: String,
        rightURL: String,
        rightRev: String,
        remoteSession: RemoteSession? = nil
    ) {
        let validRepo = repoPath.flatMap { (!$0.isEmpty && (remoteSession != nil || !SvnURLHelper.isRemoteURL($0))) ? $0 : nil }
        let activeSvn = remoteSession?.svnProvider ?? AppContainer.shared.svnProvider
        Task {
            let dispName = SvnURLHelper.displayName(of: rightURL)
            let ext = URL(fileURLWithPath: dispName).pathExtension
            let stem = URL(fileURLWithPath: dispName).deletingPathExtension().lastPathComponent
            let suffix = ext.isEmpty ? "" : ".\(ext)"
            let tempLeft = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(stem)_\(leftRev.prefix(7))_\(UUID().uuidString.prefix(6))\(suffix)")
            let tempRight = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(stem)_\(rightRev.prefix(7))_\(UUID().uuidString.prefix(6))\(suffix)")
            do {
                try await AppContainer.shared.runSvnInteractive(repoPath: validRepo, targetURL: leftURL, remoteSession: remoteSession) { env, auth in
                    try await activeSvn.extractFile(
                        repoPath: validRepo ?? "",
                        path: leftURL,
                        revision: leftRev,
                        to: tempLeft.path,
                        environment: env,
                        auth: auth
                    )
                }
                try await AppContainer.shared.runSvnInteractive(repoPath: validRepo, targetURL: rightURL, remoteSession: remoteSession) { env, auth in
                    try await activeSvn.extractFile(
                        repoPath: validRepo ?? "",
                        path: rightURL,
                        revision: rightRev,
                        to: tempRight.path,
                        environment: env,
                        auth: auth
                    )
                }
                launchDiffFiles(
                    leftPath: tempLeft.path,
                    rightPath: tempRight.path,
                    leftTitle: "\(SvnURLHelper.displayName(of: leftURL))@\(leftRev)",
                    rightTitle: "\(dispName)@\(rightRev)"
                )
            } catch {
                AlertHelper.showError(error)
            }
        }
    }

    func openDiffPreviousVersion(repoPath: String, filePath: String, remoteSession: RemoteSession? = nil) {
        let effectiveVcs = remoteSession?.vcsType ?? vcsType(for: repoPath)
        if effectiveVcs == .svn {
            let activeSvn = remoteSession?.svnProvider ?? AppContainer.shared.svnProvider
            Task {
                if let prevRev = try? await activeSvn.previousRevision(of: filePath, repoPath: repoPath) {
                    openDiffBetweenRevisions(repoPath: repoPath, filePath: filePath, leftRev: prevRev, rightRev: "BASE", vcsType: .svn, remoteSession: remoteSession)
                } else {
                    AlertHelper.showInfo(L("No Previous Version", "没有前一版本"), message: L("Could not determine an earlier SVN revision for this file.", "无法找到该文件的更早 SVN 修订版本。"))
                }
            }
        } else {
            openDiffBetweenRevisions(repoPath: repoPath, filePath: filePath, leftRev: "HEAD~1", rightRev: "HEAD", remoteSession: remoteSession)
        }
    }

    func openUntrackedFileDiff(filePath: String, rightTitle: String, remoteSession: RemoteSession? = nil) {
        remoteSession?.beginOperation()
        Task {
            defer { remoteSession?.endOperation() }
            do {
                let rightPath: String
                let workingTitle: String
                if let remoteSession {
                    rightPath = try await writeRemoteWorkingFileToTemp(path: filePath, session: remoteSession).path
                    workingTitle = "\(rightTitle) [\(remoteSession.displayHostLabel)]"
                } else {
                    rightPath = filePath
                    workingTitle = rightTitle
                }

                let name = URL(fileURLWithPath: filePath).lastPathComponent
                let emptyFile = FileManager.default.temporaryDirectory
                    .appendingPathComponent("\(name)_empty_\(UUID().uuidString)")
                try Data().write(to: emptyFile, options: .atomic)
                launchDiffFiles(
                    leftPath: emptyFile.path,
                    rightPath: rightPath,
                    leftTitle: L("Empty", "空白"),
                    rightTitle: workingTitle
                )
            } catch {
                AlertHelper.showError(error)
            }
        }
    }

    func openWorkingFile(repoPath: String, filePath: String, remoteSession: RemoteSession? = nil) {
        guard let remoteSession else {
            NSWorkspace.shared.open(URL(fileURLWithPath: filePath))
            return
        }
        remoteSession.beginOperation()
        Task {
            defer { remoteSession.endOperation() }
            do {
                let data: Data?
                if remoteSession.vcsType == .svn {
                    data = try await remoteSession.svnProvider.readWorkingFile(path: filePath)
                } else {
                    data = try await remoteSession.gitProvider.readWorkingFile(path: filePath)
                }
                guard let data else {
                    AlertHelper.showInfo(L("File Not Found", "文件不存在"), message: filePath)
                    return
                }
                let url = URL(fileURLWithPath: filePath)
                let ext = url.pathExtension
                let stem = url.deletingPathExtension().lastPathComponent
                let suffix = ext.isEmpty ? "" : ".\(ext)"
                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("\(stem)_remote_\(UUID().uuidString.prefix(6))\(suffix)")
                try data.write(to: tempURL, options: .atomic)
                NSWorkspace.shared.open(tempURL)
            } catch {
                AlertHelper.showError(error)
            }
        }
    }

    func compareTwoWorkingFiles(
        repoPath: String,
        leftPath: String,
        rightPath: String,
        leftTitle: String,
        rightTitle: String,
        remoteSession: RemoteSession? = nil
    ) {
        guard let remoteSession else {
            launchDiffFiles(leftPath: leftPath, rightPath: rightPath, leftTitle: leftTitle, rightTitle: rightTitle)
            return
        }
        remoteSession.beginOperation()
        Task {
            defer { remoteSession.endOperation() }
            do {
                let leftTemp = try await writeRemoteWorkingFileToTemp(path: leftPath, session: remoteSession)
                let rightTemp = try await writeRemoteWorkingFileToTemp(path: rightPath, session: remoteSession)
                launchDiffFiles(leftPath: leftTemp.path, rightPath: rightTemp.path, leftTitle: leftTitle, rightTitle: rightTitle)
            } catch {
                AlertHelper.showError(error)
            }
        }
    }

    private func writeRemoteWorkingFileToTemp(path: String, session: RemoteSession) async throws -> URL {
        let url = URL(fileURLWithPath: path)
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(stem)_cmp_\(UUID().uuidString.prefix(6))\(suffix)")
        let data: Data
        if session.vcsType == .svn {
            data = try await session.svnProvider.readWorkingFile(path: path) ?? Data()
        } else {
            data = try await session.gitProvider.readWorkingFile(path: path) ?? Data()
        }
        try data.write(to: tempURL, options: .atomic)
        return tempURL
    }

    func launchDiffFiles(leftPath: String, rightPath: String, leftTitle: String, rightTitle: String) {
        let prefs = AppContainer.shared.repositoryManager.currentConfigSnapshot().preferences
        do {
            let outcome = try AppContainer.shared.diffToolManager.launchDiff(
                leftPath: leftPath,
                rightPath: rightPath,
                leftTitle: leftTitle,
                rightTitle: rightTitle,
                preferences: prefs
            )
            switch outcome {
            case .launchedExternal:
                break
            case .openBuiltInImageDiff(let l, let r, let lt, let rt):
                openImageDiff(leftPath: l, rightPath: r, leftTitle: lt, rightTitle: rt)
            case .noToolConfigured:
                AlertHelper.showInfo(
                    L("No Diff Tool Configured", "未配置对比工具"),
                    message: L("Please select an external diff tool in RepoShell General Preferences.", "请在 RepoShell 通用偏好设置中选择外部对比工具。")
                )
            }
        } catch {
            AlertHelper.showError(error)
        }
    }

    func runTaskWithProgress(
        title: String,
        repoPath: String?,
        remoteSession: RemoteSession? = nil,
        operation: @escaping @Sendable (@escaping @Sendable (String) -> Void) async throws -> VcsCommandResult
    ) {
        let model = TaskProgressModel(
            title: title,
            repoPath: repoPath,
            isRemote: remoteSession != nil,
            remoteSession: remoteSession,
            operation: operation
        )
        let key = "task-\(UUID().uuidString)"
        let windowTitle: String
        if let repoPath, let remoteSession {
            let ctx = GitWorkspaceContext(repoPath: repoPath, remoteSession: remoteSession)
            windowTitle = "\(title) — \(ctx.displayRepoTitle)"
        } else {
            windowTitle = title
        }
        remoteSession?.windowOpened(key: key)
        let ctrl = HostedWindowController(
            title: windowTitle,
            size: NSSize(width: 580, height: 320),
            rootView: TaskProgressWindowView(model: model) { [weak self] in
                self?.controllers[key]?.close()
            }
        ) { [weak self] in
            self?.controllers.removeValue(forKey: key)
            remoteSession?.windowClosed(key: key)
        }
        controllers[key] = ctrl
        ctrl.showAndFocus()
        model.start()
    }

    func promptAskpass(request: AskpassIPCRequest, remoteWorkspace: Bool = false) async -> AskpassIPCResponse {
        if Task.isCancelled {
            return AskpassIPCResponse(approved: false)
        }
        let key = "askpass-\(request.requestId.uuidString)"
        let size = remoteWorkspace
            ? NSSize(width: 500, height: request.isRetry == true ? 355 : 330)
            : NSSize(width: 440, height: 240)
        let cancelBox = AskpassCancelBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                var completed = false
                let finish: (AskpassIPCResponse) -> Void = { [weak self] resp in
                    guard !completed else { return }
                    completed = true
                    self?.activeAskpassFinishers.removeValue(forKey: key)
                    let ctrl = self?.controllers.removeValue(forKey: key)
                    ctrl?.close()
                    continuation.resume(returning: resp)
                }

                self.activeAskpassFinishers[key] = finish
                let view = AskpassPromptView(request: request, remoteWorkspace: remoteWorkspace, onComplete: finish)
                let ctrl = HostedWindowController(
                    title: L("Authentication", "身份验证"),
                    size: size,
                    rootView: view
                ) { [weak self] in
                    self?.controllers.removeValue(forKey: key)
                    self?.activeAskpassFinishers.removeValue(forKey: key)?(AskpassIPCResponse(approved: false))
                }
                self.controllers[key] = ctrl
                ctrl.showAndFocus()

                cancelBox.setAction { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.activeAskpassFinishers.removeValue(forKey: key)?(AskpassIPCResponse(approved: false))
                    }
                }
            }
        } onCancel: {
            cancelBox.cancel()
        }
    }

    private func resolveRepo(_ repoPath: String?, targetDir: String, selectedPaths: [String]) -> String? {
        if let repoPath = repoPath { return repoPath }
        let cfg = AppContainer.shared.repositoryManager.currentConfigSnapshot()
        if let first = selectedPaths.first, let matched = cfg.matchingRepository(for: first) {
            return matched.path
        }
        return cfg.matchingRepository(for: targetDir)?.path
    }

    private func vcsType(for repoPath: String) -> VcsType {
        let cfg = AppContainer.shared.repositoryManager.currentConfigSnapshot()
        if let matched = cfg.matchingRepository(for: repoPath) {
            return matched.vcsType
        }
        let svnMarker = URL(fileURLWithPath: PathUtils.normalize(repoPath)).appendingPathComponent(".svn").path
        let gitMarker = URL(fileURLWithPath: PathUtils.normalize(repoPath)).appendingPathComponent(".git").path
        if FileManager.default.fileExists(atPath: svnMarker) && !FileManager.default.fileExists(atPath: gitMarker) {
            return .svn
        }
        return .git
    }
}

private final class AskpassCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var action: (@Sendable () -> Void)?

    func setAction(_ action: @escaping @Sendable () -> Void) {
        let shouldRunNow = lock.withLock { () -> Bool in
            if cancelled { return true }
            self.action = action
            return false
        }
        if shouldRunNow {
            action()
        }
    }

    func cancel() {
        let pending = lock.withLock { () -> (@Sendable () -> Void)? in
            if cancelled { return nil }
            cancelled = true
            let act = action
            action = nil
            return act
        }
        pending?()
    }
}
