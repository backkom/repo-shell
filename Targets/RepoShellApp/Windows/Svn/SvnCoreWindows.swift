import Cocoa
import SwiftUI
import RepoShellShared
import RepoShellVcs
import RepoShellServices

// MARK: - SVN Commit Window

struct SvnCommitWindowView: View {
    let repoPath: String
    let preselectedPaths: [String]
    let scopePaths: [String]
    let windowKey: String
    var remoteSession: RemoteSession? = nil

    private var context: GitWorkspaceContext {
        GitWorkspaceContext(repoPath: repoPath, remoteSession: remoteSession)
    }

    @State private var repoURL: String = ""
    @State private var wcRevision: String = ""
    @State private var branchLabel: String = ""
    @State private var items: [SvnDetailedStatusItem] = []
    @State private var selectedPaths: Set<String> = []
    @State private var highlightedPaths: Set<String> = []
    @State private var changelists: [Changelist] = []
    @State private var activeChangelist: String = "__all__"
    @State private var pathFilter: String = ""
    @State private var showUntracked: Bool = AppContainer.shared.repositoryManager.currentConfigSnapshot().preferences.commitShowUntracked
    @State private var message: String = ""
    @State private var keepLocks: Bool = false
    @State private var keepChangelists: Bool = false
    @State private var isLoading: Bool = false
    @State private var recentMessages: [String] = []
    @State private var hiddenPatterns: [String] = []
    @State private var hasInitializedSelection: Bool = false
    @State private var refreshTask: Task<Void, Never>?
    @State private var lastObservedSnapshotStatuses: [String: VcsFileStatus]?

    var body: some View {
        VStack(spacing: 0) {
            if let remoteSession {
                RemoteSessionBanner(session: remoteSession)
            }
            // Header Bar
            HStack(spacing: 8) {
                Text(L("Commit to:", "提交到："))
                    .font(.subheadline)
                    .foregroundColor(.secondary)

                Text(repoURL.isEmpty ? (branchLabel.isEmpty ? repoPath : branchLabel) : repoURL)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)

                if !wcRevision.isEmpty {
                    Text("r\(wcRevision)")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.12))
                        .cornerRadius(4)
                }

                Spacer()

                Button(L("Manage Changelists…", "变更列表…")) {
                    AppContainer.shared.windowCoordinator.openChangelists(repoPath: repoPath, remoteSession: remoteSession)
                }
                .controlSize(.small)

                Button(L("Hidden Files…", "隐藏规则…")) {
                    AppContainer.shared.windowCoordinator.openHiddenFiles(repoPath: repoPath, remoteSession: remoteSession)
                }
                .controlSize(.small)

                Button {
                    refresh()
                } label: {
                    if isLoading {
                        ProgressView().controlSize(.small)
                            .frame(width: 14, height: 14)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .controlSize(.small)
                .help(L("Refresh status", "刷新状态"))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            // Main Vertical Split: Message (top) + Changes Table (bottom)
            VSplitView {
                // Message Pane
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(L("Message:", "提交信息："))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.secondary)
                        let firstLineCount = message.split(separator: "\n", omittingEmptySubsequences: false).first?.count ?? 0
                        if !message.isEmpty {
                            Text(String(format: L("Subject: %d chars", "首行 %d 字符"), firstLineCount))
                                .font(.caption2.monospacedDigit())
                                .foregroundColor(firstLineCount > 72 ? .orange : .secondary)
                        }
                        Spacer()
                        Menu(L("Recent Messages", "最近提交信息")) {
                            if recentMessages.isEmpty {
                                Text(L("None", "无"))
                            } else {
                                ForEach(recentMessages, id: \.self) { msg in
                                    Button(msg.replacingOccurrences(of: "\n", with: " ").prefix(72) + (msg.count > 72 ? "…" : "")) {
                                        message = msg
                                    }
                                }
                            }
                        }
                        .menuStyle(.borderedButton)
                        .controlSize(.small)
                        .fixedSize()
                    }

                    ZStack(alignment: .topLeading) {
                        if message.isEmpty {
                            Text(L("Enter commit message… (⌘↩ to commit)", "输入提交说明…（⌘↩ 提交）"))
                                .font(.system(size: 13))
                                .foregroundColor(Color(nsColor: .placeholderTextColor))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 7)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: $message)
                            .font(.system(size: 13))
                            .scrollContentBackground(.hidden)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 4)
                    }
                    .frame(minHeight: 74, maxHeight: .infinity)
                    .background(Color(nsColor: .textBackgroundColor))
                    .cornerRadius(5)
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                    )
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(minHeight: 112, idealHeight: 136)

                // Changes Made Pane
                VStack(spacing: 6) {
                    HStack(spacing: 8) {
                        Text(L("Changes made (double-click on file for diff):", "变更列表（双击文件进行对比，空格切换勾选）："))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.secondary)

                        Spacer()

                        Picker("", selection: $activeChangelist) {
                            Text(L("All Changes", "全部更改")).tag("__all__")
                            ForEach(availableChangelistNames, id: \.self) { name in
                                Text(name).tag(name)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(maxWidth: 160)

                        SearchInputField(
                            placeholder: L("Filter paths…", "过滤路径…"),
                            text: $pathFilter,
                            width: 190
                        )
                    }

                    // Native AppKit File Table
                    Group {
                        if isLoading && items.isEmpty {
                            ProgressView()
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(Color(nsColor: .controlBackgroundColor))
                                .border(Color(nsColor: .separatorColor), width: 1)
                        } else if visibleItems.isEmpty {
                            EmptyStateBox(
                                systemImage: "checkmark.circle",
                                title: L("No Local Modifications", "工作副本没有本地更改"),
                                subtitle: L("Everything selected is clean or hidden by filters.", "当前筛选条件下没有需要提交的更改。")
                            )
                            .background(Color(nsColor: .controlBackgroundColor))
                            .border(Color(nsColor: .separatorColor), width: 1)
                        } else {
                            CommitFilesTableView(
                                rows: commitRows,
                                checkedPaths: $selectedPaths,
                                highlightedPaths: $highlightedPaths,
                                detailColumnTitle: L("Revision", "版本"),
                                vcsType: .svn,
                                changelists: changelists,
                                isRemote: context.isRemote,
                                onDoubleClick: { row in
                                    openFileDiff(for: row)
                                },
                                onContextAction: handleContextAction
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    // Table Footer Strip
                    let visible = visibleItems
                    let checkedVisibleCount = visible.filter { selectedPaths.contains($0.item.relativePath) }.count
                    HStack(spacing: 14) {
                        Toggle(L("Select / deselect all", "全选 / 取消全选"), isOn: Binding(
                            get: {
                                !visible.isEmpty && visible.allSatisfy { selectedPaths.contains($0.item.relativePath) }
                            },
                            set: { checked in
                                let visibleSet = Set(visible.map(\.item.relativePath))
                                if checked {
                                    selectedPaths.formUnion(visibleSet)
                                } else {
                                    selectedPaths.subtract(visibleSet)
                                }
                            }
                        ))

                        Toggle(L("Show unversioned files", "显示未版本控制文件"), isOn: $showUntracked)
                            .onChange(of: showUntracked) { newValue in
                                let current = AppContainer.shared.repositoryManager.currentConfigSnapshot().preferences.commitShowUntracked
                                if current != newValue {
                                    AppContainer.shared.repositoryManager.updatePreferences { prefs in
                                        prefs.commitShowUntracked = newValue
                                    }
                                }
                            }

                        Spacer()

                        if highlightedPaths.count > 1 {
                            Text(String(format: L("%d highlighted", "已选中 %d 行"), highlightedPaths.count))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        Text(String(format: L("%d selected, %d files total", "已勾选 %d 项，共 %d 个文件"), checkedVisibleCount, visible.count))
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 10)
                .frame(minHeight: 220)
            }

            Divider()

            // Bottom Action Bar
            let visibleCheckedCount = visibleItems.filter { selectedPaths.contains($0.item.relativePath) }.count
            HStack(spacing: 16) {
                Toggle(L("Keep locks", "保留文件锁"), isOn: $keepLocks)
                    .help(L("Do not unlock committed locked files (--no-unlock)", "提交后保留文件锁 (--no-unlock)"))
                Toggle(L("Keep changelists", "保留变更列表"), isOn: $keepChangelists)
                    .help(L("Keep changelist associations after commit (--keep-changelists)", "提交后保留变更列表关联 (--keep-changelists)"))

                Spacer()

                Button(L("Cancel", "取消")) {
                    AppContainer.shared.windowCoordinator.closeWindow(key: windowKey)
                }
                .keyboardShortcut(.escape, modifiers: [])

                Button(L("Commit", "提交")) {
                    executeCommit()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .frame(minWidth: 80)
                .disabled(visibleCheckedCount == 0)
            }
            .controlSize(.regular)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .onAppear {
            lastObservedSnapshotStatuses = AppContainer.shared.storage.loadStatusSnapshot(for: context.storageScopeKey)?.fileStatuses
            refresh(notifyStatusEngine: !context.isRemote)
        }
        .onDisappear {
            refreshTask?.cancel()
            refreshTask = nil
            context.triggerLocalRefreshIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: AppConstants.DistributedNotification.statusDidUpdate.cfName)) { note in
            guard !context.isRemote else { return }
            let normRepo = PathUtils.normalize(repoPath)
            if let rawUpdated = note.userInfo?["repoPath"] as? String,
               PathUtils.normalize(rawUpdated) != normRepo {
                return
            }
            let latestStatuses = AppContainer.shared.storage.loadStatusSnapshot(for: normRepo)?.fileStatuses
            if latestStatuses != lastObservedSnapshotStatuses {
                lastObservedSnapshotStatuses = latestStatuses
                refresh(notifyStatusEngine: false)
            }
        }
    }

    private var availableChangelistNames: [String] {
        var names = Set(changelists.map(\.name))
        for item in items {
            if let cl = item.changelist, !cl.isEmpty { names.insert(cl) }
        }
        return Array(names).sorted()
    }

    private var visibleItems: [SvnDetailedStatusItem] {
        let lowerFilter = pathFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let storeMatchFiles: Set<String>? = {
            if activeChangelist == "__all__" { return nil }
            if let found = changelists.first(where: { $0.name == activeChangelist }) {
                return Set(found.files)
            }
            return nil
        }()

        return items.filter { entry in
            let st = entry.item.status
            if st == .ignored || st == .external { return false }
            if !showUntracked && st == .untracked { return false }
            if AppContainer.shared.hiddenFilesStore.matches(relativePath: entry.item.relativePath, rules: hiddenPatterns) { return false }
            if activeChangelist != "__all__" {
                let inNative = entry.changelist == activeChangelist
                let inStore = storeMatchFiles?.contains(entry.item.relativePath) ?? false
                if !inNative && !inStore { return false }
            }
            if !lowerFilter.isEmpty && !entry.item.relativePath.lowercased().contains(lowerFilter) {
                return false
            }
            return true
        }
    }

    private var commitRows: [CommitFileRow] {
        visibleItems.map { entry in
            let revStr = entry.revision.flatMap { $0.isEmpty ? nil : "r\($0)" } ?? ""
            let lockSuffix = entry.localLock != nil ? " 🔒" : ""
            let displayPath = entry.item.relativePath.isEmpty ? "." : entry.item.relativePath
            return CommitFileRow(
                relativePath: entry.item.relativePath,
                absolutePath: entry.item.absolutePath,
                extensionText: entry.item.isDirectory ? "" : URL(fileURLWithPath: entry.item.relativePath).pathExtension,
                status: entry.item.status,
                statusDisplayText: AppContainer.shared.localized(entry.item.status.localizedLabelKey),
                isDirectory: entry.item.isDirectory,
                detailText: revStr + lockSuffix,
                tooltipText: displayPath,
                displayPath: displayPath
            )
        }
    }

    private func openFileDiff(for row: CommitFileRow) {
        if row.status == .untracked {
            AppContainer.shared.windowCoordinator.openUntrackedFileDiff(
                filePath: row.absolutePath,
                rightTitle: L("Working Copy", "工作副本"),
                remoteSession: remoteSession
            )
        } else {
            AppContainer.shared.windowCoordinator.openDiffWithRevision(
                repoPath: repoPath,
                filePath: row.absolutePath,
                revision: "BASE",
                rightTitle: L("Working Copy", "工作副本"),
                vcsType: .svn,
                remoteSession: remoteSession
            )
        }
    }

    private func handleContextAction(_ action: CommitFileContextAction) {
        switch action {
        case .diff(let row):
            openFileDiff(for: row)
        case .diffPrevious(let row):
            AppContainer.shared.windowCoordinator.openDiffPreviousVersion(repoPath: repoPath, filePath: row.absolutePath, remoteSession: remoteSession)
        case .showLog(let row):
            AppContainer.shared.windowCoordinator.dispatch(action: .showLog, repoPath: repoPath, targetDir: repoPath, selectedPaths: [row.absolutePath], remoteSession: remoteSession)
        case .blame(let row):
            AppContainer.shared.windowCoordinator.dispatch(action: .blame, repoPath: repoPath, targetDir: repoPath, selectedPaths: [row.absolutePath], remoteSession: remoteSession)
        case .update(let rows):
            let targets = rows
                .filter { $0.status != .untracked && $0.status != .ignored }
                .map(\.absolutePath)
            guard !targets.isEmpty else { return }
            performUpdate(paths: targets)
        case .add(let rows):
            performAdd(rows: rows)
        case .revert(let rows):
            let targets = rows
                .filter { $0.status != .untracked && $0.status != .ignored }
                .map(\.absolutePath)
            guard !targets.isEmpty, AlertHelper.confirm(
                title: L("SVN Revert", "SVN 复原"),
                message: rows.count == 1 ? rows[0].relativePath : String(format: L("Revert %d selected items?", "确定要复原所选 %d 项吗？"), targets.count)
            ) else { return }
            performRevert(paths: targets)
        case .delete(let rows):
            CommitFileDeletionHelper.confirmAndDelete(
                rows: rows,
                repoPath: repoPath,
                vcsType: .svn,
                remoteSession: remoteSession
            ) {
                refresh(notifyStatusEngine: !context.isRemote)
            }
        case .addToIgnore(let rows):
            AppContainer.shared.windowCoordinator.dispatch(action: .addToIgnore, repoPath: repoPath, targetDir: repoPath, selectedPaths: rows.map(\.absolutePath), remoteSession: remoteSession)
        case .hideFiles(let rows):
            _ = try? AppContainer.shared.hiddenFilesStore.addRules(rows.map(\.relativePath), for: context.storageScopeKey)
            hiddenPatterns = AppContainer.shared.hiddenFilesStore.loadRules(for: context.storageScopeKey)
        case .moveToChangelist(let rows, let clID):
            changelists = (try? AppContainer.shared.changelistStore.moveFiles(rows.map(\.relativePath), toChangelistID: clID, for: context.storageScopeKey)) ?? changelists
        case .openFile(let row):
            AppContainer.shared.windowCoordinator.openWorkingFile(repoPath: repoPath, filePath: row.absolutePath, remoteSession: remoteSession)
        case .revealInFinder(let rows):
            if !context.isRemote {
                NSWorkspace.shared.activateFileViewerSelecting(rows.map { URL(fileURLWithPath: $0.absolutePath) })
            }
        case .copyPaths(let rows):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(rows.map(\.relativePath).joined(separator: "\n"), forType: .string)
        }
    }

    private func isCommittable(_ entry: SvnDetailedStatusItem) -> Bool {
        let status = entry.item.status
        guard status != .normal && status != .ignored && status != .external else { return false }
        return scopePaths.isEmpty || scopePaths.contains {
            PathUtils.isPath(entry.item.absolutePath, insideOrEqualTo: $0)
        }
    }

    private func refresh(notifyStatusEngine: Bool = true) {
        refreshTask?.cancel()
        isLoading = true
        let scopeKey = context.storageScopeKey
        changelists = AppContainer.shared.changelistStore.load(for: scopeKey)
        hiddenPatterns = AppContainer.shared.hiddenFilesStore.loadRules(for: scopeKey)
        recentMessages = AppContainer.shared.recentHistoryStore.load().svnCommitMessages
        let prefs = AppContainer.shared.repositoryManager.currentConfigSnapshot().preferences
        if showUntracked != prefs.commitShowUntracked {
            showUntracked = prefs.commitShowUntracked
        }

        let ctx = context
        refreshTask = Task {
            defer {
                if !Task.isCancelled {
                    isLoading = false
                }
            }
            do {
                let info = try await ctx.svnProvider.info(target: repoPath, workingDirectory: repoPath)
                guard !Task.isCancelled else { return }
                repoURL = info.url
                wcRevision = info.revision
                branchLabel = info.formattedBranchName
                let detailed = try await ctx.svnProvider.detailedStatus(
                    repoPath: repoPath,
                    checkRemote: false,
                    includeIgnored: false,
                    includeUntracked: true
                )
                guard !Task.isCancelled else { return }
                let committable = detailed.items.filter(isCommittable)

                let previousStatusByPath = Dictionary(
                    self.items.map { ($0.item.relativePath, $0.item.status) },
                    uniquingKeysWith: { first, _ in first }
                )
                self.items = committable
                if notifyStatusEngine {
                    ctx.triggerLocalRefreshIfNeeded()
                }

                let normRepo = PathUtils.normalize(repoPath)
                let preSet = Set(preselectedPaths.map { PathUtils.normalize($0) })
                let matchesPreselection: (SvnDetailedStatusItem) -> Bool = { entry in
                    if preSet.isEmpty || preSet.contains(normRepo) {
                        return entry.item.status != .untracked
                    }
                    return preSet.contains(entry.item.absolutePath)
                        || (entry.item.status != .untracked && preSet.contains { sel in
                            PathUtils.isPath(entry.item.absolutePath, insideOrEqualTo: sel)
                        })
                }

                let validPaths = Set(committable.map(\.item.relativePath))
                self.highlightedPaths = self.highlightedPaths.intersection(validPaths)

                if !hasInitializedSelection {
                    self.selectedPaths = Set(committable.filter(matchesPreselection).map(\.item.relativePath))
                    self.hasInitializedSelection = true
                } else {
                    var nextSelected = self.selectedPaths.intersection(validPaths)
                    for entry in committable {
                        let rel = entry.item.relativePath
                        let newStatus = entry.item.status
                        let oldStatus = previousStatusByPath[rel]
                        if newStatus == .untracked {
                            if oldStatus != nil && oldStatus != .untracked {
                                nextSelected.remove(rel)
                            }
                        } else if oldStatus == nil {
                            if matchesPreselection(entry) {
                                nextSelected.insert(rel)
                            }
                        } else if oldStatus == .untracked {
                            nextSelected.insert(rel)
                        }
                    }
                    self.selectedPaths = nextSelected
                }
            } catch {
                if !Task.isCancelled {
                    AlertHelper.showError(error)
                }
            }
        }
    }

    private func performAdd(rows: [CommitFileRow]) {
        let addRows = rows.filter { $0.status == .untracked }
        let targets = addRows.map(\.absolutePath)
        guard !targets.isEmpty else { return }

        let ctx = context
        Task {
            do {
                _ = try await ctx.svnProvider.add(repoPath: repoPath, paths: targets)
            } catch {
                AlertHelper.showError(error)
                return
            }

            // Cancel any in-flight pre-add full scan so stale results cannot overwrite the new Added status.
            refreshTask?.cancel()
            refreshTask = nil

            let targetRelSet = Set(addRows.map(\.relativePath))
            let targetAbsList = targets.map { ctx.isRemote ? PathUtils.normalizeRemotePath($0) : PathUtils.normalize($0) }
            var nextItems = self.items
            for idx in nextItems.indices {
                let rel = nextItems[idx].item.relativePath
                let abs = ctx.isRemote ? PathUtils.normalizeRemotePath(nextItems[idx].item.absolutePath) : PathUtils.normalize(nextItems[idx].item.absolutePath)
                let matches = targetRelSet.contains(rel)
                    || (nextItems[idx].item.status == .untracked && targetAbsList.contains { PathUtils.isPath($0, insideOrEqualTo: abs) })
                if matches && nextItems[idx].item.status == .untracked {
                    nextItems[idx].item.status = .added
                    nextItems[idx].item.indexStatusCode = "A"
                    nextItems[idx].item.workTreeStatusCode = " "
                    nextItems[idx].itemStatus = "added"
                    self.selectedPaths.insert(rel)
                }
            }
            self.items = nextItems

            if let targeted = try? await ctx.svnProvider.detailedStatus(
                repoPath: repoPath,
                paths: targets,
                checkRemote: false,
                includeIgnored: false,
                includeUntracked: true
            ) {
                let committableTargets = targeted.items.filter(isCommittable)
                if !committableTargets.isEmpty {
                    var merged = self.items
                    var indexByRel = Dictionary(uniqueKeysWithValues: merged.enumerated().map { ($0.element.item.relativePath, $0.offset) })
                    for entry in committableTargets {
                        let rel = entry.item.relativePath
                        if let existingIdx = indexByRel[rel] {
                            merged[existingIdx] = entry
                        } else {
                            indexByRel[rel] = merged.count
                            merged.append(entry)
                        }
                        if entry.item.status != .untracked {
                            self.selectedPaths.insert(rel)
                        }
                    }
                    self.items = merged
                }
            }

            refresh(notifyStatusEngine: true)
        }
    }

    private func performUpdate(paths: [String]) {
        guard !paths.isEmpty else { return }
        let ctx = context
        let session = remoteSession
        AppContainer.shared.windowCoordinator.runTaskWithProgress(
            title: L("SVN Update", "SVN 更新") + " — \(ctx.displayRepoTitle)",
            repoPath: repoPath,
            remoteSession: session
        ) { onLine in
            do {
                let res = try await AppContainer.shared.runSvnInteractive(repoPath: repoPath, remoteSession: session) { env, auth in
                    try await ctx.svnProvider.update(
                        repoPath: repoPath,
                        options: SvnUpdateOptions(paths: paths),
                        environment: env,
                        auth: auth,
                        onOutputLine: { line, _ in onLine(line) }
                    )
                }
                await MainActor.run { refresh(notifyStatusEngine: true) }
                return res
            } catch {
                await MainActor.run { refresh(notifyStatusEngine: true) }
                throw error
            }
        }
    }

    private func performRevert(paths: [String]) {
        let ctx = context
        AppContainer.shared.windowCoordinator.runTaskWithProgress(
            title: L("SVN Revert", "SVN 复原"),
            repoPath: repoPath,
            remoteSession: remoteSession
        ) { onLine in
            do {
                let res = try await ctx.svnProvider.revert(
                    repoPath: repoPath,
                    paths: paths,
                    onOutputLine: { line, _ in onLine(line) }
                )
                await MainActor.run { refresh(notifyStatusEngine: true) }
                return res
            } catch {
                await MainActor.run { refresh(notifyStatusEngine: true) }
                throw error
            }
        }
    }

    private func executeCommit() {
        let prefs = AppContainer.shared.repositoryManager.currentConfigSnapshot().preferences
        let trimmedMsg = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if prefs.checkEmptyCommitMessage && trimmedMsg.isEmpty {
            AlertHelper.showInfo(
                L("Commit Message Required", "请填写提交信息"),
                message: L("Commit message cannot be empty (configurable in General preferences).", "提交信息不能为空（可在通用偏好设置中关闭此检查）。")
            )
            return
        }

        let selectedEntries = visibleItems.filter { selectedPaths.contains($0.item.relativePath) }
        guard !selectedEntries.isEmpty else { return }

        if selectedEntries.contains(where: { $0.item.status == .unmerged }) {
            AlertHelper.showInfo(
                L("Conflicts Present", "存在未解决的冲突"),
                message: L("Please resolve conflicted files before committing.", "请先解决冲突文件后再提交。")
            )
            return
        }

        let autoAdd = selectedEntries.filter { $0.item.status == .untracked }.map(\.item.relativePath)
        let autoDelete = selectedEntries.filter { $0.item.status == .missing }.map(\.item.relativePath)
        let commitPaths = selectedEntries.map(\.item.relativePath)
        let nativeCl = (activeChangelist != "__all__" && selectedEntries.allSatisfy { $0.changelist == activeChangelist })
            ? activeChangelist
            : nil
        let msg = trimmedMsg
        let keepLocksVal = keepLocks
        let keepClVal = keepChangelists

        let ctx = context
        let session = remoteSession
        AppContainer.shared.recentHistoryStore.recordSvnCommitMessage(msg)
        AppContainer.shared.windowCoordinator.closeWindow(key: windowKey)

        AppContainer.shared.windowCoordinator.runTaskWithProgress(
            title: L("SVN Commit", "SVN 提交") + " — \(ctx.displayRepoTitle)",
            repoPath: repoPath,
            remoteSession: session
        ) { onLine in
            try await AppContainer.shared.runSvnInteractive(repoPath: repoPath, remoteSession: session) { env, auth in
                try await ctx.svnProvider.svnCommit(
                    repoPath: repoPath,
                    paths: commitPaths,
                    message: msg,
                    changelist: nativeCl,
                    depth: .empty,
                    keepLocks: keepLocksVal,
                    keepChangelists: keepClVal,
                    autoAddPaths: autoAdd,
                    autoDeletePaths: autoDelete,
                    environment: env,
                    auth: auth,
                    onOutputLine: { line, _ in onLine(line) }
                )
            }
        }
    }
}

// MARK: - SVN Check for Modifications

struct SvnModificationsWindowView: View {
    let repoPath: String
    var remoteSession: RemoteSession? = nil

    private var context: GitWorkspaceContext {
        GitWorkspaceContext(repoPath: repoPath, remoteSession: remoteSession)
    }

    @State private var items: [SvnDetailedStatusItem] = []
    @State private var againstRev: String?
    @State private var selectedIDs: Set<String> = []
    @State private var checkRemote: Bool = false
    @State private var showUnversioned: Bool = true
    @State private var showIgnored: Bool = false
    @State private var showLocks: Bool = true
    @State private var filterText: String = ""
    @State private var isLoading: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            if let remoteSession {
                RemoteSessionBanner(session: remoteSession)
            }
            HStack(spacing: 10) {
                Button {
                    checkRemote = false
                    load(remote: false)
                } label: {
                    Label(L("Refresh Local", "刷新本地"), systemImage: "arrow.clockwise")
                }

                Button {
                    checkRemote = true
                    load(remote: true)
                } label: {
                    Label(L("Check Repository (-u)", "检查版本库 (-u)"), systemImage: "network")
                }
                .buttonStyle(.borderedProminent)

                if let rev = againstRev {
                    Text("HEAD: r\(rev)")
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                }

                Spacer()

                Toggle(L("Unversioned", "未版本控制"), isOn: $showUnversioned)
                Toggle(L("Ignored", "已忽略"), isOn: $showIgnored)
                    .onChange(of: showIgnored) { _ in load(remote: checkRemote) }
                Toggle(L("Locks", "锁信息"), isOn: $showLocks)

                SearchInputField(
                    placeholder: L("Filter…", "过滤…"),
                    text: $filterText,
                    width: 170
                )
            }
            .controlSize(.small)
            .padding(10)

            Divider()

            TableColumnHeaderBar(
                columns: svnModColumns,
                horizontalPadding: 12,
                spacing: 10
            )

            if isLoading && items.isEmpty {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredItems.isEmpty {
                EmptyStateBox(
                    systemImage: "doc.text.magnifyingglass",
                    title: L("Working Copy is Clean", "未检测到改动"),
                    subtitle: checkRemote
                        ? L("No local or incoming repository changes found.", "本地与远端均无待处理变更。")
                        : L("Click \"Check Repository (-u)\" to inspect incoming updates or server locks.", "可点击「检查版本库 (-u)」查看远端待更新项和锁定状态。")
                )
            } else {
                List(filteredItems, selection: $selectedIDs) { entry in
                    HStack(spacing: 10) {
                        StatusBadgeLabel(status: entry.item.status)
                            .frame(width: 90, alignment: .leading)

                        FileTypeIconView(path: entry.item.relativePath, isDirectory: entry.item.isDirectory)

                        Text(entry.item.relativePath)
                            .font(.system(size: 12.5))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if checkRemote, let rem = entry.remoteItemStatus, rem != "none" {
                            Text("Remote: \(rem)")
                                .font(.caption)
                                .foregroundColor(.blue)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.blue.opacity(0.12))
                                .cornerRadius(4)
                        }

                        if showLocks, let lock = entry.localLock ?? entry.remoteLock {
                            Label(lock.owner, systemImage: entry.localLock != nil ? "lock.fill" : "lock")
                                .font(.caption)
                                .foregroundColor(.orange)
                        }

                        Text(entry.revision.map { "r\($0)" } ?? "")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                            .frame(width: 56, alignment: .trailing)

                        Text(entry.commitAuthor ?? "")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .frame(width: 90, alignment: .trailing)
                            .lineLimit(1)
                    }
                    .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 12))
                    .tag(entry.id)
                    .contentShape(Rectangle())
                    .onListRowDoubleClick {
                        if entry.item.status == .untracked {
                            AppContainer.shared.windowCoordinator.openWorkingFile(repoPath: repoPath, filePath: entry.item.absolutePath, remoteSession: remoteSession)
                        } else {
                            AppContainer.shared.windowCoordinator.openDiffWithRevision(
                                repoPath: repoPath,
                                filePath: entry.item.absolutePath,
                                revision: "BASE",
                                rightTitle: L("Working Copy", "工作副本"),
                                vcsType: .svn,
                                remoteSession: remoteSession
                            )
                        }
                    }
                    .contextMenu {
                        let targetItems = resolvedActionItems(fallback: entry)
                        let selPaths = targetItems.map(\.item.absolutePath)
                        let versionedPaths = targetItems
                            .filter { $0.item.status != .untracked && $0.item.status != .ignored }
                            .map(\.item.absolutePath)
                        if entry.item.status == .untracked {
                            Button(L("Open", "打开")) {
                                AppContainer.shared.windowCoordinator.openWorkingFile(repoPath: repoPath, filePath: entry.item.absolutePath, remoteSession: remoteSession)
                            }
                        } else {
                            Button(L("Diff", "对比")) {
                                AppContainer.shared.windowCoordinator.openDiffWithRevision(
                                    repoPath: repoPath,
                                    filePath: entry.item.absolutePath,
                                    revision: "BASE",
                                    rightTitle: L("Working Copy", "工作副本"),
                                    vcsType: .svn,
                                    remoteSession: remoteSession
                                )
                            }
                        }
                        if targetItems.contains(where: { $0.item.status == .untracked }) {
                            Button(L("Add", "添加")) {
                                performAddItems(targetItems)
                            }
                        }
                        Button(L("SVN Commit…", "SVN 提交…")) {
                            AppContainer.shared.windowCoordinator.dispatch(action: .svnCommit, repoPath: repoPath, targetDir: repoPath, selectedPaths: selPaths, remoteSession: remoteSession)
                        }
                        if !versionedPaths.isEmpty {
                            Button(L("SVN Update…", "SVN 更新…")) {
                                AppContainer.shared.windowCoordinator.dispatch(action: .svnUpdate, repoPath: repoPath, targetDir: repoPath, selectedPaths: versionedPaths, remoteSession: remoteSession)
                            }
                            Button(L("Revert…", "复原…")) {
                                AppContainer.shared.windowCoordinator.dispatch(action: .revert, repoPath: repoPath, targetDir: repoPath, selectedPaths: versionedPaths, remoteSession: remoteSession)
                            }
                        }
                        Button(L("Delete…", "删除…")) {
                            performDelete(targetItems)
                        }
                        Divider()
                        if !context.isRemote {
                            Button(L("Get Lock…", "获取锁…")) {
                                AppContainer.shared.windowCoordinator.dispatch(action: .svnLock, repoPath: repoPath, targetDir: repoPath, selectedPaths: selPaths)
                            }
                            Button(L("Release Lock…", "释放锁…")) {
                                AppContainer.shared.windowCoordinator.dispatch(action: .svnUnlock, repoPath: repoPath, targetDir: repoPath, selectedPaths: selPaths)
                            }
                        }
                        Button(L("Show Log", "显示日志")) {
                            AppContainer.shared.windowCoordinator.dispatch(action: .showLog, repoPath: repoPath, targetDir: repoPath, selectedPaths: [entry.item.absolutePath], remoteSession: remoteSession)
                        }
                    }
                }
            }

            Divider()

            HStack {
                Text(summaryText)
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                Button(L("Commit…", "提交…")) {
                    let targets = filteredItems.filter { selectedIDs.contains($0.id) }.map(\.item.absolutePath)
                    AppContainer.shared.windowCoordinator.dispatch(action: .svnCommit, repoPath: repoPath, targetDir: repoPath, selectedPaths: targets, remoteSession: remoteSession)
                }
                Button(L("Update", "更新")) {
                    let targets = filteredItems.filter { selectedIDs.contains($0.id) }.map(\.item.absolutePath)
                    AppContainer.shared.windowCoordinator.dispatch(action: .svnUpdate, repoPath: repoPath, targetDir: repoPath, selectedPaths: targets, remoteSession: remoteSession)
                }
            }
            .padding(10)
        }
        .onAppear { load(remote: false) }
    }

    private var svnModColumns: [TableColumnSpec] {
        [
            TableColumnSpec(L("Status", "状态"), width: 90),
            TableColumnSpec(L("Path", "路径")),
            TableColumnSpec(L("Rev", "版本"), width: 56, alignment: .trailing),
            TableColumnSpec(L("Author", "作者"), width: 90, alignment: .trailing)
        ]
    }

    private var filteredItems: [SvnDetailedStatusItem] {
        let lower = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return items.filter { entry in
            let st = entry.item.status
            if !showUnversioned && st == .untracked { return false }
            if !showIgnored && st == .ignored { return false }
            let hasRemote = checkRemote && (entry.remoteItemStatus ?? "none") != "none"
            if st == .normal && !hasRemote && entry.localLock == nil && entry.remoteLock == nil {
                return false
            }
            if !lower.isEmpty && !entry.item.relativePath.lowercased().contains(lower) {
                return false
            }
            return true
        }
    }

    private var summaryText: String {
        let list = filteredItems
        let mod = list.filter { $0.item.status == .modified }.count
        let add = list.filter { $0.item.status == .added }.count
        let del = list.filter { $0.item.status == .deleted }.count
        let mis = list.filter { $0.item.status == .missing }.count
        let con = list.filter { $0.item.status == .unmerged }.count
        let unc = list.filter { $0.item.status == .untracked }.count
        let lck = list.filter { $0.localLock != nil || $0.remoteLock != nil }.count
        return String(
            format: L(
                "Total: %d | Modified: %d | Added: %d | Deleted: %d | Missing: %d | Conflict: %d | Untracked: %d | Locked: %d",
                "共 %d 项 | 修改 %d | 新增 %d | 删除 %d | 丢失 %d | 冲突 %d | 未版本控制 %d | 已锁定 %d"
            ),
            list.count, mod, add, del, mis, con, unc, lck
        )
    }

    private func resolvedActionItems(fallback: SvnDetailedStatusItem) -> [SvnDetailedStatusItem] {
        guard selectedIDs.contains(fallback.id) else { return [fallback] }
        let chosen = filteredItems.filter { selectedIDs.contains($0.id) }
        return chosen.isEmpty ? [fallback] : chosen
    }

    private func performAddItems(_ entries: [SvnDetailedStatusItem]) {
        let addEntries = entries.filter { $0.item.status == .untracked }
        let addPaths = addEntries.map(\.item.absolutePath)
        guard !addPaths.isEmpty else { return }

        let ctx = context
        Task {
            do {
                _ = try await ctx.svnProvider.add(repoPath: repoPath, paths: addPaths)
            } catch {
                AlertHelper.showError(error)
                return
            }

            let targetRelSet = Set(addEntries.map(\.item.relativePath))
            let targetAbsList = addPaths.map { ctx.isRemote ? PathUtils.normalizeRemotePath($0) : PathUtils.normalize($0) }
            var nextItems = self.items
            for idx in nextItems.indices {
                let rel = nextItems[idx].item.relativePath
                let abs = ctx.isRemote ? PathUtils.normalizeRemotePath(nextItems[idx].item.absolutePath) : PathUtils.normalize(nextItems[idx].item.absolutePath)
                let matches = targetRelSet.contains(rel)
                    || (nextItems[idx].item.status == .untracked && targetAbsList.contains { PathUtils.isPath($0, insideOrEqualTo: abs) })
                if matches && nextItems[idx].item.status == .untracked {
                    nextItems[idx].item.status = .added
                    nextItems[idx].item.indexStatusCode = "A"
                    nextItems[idx].item.workTreeStatusCode = " "
                    nextItems[idx].itemStatus = "added"
                }
            }
            self.items = nextItems

            if let targeted = try? await ctx.svnProvider.detailedStatus(
                repoPath: repoPath,
                paths: addPaths,
                checkRemote: false,
                includeIgnored: showIgnored,
                includeUntracked: true
            ) {
                var merged = self.items
                var indexByRel = Dictionary(uniqueKeysWithValues: merged.enumerated().map { ($0.element.item.relativePath, $0.offset) })
                for entry in targeted.items {
                    let rel = entry.item.relativePath
                    if let existingIdx = indexByRel[rel] {
                        merged[existingIdx] = entry
                    } else {
                        indexByRel[rel] = merged.count
                        merged.append(entry)
                    }
                }
                self.items = merged
            }

            ctx.triggerLocalRefreshIfNeeded()
            load(remote: checkRemote)
        }
    }

    private func performDelete(_ entries: [SvnDetailedStatusItem]) {
        let targets = entries.map {
            DeletableFileTarget(
                relativePath: $0.item.relativePath,
                absolutePath: $0.item.absolutePath,
                status: $0.item.status
            )
        }
        let ctx = context
        CommitFileDeletionHelper.confirmAndDelete(
            targets: targets,
            repoPath: repoPath,
            vcsType: .svn,
            remoteSession: remoteSession
        ) {
            ctx.triggerLocalRefreshIfNeeded()
            load(remote: checkRemote)
        }
    }

    private func load(remote: Bool) {
        isLoading = true
        let ctx = context
        let session = remoteSession
        Task {
            defer { isLoading = false }
            do {
                let res: SvnDetailedStatusResult
                if remote {
                    res = try await AppContainer.shared.runSvnInteractive(repoPath: repoPath, remoteSession: session) { env, auth in
                        try await ctx.svnProvider.detailedStatus(
                            repoPath: repoPath,
                            checkRemote: true,
                            includeIgnored: showIgnored,
                            includeUntracked: true,
                            environment: env,
                            auth: auth
                        )
                    }
                } else {
                    res = try await ctx.svnProvider.detailedStatus(
                        repoPath: repoPath,
                        checkRemote: false,
                        includeIgnored: showIgnored,
                        includeUntracked: true
                    )
                }
                self.items = res.items
                self.selectedIDs = self.selectedIDs.intersection(Set(res.items.map(\.id)))
                self.againstRev = res.againstRevision
            } catch {
                AlertHelper.showError(error)
            }
        }
    }
}

// MARK: - SVN Show Log Window

struct SvnLogWindowView: View {
    let repoPath: String?
    let initialPathFilter: String?
    let remoteSession: RemoteSession?

    @State private var commits: [VcsCommit] = []
    @State private var commitIndexByID: [String: VcsCommit] = [:]
    @State private var selectedCommitIDs: Set<String> = []
    @State private var displayedCommitID: String?
    @State private var detailUpdateTask: Task<Void, Never>?
    @State private var loadTask: Task<Void, Never>?
    @State private var searchQuery: String = ""
    @State private var revisionRange: String = ""
    @State private var stopOnCopy: Bool = false
    @State private var useMergeHistory: Bool = false
    @State private var targetPathFilter: String
    @State private var resolvedTargetURL: String = ""
    @State private var resolvedRepoRootURL: String = ""
    @State private var isLoading: Bool = false
    @State private var editingCommit: VcsCommit?
    @State private var canLoadMore: Bool = true

    init(repoPath: String?, initialPathFilter: String? = nil, remoteSession: RemoteSession? = nil) {
        self.repoPath = repoPath
        self.initialPathFilter = initialPathFilter
        self.remoteSession = remoteSession
        _targetPathFilter = State(initialValue: initialPathFilter ?? "")
    }

    private var activeSvnProvider: SvnProvider {
        remoteSession?.svnProvider ?? AppContainer.shared.svnProvider
    }

    private var validRepoPath: String? {
        guard let repoPath else { return nil }
        let trimmed = repoPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, (remoteSession != nil || !SvnURLHelper.isRemoteURL(trimmed)) else { return nil }
        return trimmed
    }

    private var isRemoteContext: Bool {
        validRepoPath == nil || SvnURLHelper.isRemoteURL(targetPathFilter)
    }

    private var effectiveLogTarget: String {
        if !targetPathFilter.isEmpty { return targetPathFilter }
        if validRepoPath != nil { return "." }
        return resolvedTargetURL
    }

    private var effectiveRemoteURL: String {
        if !resolvedTargetURL.isEmpty { return resolvedTargetURL }
        if SvnURLHelper.isRemoteURL(targetPathFilter) { return targetPathFilter }
        return ""
    }

    private var targetSelectedCommitID: String? {
        if let firstMatch = commits.first(where: { selectedCommitIDs.contains($0.id) }) {
            return firstMatch.id
        }
        return commits.first?.id
    }

    private var activeCommit: VcsCommit? {
        if let displayedCommitID, let match = commitIndexByID[displayedCommitID] {
            return match
        }
        return commits.first
    }

    var body: some View {
        VStack(spacing: 0) {
            if let remoteSession {
                RemoteSessionBanner(session: remoteSession)
            }
            if isRemoteContext || !targetPathFilter.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: isRemoteContext ? "network" : "doc.text")
                        .font(.caption)
                        .foregroundColor(.accentColor)
                    Text(effectiveRemoteURL.isEmpty ? targetPathFilter : effectiveRemoteURL)
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer()
                    if selectedCommitIDs.count > 1 {
                        Text(String(format: L("%d revisions selected", "已选择 %d 个修订"), selectedCommitIDs.count))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.55))

                Divider()
            }

            HStack(spacing: 8) {
                SearchInputField(
                    placeholder: L("Search author / message / path…", "搜索作者 / 提交信息 / 路径…"),
                    text: $searchQuery,
                    onSubmit: { loadInitial() }
                )

                TextField(L("Rev range (e.g. HEAD:100)", "版本范围 (如 HEAD:100)"), text: $revisionRange)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 170)
                    .onSubmit { loadInitial() }

                Toggle(L("Stop on copy", "复制点停止"), isOn: $stopOnCopy)
                    .toggleStyle(.checkbox)
                    .onChange(of: stopOnCopy) { _ in loadInitial() }
                Toggle(L("Merge history (-g)", "合并历史 (-g)"), isOn: $useMergeHistory)
                    .toggleStyle(.checkbox)
                    .onChange(of: useMergeHistory) { _ in loadInitial() }

                Button {
                    loadInitial()
                } label: {
                    if isLoading {
                        ProgressView().controlSize(.small).frame(width: 14, height: 14)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .help(L("Refresh Log", "刷新日志"))
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            VSplitView {
                VStack(spacing: 0) {
                    TableColumnHeaderBar(
                        columns: [
                            TableColumnSpec(L("Revision", "修订"), width: 72),
                            TableColumnSpec(L("Author", "作者"), width: 100),
                            TableColumnSpec(L("Message", "提交信息")),
                            TableColumnSpec(L("Date", "日期"), width: 140, alignment: .trailing)
                        ],
                        horizontalPadding: 12,
                        spacing: 10
                    )

                    if isLoading && commits.isEmpty {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if commits.isEmpty {
                        EmptyStateBox(
                            systemImage: "clock.arrow.circlepath",
                            title: L("No Log Entries", "暂无日志记录"),
                            subtitle: L("Adjust your search filter or check repository connection.", "请调整筛选条件或检查网络连接。")
                        )
                    } else {
                        LogCommitsTableView(
                            commits: commits,
                            selectedCommitIDs: $selectedCommitIDs,
                            layoutStyle: .svn,
                            showsGraph: false,
                            allowsMultipleSelection: true,
                            shaWidth: 72,
                            authorWidth: 100,
                            dateWidth: 140,
                            horizontalPadding: 12,
                            columnSpacing: 10,
                            onPopulateContextMenu: { clickedCommit, selectedCommits, menu in
                                populateSvnLogContextMenu(menu, commit: clickedCommit, selectedCommits: selectedCommits)
                            }
                        )
                        .onChange(of: selectedCommitIDs) { _ in
                            scheduleDetailRefresh()
                        }
                    }

                    if canLoadMore && !commits.isEmpty {
                        Divider()
                        HStack {
                            Spacer()
                            Button(L("Load Next Page…", "加载下一页…")) {
                                loadNextPage()
                            }
                            .disabled(isLoading)
                            Spacer()
                        }
                        .padding(.vertical, 6)
                    }
                }
                .frame(minHeight: 240)

                // Detail bottom split (decoupled from row highlight)
                if let commit = activeCommit {
                    SvnLogDetailSection(
                        repoPath: validRepoPath,
                        repoRootURL: resolvedRepoRootURL,
                        commit: commit,
                        remoteSession: remoteSession,
                        onEditMessage: { editingCommit = commit },
                        onDiffChangedPath: { ch in diffChangedPath(ch, revision: commit.hash) }
                    )
                    .equatable()
                } else {
                    EmptyStateBox(
                        systemImage: "doc.plaintext",
                        title: L("Select a Revision", "选择一个版本查看详情"),
                        subtitle: nil
                    )
                }
            }
        }
        .onAppear {
            resolveTargetInfoIfNeeded()
            loadInitial()
        }
        .onDisappear {
            detailUpdateTask?.cancel()
            detailUpdateTask = nil
            loadTask?.cancel()
            loadTask = nil
        }
        .sheet(item: $editingCommit) { commit in
            SvnEditLogMessageSheet(
                repoPath: validRepoPath,
                targetURL: effectiveRemoteURL.isEmpty ? nil : effectiveRemoteURL,
                commit: commit,
                remoteSession: remoteSession
            ) { newMsg in
                if let idx = commits.firstIndex(where: { $0.id == commit.id }) {
                    let lines = newMsg.components(separatedBy: .newlines)
                    commits[idx].subject = lines.first ?? ""
                    commits[idx].body = lines.dropFirst().joined(separator: "\n")
                    commitIndexByID[commit.id] = commits[idx]
                }
                editingCommit = nil
            } onCancel: {
                editingCommit = nil
            }
        }
    }

    private func pageSize() -> Int {
        max(20, AppContainer.shared.repositoryManager.currentConfigSnapshot().preferences.svnLogLimit)
    }

    private func scheduleDetailRefresh() {
        let targetID = targetSelectedCommitID
        detailUpdateTask?.cancel()
        guard targetID != displayedCommitID else {
            detailUpdateTask = nil
            return
        }
        detailUpdateTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 30_000_000)
            guard !Task.isCancelled else { return }
            displayedCommitID = targetID
            detailUpdateTask = nil
        }
    }

    private func resolveTargetInfoIfNeeded() {
        let target = effectiveLogTarget
        guard !target.isEmpty else { return }
        let remote = isRemoteContext
        let localRepo = validRepoPath
        let svn = activeSvnProvider
        let session = remoteSession
        Task {
            if let info = try? await AppContainer.shared.runSvnInteractive(
                repoPath: localRepo,
                targetURL: remote ? target : nil,
                remoteSession: session
            ) { env, auth in
                try await svn.info(
                    target: target,
                    workingDirectory: remote ? nil : localRepo,
                    environment: env,
                    auth: auth
                )
            } {
                if self.resolvedTargetURL.isEmpty {
                    self.resolvedTargetURL = info.url
                }
                if self.resolvedRepoRootURL.isEmpty {
                    self.resolvedRepoRootURL = info.repositoryRoot
                }
            }
        }
    }

    private func loadInitial() {
        let target = effectiveLogTarget
        guard !target.isEmpty else { return }
        loadTask?.cancel()
        isLoading = true
        let limit = pageSize()
        let revRange = revisionRange.trimmingCharacters(in: .whitespacesAndNewlines)
        let remote = isRemoteContext
        let localRepo = validRepoPath
        let svn = activeSvnProvider
        let session = remoteSession
        loadTask = Task {
            defer {
                if !Task.isCancelled { isLoading = false }
            }
            do {
                let res = try await AppContainer.shared.runSvnInteractive(
                    repoPath: localRepo,
                    targetURL: remote ? target : nil,
                    remoteSession: session
                ) { env, auth in
                    try await svn.svnLog(
                        target: target,
                        repoPath: remote ? nil : localRepo,
                        revisionRange: revRange.isEmpty ? nil : revRange,
                        limit: limit,
                        searchQuery: searchQuery.isEmpty ? nil : searchQuery,
                        stopOnCopy: stopOnCopy,
                        useMergeHistory: useMergeHistory,
                        environment: env,
                        auth: auth
                    )
                }
                guard !Task.isCancelled else { return }
                detailUpdateTask?.cancel()
                detailUpdateTask = nil
                let index = Dictionary(res.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                self.commits = res
                self.commitIndexByID = index
                self.canLoadMore = res.count >= limit
                let validSelected = self.selectedCommitIDs.filter { index[$0] != nil }
                if validSelected.isEmpty, let firstID = res.first?.id {
                    self.selectedCommitIDs = [firstID]
                } else {
                    self.selectedCommitIDs = validSelected
                }
                displayedCommitID = targetSelectedCommitID
            } catch {
                if !Task.isCancelled { AlertHelper.showError(error) }
            }
        }
    }

    private func loadNextPage() {
        guard let last = commits.last, let lastRev = Int(last.hash), lastRev > 1 else {
            canLoadMore = false
            return
        }
        let target = effectiveLogTarget
        guard !target.isEmpty else { return }
        loadTask?.cancel()
        isLoading = true
        let limit = pageSize()
        let range = "\(lastRev - 1):1"
        let remote = isRemoteContext
        let localRepo = validRepoPath
        let svn = activeSvnProvider
        let session = remoteSession
        loadTask = Task {
            defer {
                if !Task.isCancelled { isLoading = false }
            }
            do {
                let next = try await AppContainer.shared.runSvnInteractive(
                    repoPath: localRepo,
                    targetURL: remote ? target : nil,
                    remoteSession: session
                ) { env, auth in
                    try await svn.svnLog(
                        target: target,
                        repoPath: remote ? nil : localRepo,
                        revisionRange: range,
                        limit: limit,
                        searchQuery: searchQuery.isEmpty ? nil : searchQuery,
                        stopOnCopy: stopOnCopy,
                        useMergeHistory: useMergeHistory,
                        environment: env,
                        auth: auth
                    )
                }
                guard !Task.isCancelled else { return }
                let existingIDs = Set(commits.map(\.id))
                let appended = next.filter { !existingIDs.contains($0.id) }
                self.commits.append(contentsOf: appended)
                for item in appended {
                    self.commitIndexByID[item.id] = item
                }
                self.canLoadMore = next.count >= limit
            } catch {
                if !Task.isCancelled { AlertHelper.showError(error) }
            }
        }
    }

    private func updateToRevision(_ rev: String) {
        guard let localRepo = validRepoPath else { return }
        let svn = activeSvnProvider
        let session = remoteSession
        AppContainer.shared.windowCoordinator.runTaskWithProgress(
            title: L("Update to Revision r\(rev)", "更新至版本 r\(rev)"),
            repoPath: localRepo,
            remoteSession: session
        ) { onLine in
            try await AppContainer.shared.runSvnInteractive(repoPath: localRepo, remoteSession: session) { env, auth in
                try await svn.update(
                    repoPath: localRepo,
                    options: SvnUpdateOptions(revision: rev),
                    environment: env,
                    auth: auth,
                    onOutputLine: { line, _ in onLine(line) }
                )
            }
        }
    }

    private func revertRevisionChanges(_ revs: [String]) {
        guard let localRepo = validRepoPath, !revs.isEmpty else { return }
        let revLabel = revs.map { "r\($0)" }.joined(separator: ", ")
        guard AlertHelper.confirm(
            title: L("Revert Revision Changes", "撤销修订更改"),
            message: String(format: L("Reverse-merge changes from %@ into the working copy?", "确定要将 %@ 的更改反向合并回工作副本吗？"), revLabel)
        ) else { return }
        let svn = activeSvnProvider
        let session = remoteSession
        AppContainer.shared.windowCoordinator.runTaskWithProgress(
            title: L("Revert Changes from \(revLabel)", "撤销修订 \(revLabel)"),
            repoPath: localRepo,
            remoteSession: session
        ) { onLine in
            try await AppContainer.shared.runSvnInteractive(repoPath: localRepo, remoteSession: session) { env, auth in
                try await svn.revertRevisionChanges(
                    repoPath: localRepo,
                    revisions: revs,
                    environment: env,
                    auth: auth,
                    onOutputLine: { line, _ in onLine(line) }
                )
            }
        }
    }

    private func populateSvnLogContextMenu(_ menu: NSMenu, commit: VcsCommit, selectedCommits: [VcsCommit]) {
        let chosen = selectedCommits.isEmpty ? [commit] : selectedCommits
        var seenRevs = Set<String>()
        let sortedRevs = chosen
            .map(\.hash)
            .filter { seenRevs.insert($0).inserted }
            .sorted { (Int($0) ?? 0) < (Int($1) ?? 0) }
        let revRangeArg = sortedRevs.joined(separator: ",")
        let revLabel = sortedRevs.count == 1 ? "r\(sortedRevs[0])" : String(format: L("%d revisions", "%d 个修订"), sortedRevs.count)
        let sourceURL = effectiveRemoteURL
        let session = remoteSession

        if !sourceURL.isEmpty && session == nil {
            menu.addItem(ClosureMenuItem(title: String(format: L("Merge %@ to Another Path (No Checkout)…", "合并 %@ 到其他路径（免签出）…"), revLabel)) {
                AppContainer.shared.windowCoordinator.openSvnRemoteMerge(
                    repoPath: validRepoPath,
                    initialSourceURL: sourceURL,
                    initialTargetURL: "",
                    initialRevisionRange: revRangeArg,
                    initialReverseMerge: false,
                    lockTarget: false
                )
            })
            menu.addItem(ClosureMenuItem(title: String(format: L("Reverse-Merge (Undo) %@ on Remote…", "在线反向合并撤销 %@…"), revLabel)) {
                AppContainer.shared.windowCoordinator.openSvnRemoteMerge(
                    repoPath: validRepoPath,
                    initialSourceURL: sourceURL,
                    initialTargetURL: sourceURL,
                    initialRevisionRange: revRangeArg,
                    initialReverseMerge: true,
                    lockTarget: true
                )
            })
            menu.addItem(.separator())
        }

        if !isRemoteContext {
            menu.addItem(ClosureMenuItem(title: L("Update Working Copy to Revision %@", "更新工作副本至 r%@")
                .replacingOccurrences(of: "%@", with: commit.hash)) {
                updateToRevision(commit.hash)
            })
            menu.addItem(ClosureMenuItem(title: String(format: L("Revert Changes from %@ in Working Copy…", "在工作副本撤销 %@ 的更改…"), revLabel)) {
                revertRevisionChanges(sortedRevs)
            })
        }

        menu.addItem(ClosureMenuItem(title: L("Edit Log Message…", "编辑日志信息…")) {
            editingCommit = commit
        })
        menu.addItem(.separator())

        if !isRemoteContext && session == nil, let localRepo = validRepoPath {
            menu.addItem(ClosureMenuItem(title: L("Compare with Working Copy", "与工作副本对比")) {
                AppContainer.shared.windowCoordinator.openCompareRevisions(
                    repoPath: localRepo,
                    rev1: commit.hash,
                    rev2: "HEAD"
                )
            })
        }

        if sortedRevs.count == 2 {
            let older = sortedRevs[0]
            let newer = sortedRevs[1]
            menu.addItem(ClosureMenuItem(title: L("Compare r\(older) ↔ r\(newer)", "对比 r\(older) ↔ r\(newer)")) {
                if !sourceURL.isEmpty {
                    AppContainer.shared.windowCoordinator.openSvnCompareURLs(
                        repoPath: validRepoPath,
                        url1: sourceURL,
                        rev1: older,
                        url2: sourceURL,
                        rev2: newer,
                        remoteSession: session
                    )
                } else if session == nil, let localRepo = validRepoPath {
                    AppContainer.shared.windowCoordinator.openCompareRevisions(repoPath: localRepo, rev1: older, rev2: newer)
                }
            })
        }

        if let num = Int(commit.hash), num > 1 {
            menu.addItem(ClosureMenuItem(title: L("Compare with Previous Revision", "与前一修订对比")) {
                let prev = String(num - 1)
                if (isRemoteContext || session != nil), !sourceURL.isEmpty {
                    AppContainer.shared.windowCoordinator.openSvnCompareURLs(
                        repoPath: validRepoPath,
                        url1: sourceURL,
                        rev1: prev,
                        url2: sourceURL,
                        rev2: commit.hash,
                        remoteSession: session
                    )
                } else if session == nil, let localRepo = validRepoPath {
                    AppContainer.shared.windowCoordinator.openCompareRevisions(
                        repoPath: localRepo,
                        rev1: prev,
                        rev2: commit.hash
                    )
                }
            })
        }

        if session == nil {
            menu.addItem(ClosureMenuItem(title: L("Browse Repository at r\(commit.hash)", "在 r\(commit.hash) 浏览版本库")) {
                AppContainer.shared.windowCoordinator.openSvnRepoBrowser(
                    repoPath: validRepoPath,
                    initialURL: sourceURL,
                    revision: commit.hash,
                    forceNewWindow: true
                )
            })
        }
        menu.addItem(ClosureMenuItem(title: sortedRevs.count > 1 ? L("Copy Revision Numbers", "拷贝版本号") : L("Copy Revision Number", "拷贝版本号")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(revRangeArg, forType: .string)
        })
    }

    private func diffChangedPath(_ ch: VcsChangedPath, revision: String) {
        guard let revNum = Int(revision), revNum > 1 else { return }
        let localRepo = validRepoPath
        let targetHint = effectiveRemoteURL.isEmpty ? effectiveLogTarget : effectiveRemoteURL
        let cachedRoot = resolvedRepoRootURL
        let svn = activeSvnProvider
        let session = remoteSession
        Task {
            do {
                let rootURL: String
                if !cachedRoot.isEmpty {
                    rootURL = cachedRoot
                } else {
                    let info = try await AppContainer.shared.runSvnInteractive(
                        repoPath: localRepo,
                        targetURL: targetHint.isEmpty ? nil : targetHint,
                        remoteSession: session
                    ) { env, auth in
                        try await svn.info(
                            target: localRepo ?? targetHint,
                            workingDirectory: localRepo,
                            environment: env,
                            auth: auth
                        )
                    }
                    rootURL = info.repositoryRoot
                    await MainActor.run {
                        self.resolvedRepoRootURL = info.repositoryRoot
                    }
                }
                let fullURL = SvnURLHelper.appendRelativePath(ch.path, to: rootURL)
                AppContainer.shared.windowCoordinator.openDiffBetweenURLs(
                    repoPath: localRepo,
                    leftURL: fullURL,
                    leftRev: String(revNum - 1),
                    rightURL: fullURL,
                    rightRev: revision,
                    remoteSession: session
                )
            } catch {
                AlertHelper.showError(error)
            }
        }
    }
}

private struct SvnLogDetailSection: View, Equatable {
    let repoPath: String?
    let repoRootURL: String
    let commit: VcsCommit
    let remoteSession: RemoteSession?
    let onEditMessage: () -> Void
    let onDiffChangedPath: (VcsChangedPath) -> Void

    @State private var selectedPathID: String?

    static func == (lhs: SvnLogDetailSection, rhs: SvnLogDetailSection) -> Bool {
        lhs.repoPath == rhs.repoPath
            && lhs.repoRootURL == rhs.repoRootURL
            && lhs.commit == rhs.commit
            && lhs.remoteSession?.storageKey == rhs.remoteSession?.storageKey
    }

    var body: some View {
        VSplitView {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text(commit.shortHash)
                        .font(.caption.monospaced().weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.12))
                        .foregroundColor(.accentColor)
                        .cornerRadius(4)
                    Text(commit.author)
                        .font(.system(size: 12, weight: .semibold))
                    Text("·")
                        .foregroundColor(.secondary)
                    Text(SharedDateFormatters.abbreviatedDateTime.string(from: commit.date))
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Button(L("Edit Log Message…", "编辑日志信息…")) {
                        onEditMessage()
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.65))

                Divider()

                ScrollView {
                    Text(commit.body.isEmpty ? commit.subject : "\(commit.subject)\n\(commit.body)")
                        .font(.system(size: 12.5))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                }
                .background(Color(nsColor: .textBackgroundColor))
            }
            .frame(minHeight: 90)

            VStack(spacing: 0) {
                TableColumnHeaderBar(
                    columns: [
                        TableColumnSpec("", width: 24, alignment: .center),
                        TableColumnSpec(L("Path", "路径"))
                    ],
                    horizontalPadding: 12,
                    spacing: 8
                )

                List(commit.changedPaths, selection: $selectedPathID) { ch in
                    HStack(spacing: 8) {
                        VcsActionBadge(action: ch.action)
                            .frame(width: 24)
                        FileTypeIconView(path: ch.path)
                        Text(ch.path)
                            .font(.system(size: 12.5))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let cp = ch.copyFromPath, !cp.isEmpty {
                            Text("← \(cp)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .tag(ch.id)
                    .contentShape(Rectangle())
                    .onListRowDoubleClick {
                        onDiffChangedPath(ch)
                    }
                    .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 12))
                    .contextMenu {
                        Button(L("Diff against previous revision", "与前一版本对比")) {
                            onDiffChangedPath(ch)
                        }
                        Button(L("Blame at r\(commit.hash)", "在 r\(commit.hash) 追溯")) {
                            openBlameForChangedPath(ch)
                        }
                    }
                }
                .listStyle(.inset)
                .environment(\.defaultMinListRowHeight, 22)
            }
            .frame(minHeight: 120)
            .onChange(of: commit.id) { _ in
                selectedPathID = nil
            }
        }
    }

    private func openBlameForChangedPath(_ ch: VcsChangedPath) {
        let svn = remoteSession?.svnProvider ?? AppContainer.shared.svnProvider
        let session = remoteSession
        Task {
            var root = repoRootURL
            if root.isEmpty, let repoPath {
                root = (try? await svn.info(target: repoPath, workingDirectory: repoPath))?.repositoryRoot ?? ""
            }
            let target = !root.isEmpty
                ? SvnURLHelper.appendRelativePath(ch.path, to: root)
                : ch.path
            AppContainer.shared.windowCoordinator.openBlameResult(
                repoPath: repoPath ?? "",
                filePath: target,
                revision: commit.hash,
                ignoreWhitespace: false,
                hideAuthorAndDate: false,
                vcsType: .svn,
                remoteSession: session
            )
        }
    }
}

private struct SvnEditLogMessageSheet: View {
    let repoPath: String?
    let targetURL: String?
    let commit: VcsCommit
    let remoteSession: RemoteSession?
    let onSaved: (String) -> Void
    let onCancel: () -> Void

    @State private var text: String
    @State private var isSaving = false

    init(repoPath: String?, targetURL: String?, commit: VcsCommit, remoteSession: RemoteSession? = nil, onSaved: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
        self.repoPath = repoPath
        self.targetURL = targetURL
        self.commit = commit
        self.remoteSession = remoteSession
        self.onSaved = onSaved
        self.onCancel = onCancel
        let combined = commit.body.isEmpty ? commit.subject : "\(commit.subject)\n\(commit.body)"
        _text = State(initialValue: combined)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Edit Revision Log Message (r\(commit.hash))", "编辑修订日志信息 (r\(commit.hash))"))
                .font(.headline)
            Text(L(
                "Note: Server pre-revprop-change hook must allow editing svn:log.",
                "提示：需要 SVN 服务器端 pre-revprop-change 钩子允许修改 svn:log 属性。"
            ))
            .font(.caption)
            .foregroundColor(.secondary)

            TextEditor(text: $text)
                .font(.body)
                .frame(minHeight: 130)
                .border(Color.secondary.opacity(0.25))

            HStack {
                Spacer()
                Button(L("Cancel", "取消"), action: onCancel)
                    .keyboardShortcut(.escape, modifiers: [])
                Button(L("Save", "保存")) {
                    isSaving = true
                    let svn = remoteSession?.svnProvider ?? AppContainer.shared.svnProvider
                    let session = remoteSession
                    Task {
                        defer { isSaving = false }
                        do {
                            _ = try await AppContainer.shared.runSvnInteractive(repoPath: repoPath, targetURL: targetURL, remoteSession: session) { env, auth in
                                try await svn.editRevisionLog(
                                    repoPath: repoPath,
                                    targetURL: targetURL,
                                    revision: commit.hash,
                                    newMessage: text,
                                    environment: env,
                                    auth: auth
                                )
                            }
                            onSaved(text)
                        } catch {
                            AlertHelper.showError(error)
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isSaving)
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding()
        .frame(width: 480, height: 280)
    }
}
