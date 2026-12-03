import Cocoa
import SwiftUI
import RepoShellShared
import RepoShellVcs
import RepoShellServices

struct SvnRemoteMergeWindowView: View {
    let windowKey: String
    let repoPath: String?
    let initialSourceURL: String
    let initialTargetURL: String
    let initialRevisionRange: String
    let initialReverseMerge: Bool
    let lockTarget: Bool
    var onCommitted: (() -> Void)? = nil

    enum Phase {
        case select
        case running
        case review
    }

    enum CommitMergeStatus: Equatable {
        case eligible
        case merged
        case inTargetHistory
        case foreignSelectable
        case reverseSelectable

        var canSelect: Bool {
            switch self {
            case .eligible, .foreignSelectable, .reverseSelectable:
                return true
            case .merged, .inTargetHistory:
                return false
            }
        }

        var badgeTitle: String {
            switch self {
            case .eligible: return L("Eligible", "可合并")
            case .merged: return L("Merged", "已合并")
            case .inTargetHistory: return L("In History", "已有历史")
            case .foreignSelectable: return L("Cross-Repo", "跨仓库")
            case .reverseSelectable: return L("Undo", "反向撤销")
            }
        }

        var badgeColor: Color {
            switch self {
            case .eligible: return .accentColor
            case .merged: return .green
            case .inTargetHistory: return .secondary
            case .foreignSelectable: return .orange
            case .reverseSelectable: return .purple
            }
        }

        var tooltip: String {
            switch self {
            case .eligible:
                return L("Not yet merged into Target; check to include in merge.", "尚未合并到目标路径，可勾选合并。")
            case .merged:
                return L("Already merged into Target (cannot be checked).", "已合并到目标路径，不可重复勾选。")
            case .inTargetHistory:
                return L("Common ancestor or already in Target history (cannot be checked).", "公共祖先或已在目标历史中，不可勾选。")
            case .foreignSelectable:
                return L("From a different SVN repository (no merge tracking); check revisions manually.", "来自不同 SVN 仓库（无 mergeinfo 跟踪），可手动勾选。")
            case .reverseSelectable:
                return L("Reverse-merge (undo) mode: check revisions to undo on Target.", "反向撤销模式：可勾选要从目标路径撤销的版本。")
            }
        }
    }

    // Core routing & phase
    @State private var phase: Phase = .select
    @State private var targetURL: String
    @State private var sourceURL: String
    @State private var sourceURLInput: String

    // Embedded left Repo-browser state
    @State private var showRepoBrowser: Bool = true
    @State private var targetRepoRootURL: String = ""
    @State private var targetNodeKind: String = "dir"
    @State private var browserRootURL: String = ""
    @State private var browserRootInput: String = ""
    @State private var expandedTreeURLs: Set<String> = []
    @State private var treeCache: [String: [VcsTreeEntry]] = [:]
    @State private var loadingTreeURLs: Set<String> = []
    @State private var isInitializingTree: Bool = false
    @State private var showTargetPickerSheet: Bool = false

    // Shortcuts
    @State private var recentURLs: [String] = []
    @State private var localRepoURLs: [(name: String, url: String)] = []
    @State private var recentMessages: [String] = []

    // Right pane Log + Mergeinfo checklist state
    @State private var commits: [VcsCommit] = []
    @State private var mergeinfoSummary: SvnMergeinfoSummary?
    @State private var mergeinfoError: String?
    @State private var logError: String?
    @State private var isLoadingLog: Bool = false
    @State private var isLoadingMore: Bool = false
    @State private var canLoadMore: Bool = false
    @State private var searchText: String = ""
    @State private var onlyShowEligible: Bool = false
    @State private var stopOnCopy: Bool = true
    @State private var selectedRevisions: Set<String> = []
    @State private var inspectedCommitID: String?
    @State private var lastToggledRevision: String?
    @State private var appliedInitialSelection: Bool = false

    // Merge options
    @State private var reverseMerge: Bool
    @State private var recordOnly: Bool = false
    @State private var ignoreAncestry: Bool = false
    @State private var ignoreWhitespace: Bool = false
    @State private var force: Bool = false
    @State private var accept: SvnConflictAccept = .postpone
    @State private var useFullDepth: Bool = false
    @State private var showOptionsPopover: Bool = false

    // Preview / Dry-Run sheets
    @State private var isPreviewing: Bool = false
    @State private var previewAnalysis: SvnRemoteMergeAnalysis?
    @State private var showAnalysisSheet: Bool = false
    @State private var dryRunOutput: String?
    @State private var showDryRunSheet: Bool = false

    // Running & Review phase state
    @State private var progressLines: [String] = []
    @State private var activeTask: Task<Void, Never>?
    @State private var treeInitTask: Task<Void, Never>?
    @State private var logLoadTask: Task<Void, Never>?
    @State private var activeSession: SvnRemoteMergeSession?
    @State private var commitMessage: String = ""
    @State private var isResolvingOrCommitting: Bool = false
    @State private var outOfDateErrorText: String?
    @State private var hasCommitted: Bool = false

    private let pageSize = 120

    init(
        windowKey: String,
        repoPath: String? = nil,
        initialSourceURL: String = "",
        initialTargetURL: String = "",
        initialRevisionRange: String = "",
        initialReverseMerge: Bool = false,
        lockTarget: Bool = true,
        onCommitted: (() -> Void)? = nil
    ) {
        self.windowKey = windowKey
        self.repoPath = repoPath
        self.initialSourceURL = SvnURLHelper.trimTrailingSlash(initialSourceURL)
        self.initialTargetURL = SvnURLHelper.trimTrailingSlash(initialTargetURL)
        self.initialRevisionRange = initialRevisionRange
        self.initialReverseMerge = initialReverseMerge
        self.lockTarget = lockTarget
        self.onCommitted = onCommitted
        let cleanSrc = SvnURLHelper.trimTrailingSlash(initialSourceURL)
        _targetURL = State(initialValue: SvnURLHelper.trimTrailingSlash(initialTargetURL))
        _sourceURL = State(initialValue: cleanSrc)
        _sourceURLInput = State(initialValue: cleanSrc)
        _reverseMerge = State(initialValue: initialReverseMerge)
    }

    private var validRepoPath: String? {
        guard let repoPath else { return nil }
        let trimmed = repoPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !SvnURLHelper.isRemoteURL(trimmed) else { return nil }
        return trimmed
    }

    private var cleanTargetURL: String {
        SvnURLHelper.trimTrailingSlash(targetURL)
    }

    private var cleanSourceURL: String {
        SvnURLHelper.trimTrailingSlash(sourceURL)
    }

    private var isSameSourceAndTarget: Bool {
        !cleanSourceURL.isEmpty && !cleanTargetURL.isEmpty && cleanSourceURL == cleanTargetURL
    }

    private var sortedSelectedRevisions: [String] {
        selectedRevisions.sorted { (Int($0) ?? 0) < (Int($1) ?? 0) }
    }

    private var canProceedWithMerge: Bool {
        !selectedRevisions.isEmpty
            && !cleanSourceURL.isEmpty
            && !cleanTargetURL.isEmpty
            && (!isSameSourceAndTarget || reverseMerge)
    }

    var body: some View {
        VStack(spacing: 0) {
            switch phase {
            case .select:
                selectPhaseView
            case .running:
                runningPhaseView
            case .review:
                reviewPhaseView
            }
        }
        .onAppear(perform: initializeOnAppear)
        .onDisappear {
            treeInitTask?.cancel()
            treeInitTask = nil
            logLoadTask?.cancel()
            logLoadTask = nil
            activeTask?.cancel()
            activeTask = nil
            if !hasCommitted, let session = activeSession {
                AppContainer.shared.svnRemoteMergeService.discardSession(session)
                activeSession = nil
            }
        }
        .sheet(isPresented: $showDryRunSheet) {
            dryRunPreviewSheet
        }
        .sheet(isPresented: $showAnalysisSheet) {
            analysisPreviewSheet
        }
        .sheet(isPresented: $showTargetPickerSheet) {
            SvnTargetPickerSheet(
                repoPath: validRepoPath,
                initialURL: cleanTargetURL.isEmpty ? (browserRootURL.isEmpty ? cleanSourceURL : browserRootURL) : cleanTargetURL,
                localRepoURLs: localRepoURLs,
                recentURLs: recentURLs
            ) { pickedURL in
                targetURL = SvnURLHelper.trimTrailingSlash(pickedURL)
                showTargetPickerSheet = false
                initializeTargetAndTree()
                if !cleanSourceURL.isEmpty {
                    loadSourceLogAndMergeinfo(reset: true)
                }
            } onCancel: {
                showTargetPickerSheet = false
            }
        }
    }

    // MARK: - Phase 1: Target Locked + Source Repo-browser + Log Checklist

    private var selectPhaseView: some View {
        VStack(spacing: 0) {
            targetHeaderBar
            Divider()

            HSplitView {
                if showRepoBrowser {
                    leftRepoBrowserPane
                        .frame(minWidth: 245, idealWidth: 300, maxWidth: 440)
                }

                rightLogChecklistPane
                    .frame(minWidth: 540, maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()
            bottomActionFooter
        }
    }

    private var targetHeaderBar: some View {
        HStack(spacing: 8) {
            Button {
                showRepoBrowser.toggle()
            } label: {
                Image(systemName: "sidebar.left")
                    .foregroundColor(showRepoBrowser ? .accentColor : .secondary)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(L("Show / Hide Source Repo-browser", "显示 / 隐藏左侧来源浏览器"))

            Image(systemName: "arrow.down.to.line.circle.fill")
                .font(.system(size: 14))
                .foregroundColor(.accentColor)

            Text(L("Target Directory:", "合并目标路径："))
                .font(.system(size: 12.5, weight: .semibold))
                .fixedSize()

            if lockTarget {
                Text(cleanTargetURL)
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .textBackgroundColor).opacity(0.65))
                    .cornerRadius(5)
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(Color(nsColor: .separatorColor).opacity(0.8), lineWidth: 1)
                    )

                badgePill(L("Target Locked", "已锁定目标"), color: .orange)

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(cleanTargetURL, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help(L("Copy Target URL", "拷贝目标 URL"))
            } else {
                TextField(
                    "",
                    text: $targetURL,
                    prompt: Text("https://svn.example.com/repo/branches/target")
                )
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .onSubmit {
                    initializeTargetAndTree()
                    if !cleanSourceURL.isEmpty {
                        loadSourceLogAndMergeinfo(reset: true)
                    }
                }

                Button(L("Browse…", "浏览…")) {
                    showTargetPickerSheet = true
                }
                .controlSize(.small)

                urlQuickMenu(
                    includeTargetRoot: false,
                    onPick: { picked in
                        targetURL = picked
                        initializeTargetAndTree()
                        if !cleanSourceURL.isEmpty {
                            loadSourceLogAndMergeinfo(reset: true)
                        }
                    }
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.75))
    }

    // MARK: - Left Pane: Embedded Repo-browser Source Picker

    private var leftRepoBrowserPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "folder.badge.gearshape")
                    .font(.caption)
                    .foregroundColor(.accentColor)
                Text(L("Select Merge Source", "选择合并来源目录"))
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                if isInitializingTree {
                    ProgressView().controlSize(.mini)
                } else {
                    Button {
                        refreshBrowserTree()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .help(L("Refresh Repo-browser Tree", "刷新目录树"))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))

            Divider()

            // Repository / Root switcher (supports cross-repo browsing)
            HStack(spacing: 4) {
                TextField(
                    "",
                    text: $browserRootInput,
                    prompt: Text(L("Repository root or folder URL…", "仓库根路径或目录 URL…"))
                )
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .font(.system(size: 11.5))
                .onSubmit {
                    switchBrowserRoot(browserRootInput)
                }

                Button(L("Go", "转到")) {
                    switchBrowserRoot(browserRootInput)
                }
                .controlSize(.small)

                urlQuickMenu(
                    includeTargetRoot: true,
                    onPick: { picked in
                        switchBrowserRoot(picked)
                    }
                )
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)

            Divider()

            ScrollView {
                let root = SvnURLHelper.trimTrailingSlash(browserRootURL)
                if root.isEmpty {
                    VStack(spacing: 8) {
                        if isInitializingTree {
                            ProgressView().controlSize(.small)
                            Text(L("Loading repository structure…", "正在加载版本库目录结构…"))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        } else {
                            Text(L("Enter a repository URL above or set Target first.", "请在上方输入仓库地址或先设置目标路径。"))
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(20)
                } else {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        SvnMergeSourceTreeRow(
                            nodeURL: root,
                            name: SvnURLHelper.displayName(of: root),
                            depth: 0,
                            isDirectory: true,
                            selectedSourceURL: cleanSourceURL,
                            targetURL: cleanTargetURL,
                            expandedURLs: expandedTreeURLs,
                            treeCache: treeCache,
                            loadingURLs: loadingTreeURLs,
                            onSelect: { url in
                                selectSourceFromTree(url)
                            },
                            onToggleExpand: { url in
                                toggleExpandTreeNode(url)
                            }
                        )
                    }
                    .padding(6)
                }
            }
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.28))

            Divider()

            HStack(spacing: 6) {
                Image(systemName: "info.circle")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Text(L("Click a folder to load its SVN Log; switch URL above for another repo.", "点击目录加载 SVN 日志；修改上方地址可跨仓库选源。"))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.4))
        }
    }

    // MARK: - Right Pane: Source URL + SVN Log Checklist + Inspected Detail

    private var rightLogChecklistPane: some View {
        VStack(spacing: 0) {
            // Source URL input & Load bar
            HStack(spacing: 6) {
                Text(L("Source:", "合并来源："))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.secondary)
                    .fixedSize()

                TextField(
                    "",
                    text: $sourceURLInput,
                    prompt: Text(L("Click a directory on the left or enter Source URL…", "请在左侧点击来源目录，或输入来源 URL…"))
                )
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .onSubmit {
                    applyManualSourceURL()
                }

                Button(L("Load Log", "加载日志")) {
                    applyManualSourceURL()
                }
                .controlSize(.small)
                .disabled(sourceURLInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                urlQuickMenu(
                    includeTargetRoot: false,
                    onPick: { picked in
                        selectSourceFromTree(picked)
                    }
                )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)

            Divider()

            // Filter & Selection Toolbar
            HStack(spacing: 8) {
                SearchInputField(
                    placeholder: L("Filter rev, author, message, path…", "筛选版本号、作者、说明、路径…"),
                    text: $searchText,
                    width: 220
                )

                Toggle(L("Only eligible", "仅可合并"), isOn: $onlyShowEligible)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)

                Toggle(L("Stop on copy", "分支起点停止"), isOn: $stopOnCopy)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .onChange(of: stopOnCopy) { _ in
                        if !cleanSourceURL.isEmpty {
                            loadSourceLogAndMergeinfo(reset: true)
                        }
                    }

                Spacer()

                Button(L("Select All Eligible", "全选可合并")) {
                    for commit in visibleCommits where mergeStatus(for: commit).canSelect {
                        selectedRevisions.insert(commit.hash)
                    }
                }
                .controlSize(.small)
                .disabled(visibleCommits.allSatisfy { !mergeStatus(for: $0).canSelect })

                Button(L("Clear", "清空勾选")) {
                    selectedRevisions.removeAll()
                }
                .controlSize(.small)
                .disabled(selectedRevisions.isEmpty)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.35))

            Divider()

            // Status / Foreign / Undo banner
            if !cleanSourceURL.isEmpty && (!isSameSourceAndTarget || reverseMerge) {
                mergeinfoStatusStrip
                Divider()
            }

            // Main Log Checklist & Detail
            if cleanSourceURL.isEmpty {
                EmptyStateBox(
                    systemImage: "arrow.left.circle",
                    title: L("Select a Merge Source", "请选择合并来源"),
                    subtitle: L(
                        "Browse the repository tree on the left and click the branch or folder you want to merge from into Target.",
                        "请在左侧版本库浏览器中点击需要合入目标目录的来源分支或文件夹，系统将自动列出可勾选的 SVN 提交记录。"
                    )
                )
            } else if isSameSourceAndTarget && !reverseMerge {
                EmptyStateBox(
                    systemImage: "arrow.triangle.2.circlepath",
                    title: L("Source and Target Are Identical", "合并来源与目标路径相同"),
                    subtitle: L(
                        "Select a different branch or directory on the left to merge from, or enable Reverse Merge in Options to undo revisions on this path.",
                        "请在左侧选择另一个来源目录；若要撤销当前路径自身的历史提交，请在下方「合并选项」中启用「反向撤销合并」。"
                    )
                )
            } else if isLoadingLog && commits.isEmpty {
                VStack(spacing: 10) {
                    ProgressView()
                    Text(L("Loading SVN log & checking merged history…", "正在加载 SVN 日志并检测合并状态…"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let err = logError, commits.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title2)
                        .foregroundColor(.orange)
                    Text(L("Failed to Load Source Log", "加载来源日志失败"))
                        .font(.headline)
                    Text(err)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    Button(L("Retry", "重试")) {
                        loadSourceLogAndMergeinfo(reset: true)
                    }
                    .controlSize(.small)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VSplitView {
                    // Top: Revision Checklist Table
                    VStack(spacing: 0) {
                        TableColumnHeaderBar(
                            columns: [
                                TableColumnSpec("✓", width: 26, alignment: .center),
                                TableColumnSpec(L("Rev", "版本"), width: 70),
                                TableColumnSpec(L("Status", "状态"), width: 84, alignment: .center),
                                TableColumnSpec(L("Author", "作者"), width: 88),
                                TableColumnSpec(L("Date", "日期"), width: 122),
                                TableColumnSpec(L("Message", "提交说明"))
                            ],
                            horizontalPadding: 10,
                            spacing: 6
                        )

                        if visibleCommits.isEmpty {
                            EmptyStateBox(
                                systemImage: "line.3.horizontal.decrease.circle",
                                title: L("No Matching Revisions", "暂无符合条件的记录"),
                                subtitle: onlyShowEligible
                                    ? L("All loaded revisions are already merged or filtered out.", "当前加载的记录均已合并，或被筛选条件过滤。")
                                    : L("Adjust your search filter or load more history.", "可尝试清空筛选关键词或加载更多历史版本。")
                            )
                        } else {
                            List(selection: $inspectedCommitID) {
                                ForEach(visibleCommits) { commit in
                                    let status = mergeStatus(for: commit)
                                    let isChecked = selectedRevisions.contains(commit.hash)
                                    commitChecklistRow(commit: commit, status: status, isChecked: isChecked)
                                        .tag(commit.id)
                                        .listRowInsets(EdgeInsets(top: 2, leading: 10, bottom: 2, trailing: 10))
                                        .contentShape(Rectangle())
                                        .onTapGesture {
                                            inspectedCommitID = commit.id
                                        }
                                        .onListRowDoubleClick {
                                            inspectedCommitID = commit.id
                                            if status.canSelect {
                                                toggleRevision(commit.hash)
                                            }
                                        }
                                }

                                if canLoadMore {
                                    HStack {
                                        Spacer()
                                        if isLoadingMore {
                                            ProgressView().controlSize(.small)
                                        } else {
                                            Button(L("Load More Revisions…", "加载更多历史版本…")) {
                                                loadMoreRevisions()
                                            }
                                            .controlSize(.small)
                                        }
                                        Spacer()
                                    }
                                    .padding(.vertical, 6)
                                }
                            }
                            .listStyle(.inset)
                            .environment(\.defaultMinListRowHeight, 24)
                        }
                    }
                    .frame(minHeight: 220)

                    // Bottom: Inspected Commit Message & Changed Files
                    inspectedCommitDetailPane
                        .frame(minHeight: 130, idealHeight: 165)
                }
            }
        }
    }

    private var mergeinfoStatusStrip: some View {
        let stats = commitStatusCounts
        return HStack(spacing: 8) {
            if reverseMerge {
                badgePill(L("Reverse-Merge (Undo) Mode", "反向撤销模式"), color: .purple)
            } else if mergeinfoSummary?.isForeignRepository == true {
                badgePill(L("Cross-Repository (Different UUID)", "跨仓库（不同 UUID，无 mergeinfo）"), color: .orange)
            } else if ignoreAncestry {
                badgePill(L("Ignore Ancestry Enabled", "已启用忽略祖先关联"), color: .orange)
            }

            if !reverseMerge && mergeinfoSummary?.isForeignRepository != true {
                badgePill(String(format: L("Eligible: %d", "可合并 %d"), stats.eligible), color: .accentColor)
                badgePill(String(format: L("Merged: %d", "已合并 %d"), stats.merged), color: .green)
            }

            badgePill(
                String(format: L("Selected: %d", "已勾选 %d"), selectedRevisions.count),
                color: selectedRevisions.isEmpty ? .secondary : .accentColor
            )

            if let warn = mergeinfoError {
                Text(warn)
                    .font(.caption2)
                    .foregroundColor(.orange)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer()

            if isLoadingLog {
                ProgressView().controlSize(.mini)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func commitChecklistRow(
        commit: VcsCommit,
        status: CommitMergeStatus,
        isChecked: Bool
    ) -> some View {
        HStack(spacing: 6) {
            Group {
                if status.canSelect {
                    Button {
                        inspectedCommitID = commit.id
                        toggleRevision(commit.hash)
                    } label: {
                        Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                            .font(.system(size: 13.5))
                            .foregroundColor(isChecked ? .accentColor : .secondary)
                    }
                    .buttonStyle(.plain)
                    .help(status.tooltip)
                } else {
                    Image(systemName: status == .merged ? "checkmark.circle.fill" : "minus.square")
                        .font(.system(size: 12.5))
                        .foregroundColor(status == .merged ? .green.opacity(0.65) : .secondary.opacity(0.45))
                        .help(status.tooltip)
                }
            }
            .frame(width: 26, alignment: .center)

            Text(commit.shortHash)
                .font(.system(size: 12, design: .monospaced).weight(.medium))
                .frame(width: 70, alignment: .leading)
                .opacity(status.canSelect ? 1.0 : 0.55)

            badgePill(status.badgeTitle, color: status.badgeColor)
                .frame(width: 84, alignment: .center)
                .opacity(status.canSelect ? 1.0 : 0.72)

            Text(commit.author)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: 88, alignment: .leading)
                .foregroundColor(.secondary)
                .opacity(status.canSelect ? 1.0 : 0.65)

            Text(SharedDateFormatters.abbreviatedDateTime.string(from: commit.date))
                .font(.system(size: 11.5).monospacedDigit())
                .lineLimit(1)
                .frame(width: 122, alignment: .leading)
                .foregroundColor(.secondary)
                .opacity(status.canSelect ? 1.0 : 0.65)

            Text(commit.subject)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .opacity(status.canSelect ? 1.0 : 0.55)
        }
    }

    private var inspectedCommitDetailPane: some View {
        VStack(spacing: 0) {
            if let commit = inspectedCommit {
                let status = mergeStatus(for: commit)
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
                    badgePill(status.badgeTitle, color: status.badgeColor)
                    Spacer()
                    if status.canSelect {
                        let checked = selectedRevisions.contains(commit.hash)
                        Button(checked ? L("Uncheck Revision", "取消勾选") : L("Check for Merge", "勾选合并")) {
                            toggleRevision(commit.hash)
                        }
                        .controlSize(.mini)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))

                Divider()

                HSplitView {
                    ScrollView {
                        Text(commit.body.isEmpty ? commit.subject : "\(commit.subject)\n\(commit.body)")
                            .font(.system(size: 12))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .background(Color(nsColor: .textBackgroundColor))
                    .frame(minWidth: 200, idealWidth: 270)

                    VStack(spacing: 0) {
                        TableColumnHeaderBar(
                            columns: [
                                TableColumnSpec("", width: 22, alignment: .center),
                                TableColumnSpec(L("Changed Path (double-click to diff)", "变更路径（双击对比）"))
                            ],
                            horizontalPadding: 8,
                            spacing: 6
                        )
                        List(commit.changedPaths) { ch in
                            HStack(spacing: 6) {
                                VcsActionBadge(action: ch.action)
                                    .frame(width: 22)
                                FileTypeIconView(path: ch.path)
                                Text(ch.path)
                                    .font(.system(size: 11.5))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .listRowInsets(EdgeInsets(top: 1.5, leading: 8, bottom: 1.5, trailing: 8))
                            .contentShape(Rectangle())
                            .onListRowDoubleClick {
                                openDiffForChangedPath(ch, in: commit)
                            }
                        }
                        .listStyle(.inset)
                        .environment(\.defaultMinListRowHeight, 20)
                    }
                    .frame(minWidth: 240)
                }
            } else {
                Text(L("Click any commit row above to inspect its full log message and changed files.", "点击上方任意提交记录，可查看完整提交备注与变更文件列表。"))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    // MARK: - Footer Bar & Options Popover

    private var bottomActionFooter: some View {
        HStack(spacing: 8) {
            Button {
                showOptionsPopover.toggle()
            } label: {
                Label(L("Options…", "合并选项…"), systemImage: "slider.horizontal.3")
            }
            .popover(isPresented: $showOptionsPopover, arrowEdge: .top) {
                mergeOptionsPopover
            }

            Button {
                runPreFlightAnalysis()
            } label: {
                if isPreviewing {
                    ProgressView().controlSize(.mini)
                } else {
                    Text(L("Preview Files…", "预检影响文件…"))
                }
            }
            .disabled(!canProceedWithMerge || isPreviewing)

            Button(L("Dry Run…", "模拟测试…")) {
                runDryRun()
            }
            .disabled(!canProceedWithMerge || isPreviewing)

            if !selectedRevisions.isEmpty {
                Text(selectedRevisionsSummaryText)
                    .font(.caption.monospaced())
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer()

            Button(L("Cancel", "取消")) {
                AppContainer.shared.windowCoordinator.closeWindow(key: windowKey)
            }
            .keyboardShortcut(.escape, modifiers: [])

            Button(String(format: L("Merge Selected (%d) & Review…", "合并所选 %d 项并确认提交…"), selectedRevisions.count)) {
                startMergePreparation()
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canProceedWithMerge)
            .keyboardShortcut(.return, modifiers: .command)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var mergeOptionsPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("Remote Merge Options", "远端合并高级选项"))
                .font(.headline)

            VStack(alignment: .leading, spacing: 4) {
                Text(L("Checkout Strategy:", "签出策略："))
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
                Picker("", selection: $useFullDepth) {
                    Text(L("Smart Sparse (fast, downloads only affected files)", "智能稀疏签出（仅拉取受影响文件，大仓库推荐）")).tag(false)
                    Text(L("Full Branch Depth (checkout entire target)", "完整签出目标分支全部内容")).tag(true)
                }
                .labelsHidden()
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(L("On Conflict:", "遇到冲突时："))
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
                Picker("", selection: $accept) {
                    Text(L("Postpone (resolve in Review UI)", "推迟处理（在确认页逐项解决冲突）")).tag(SvnConflictAccept.postpone)
                    Text(L("Theirs Full (source wins)", "全部采用来源方 (theirs-full)")).tag(SvnConflictAccept.theirsFull)
                    Text(L("Mine Full (target wins)", "全部保留目标方 (mine-full)")).tag(SvnConflictAccept.mineFull)
                    Text(L("Theirs Conflict", "冲突块采用来源方")).tag(SvnConflictAccept.theirsConflict)
                    Text(L("Mine Conflict", "冲突块保留目标方")).tag(SvnConflictAccept.mineConflict)
                }
                .labelsHidden()
            }

            Divider()

            Toggle(L("Reverse merge (undo checked revisions)", "反向合并（撤销已选修订）"), isOn: $reverseMerge)
                .onChange(of: reverseMerge) { isRev in
                    pruneUnselectableRevisions()
                    if !isRev && mergeinfoSummary == nil && !cleanSourceURL.isEmpty && !cleanTargetURL.isEmpty && !isSameSourceAndTarget {
                        loadSourceLogAndMergeinfo(reset: true)
                    }
                }
            Toggle(L("Record only (--record-only)", "仅记录合并历史 (--record-only)"), isOn: $recordOnly)
            Toggle(L("Ignore ancestry (--ignore-ancestry)", "忽略祖先关联 (--ignore-ancestry)"), isOn: $ignoreAncestry)
                .onChange(of: ignoreAncestry) { _ in
                    pruneUnselectableRevisions()
                }
            Toggle(L("Ignore whitespace (-x -w)", "忽略空白差异 (-x -w)"), isOn: $ignoreWhitespace)
            Toggle(L("Force (--force)", "强制合并 (--force)"), isOn: $force)
        }
        .padding(14)
        .frame(width: 390)
    }

    // MARK: - Phase 2: Running

    private var runningPhaseView: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(L("Preparing sparse working copy & running SVN merge…", "正在创建临时稀疏工作副本并执行 SVN 合并…"))
                    .font(.headline)
                Spacer()
            }

            Text("\(cleanSourceURL) → \(cleanTargetURL)")
                .font(.caption.monospaced())
                .foregroundColor(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(progressLines.enumerated()), id: \.offset) { idx, line in
                            Text(line)
                                .font(.system(size: 11.5, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(idx)
                        }
                    }
                    .padding(8)
                }
                .background(Color(nsColor: .textBackgroundColor))
                .border(Color(nsColor: .separatorColor), width: 1)
                .onChange(of: progressLines.count) { count in
                    if count > 0 {
                        proxy.scrollTo(count - 1, anchor: .bottom)
                    }
                }
            }

            HStack {
                Spacer()
                Button(L("Cancel", "取消")) {
                    activeTask?.cancel()
                    activeTask = nil
                    phase = .select
                }
            }
        }
        .padding()
    }

    // MARK: - Phase 3: Review & Commit

    private var reviewPhaseView: some View {
        VStack(spacing: 0) {
            if let session = activeSession {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.triangle.merge")
                            .foregroundColor(.accentColor)
                        Text("\(SvnURLHelper.displayName(of: session.sourceURL)) → \(session.targetURL)")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Spacer()
                        Text(session.strategyDescription)
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.14))
                            .cornerRadius(4)
                    }

                    HStack(spacing: 8) {
                        if session.isForeignRepository {
                            badgePill(L("Cross-Repository Merge", "跨仓库合并"), color: .purple)
                        }
                        if session.mergeinfoNormalized {
                            badgePill(L("svn:mergeinfo Normalized", "已自动清理子路径 mergeinfo"), color: .green)
                        }
                        if !session.conflictedItems.isEmpty {
                            badgePill(
                                String(format: L("%d Conflict(s) Must Be Resolved", "%d 个冲突待解决"), session.conflictedItems.count),
                                color: .red
                            )
                        }
                        if !session.skippedPaths.isEmpty {
                            badgePill(
                                String(format: L("%d Path(s) Skipped", "%d 个路径被跳过"), session.skippedPaths.count),
                                color: .orange
                            )
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color(nsColor: .windowBackgroundColor))

                Divider()

                if let ood = outOfDateErrorText {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                        Text(L("Target branch changed on server (out of date): ", "远端目标分支已被他人更新：") + ood)
                            .font(.caption)
                            .lineLimit(2)
                        Spacer()
                        Button(L("Update & Re-check", "更新并重新校验")) {
                            updateOutOfDateSession()
                        }
                        .controlSize(.small)
                        .disabled(isResolvingOrCommitting)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.12))
                    Divider()
                }

                if session.statusItems.isEmpty {
                    EmptyStateBox(
                        systemImage: "checkmark.circle",
                        title: L("No Changes to Commit", "没有可提交的合并变更"),
                        subtitle: L(
                            "The selected revisions produced no changes (they may already be merged into the target).",
                            "所选修订没有产生任何差异（可能已合并到目标路径）。"
                        )
                    )
                } else {
                    VSplitView {
                        VStack(spacing: 0) {
                            if !session.conflictedItems.isEmpty {
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Text(L("Conflicts (resolve before committing):", "冲突文件（解决后才能提交）："))
                                            .font(.caption.weight(.semibold))
                                            .foregroundColor(.red)
                                        Spacer()
                                        Button(L("Refresh", "刷新")) { refreshSession() }
                                            .controlSize(.mini)
                                    }
                                    ForEach(session.conflictedItems) { conflict in
                                        HStack(spacing: 8) {
                                            StatusBadgeLabel(status: conflict.item.status)
                                            Text(displayRelativePath(conflict.item.relativePath))
                                                .font(.system(size: 12, design: .monospaced))
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            Spacer()
                                            Button(L("Merge Tool…", "合并工具…")) {
                                                openExternalMergeTool(for: conflict.item.absolutePath, in: session)
                                            }
                                            Button(L("Use Source (Theirs)", "用源分支")) {
                                                resolveSingleConflict(conflict, accept: .theirsFull)
                                            }
                                            Button(L("Keep Target (Mine)", "留目标分支")) {
                                                resolveSingleConflict(conflict, accept: .mineFull)
                                            }
                                            Button(L("Mark Resolved", "标记已解决")) {
                                                resolveSingleConflict(conflict, accept: .working)
                                            }
                                        }
                                        .controlSize(.small)
                                    }
                                }
                                .padding(10)
                                .background(Color.red.opacity(0.06))
                                Divider()
                            }

                            TableColumnHeaderBar(
                                columns: [
                                    TableColumnSpec(L("Status", "状态"), width: 88),
                                    TableColumnSpec(L("Path (double-click to diff)", "变更路径（双击对比）")),
                                    TableColumnSpec(L("Props", "属性"), width: 72, alignment: .trailing)
                                ],
                                horizontalPadding: 12,
                                spacing: 8
                            )

                            List(session.statusItems) { entry in
                                HStack(spacing: 8) {
                                    StatusBadgeLabel(status: entry.item.status)
                                        .frame(width: 88, alignment: .leading)
                                    FileTypeIconView(path: entry.item.relativePath, isDirectory: entry.item.isDirectory)
                                    Text(displayRelativePath(entry.item.relativePath))
                                        .font(.system(size: 12.5))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Text(entry.propsStatus == "modified" ? L("modified", "已改属性") : "")
                                        .font(.caption)
                                        .foregroundColor(.blue)
                                        .frame(width: 72, alignment: .trailing)
                                }
                                .contentShape(Rectangle())
                                .onListRowDoubleClick {
                                    if !entry.item.isDirectory {
                                        if entry.item.status == .added {
                                            NSWorkspace.shared.open(URL(fileURLWithPath: entry.item.absolutePath))
                                        } else if entry.item.status != .untracked && entry.item.status != .deleted {
                                            AppContainer.shared.windowCoordinator.openDiffWithRevision(
                                                repoPath: session.tempWorkingCopyPath,
                                                filePath: entry.item.absolutePath,
                                                revision: "BASE",
                                                rightTitle: L("Merged Result", "合并结果"),
                                                vcsType: .svn
                                            )
                                        }
                                    }
                                }
                            }
                            .listStyle(.inset)
                            .environment(\.defaultMinListRowHeight, 22)
                        }
                        .frame(minHeight: 200)

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(L("Commit Message:", "提交备注信息："))
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundColor(.secondary)
                                Spacer()
                                if !recentMessages.isEmpty {
                                    Menu(L("Recent Messages", "最近提交信息")) {
                                        ForEach(recentMessages, id: \.self) { msg in
                                            Button(msg.replacingOccurrences(of: "\n", with: " ").prefix(72) + (msg.count > 72 ? "…" : "")) {
                                                commitMessage = msg
                                            }
                                        }
                                    }
                                    .menuStyle(.borderedButton)
                                    .controlSize(.small)
                                    .fixedSize()
                                }
                            }

                            TextEditor(text: $commitMessage)
                                .font(.system(size: 13))
                                .padding(4)
                                .background(Color(nsColor: .textBackgroundColor))
                                .cornerRadius(5)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5)
                                        .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                                )
                        }
                        .padding(12)
                        .frame(minHeight: 115, idealHeight: 140)
                    }
                }

                Divider()

                HStack(spacing: 10) {
                    Button(L("Back & Adjust Selection", "返回调整勾选")) {
                        discardCurrentSession()
                        phase = .select
                    }
                    .disabled(isResolvingOrCommitting)

                    Spacer()

                    Button(L("Discard & Clean", "放弃并清理")) {
                        discardCurrentSession()
                        AppContainer.shared.windowCoordinator.closeWindow(key: windowKey)
                    }
                    .disabled(isResolvingOrCommitting)

                    if !session.statusItems.isEmpty {
                        Button {
                            executeRemoteCommit()
                        } label: {
                            if isResolvingOrCommitting {
                                ProgressView().controlSize(.small)
                            } else {
                                Text(L("Confirm & Commit Merge", "确认合并提交到远端"))
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isResolvingOrCommitting || !session.conflictedItems.isEmpty)
                        .keyboardShortcut(.return, modifiers: .command)
                    }
                }
                .padding(12)
            }
        }
    }

    // MARK: - Preview Sheets

    private var dryRunPreviewSheet: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("Test Merge Output (--dry-run)", "模拟合并输出 (--dry-run)"))
                .font(.headline)
            ScrollView {
                Text((dryRunOutput ?? "").isEmpty ? L("No output (no changes).", "无输出（无差异）。") : (dryRunOutput ?? ""))
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .border(Color(nsColor: .separatorColor), width: 1)

            HStack {
                Spacer()
                Button(L("Close", "关闭")) {
                    showDryRunSheet = false
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding()
        .frame(width: 640, height: 440)
    }

    private var analysisPreviewSheet: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let analysis = previewAnalysis {
                HStack {
                    Text(String(format: L("Affected Paths Preview (%d item(s))", "影响文件预检（共 %d 项）"), analysis.affectedItems.count))
                        .font(.headline)
                    Spacer()
                    if analysis.isForeignRepository {
                        badgePill(L("Cross-Repository", "跨仓库"), color: .orange)
                    }
                }

                if let warn = analysis.warningMessage {
                    Text(warn)
                        .font(.caption)
                        .foregroundColor(.orange)
                }

                if analysis.affectedItems.isEmpty {
                    EmptyStateBox(
                        systemImage: "checkmark.circle",
                        title: L("No File Differences Detected", "未检测到差异路径"),
                        subtitle: L("These revisions may not modify files under the selected paths.", "所选修订在当前路径下未包含可应用的文件变更。")
                    )
                } else {
                    List(analysis.affectedItems) { item in
                        HStack(spacing: 8) {
                            VcsActionBadge(action: item.action)
                                .frame(width: 24)
                            FileTypeIconView(path: item.path, isDirectory: item.kind == "dir")
                            Text(item.path)
                                .font(.system(size: 12, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            if item.propsModified {
                                Text(L("props", "属性"))
                                    .font(.caption2)
                                    .foregroundColor(.blue)
                            }
                        }
                    }
                    .listStyle(.inset)
                }
            }

            HStack {
                Spacer()
                Button(L("Close", "关闭")) {
                    showAnalysisSheet = false
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding()
        .frame(width: 640, height: 440)
    }

    // MARK: - Computed Helpers

    private var visibleCommits: [VcsCommit] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return commits.filter { commit in
            if onlyShowEligible && !mergeStatus(for: commit).canSelect {
                return false
            }
            guard !q.isEmpty else { return true }
            return commit.hash.lowercased().contains(q)
                || commit.author.lowercased().contains(q)
                || commit.subject.lowercased().contains(q)
                || commit.body.lowercased().contains(q)
                || commit.changedPaths.contains { $0.path.lowercased().contains(q) }
        }
    }

    private var commitStatusCounts: (eligible: Int, merged: Int) {
        var eligible = 0
        var merged = 0
        for c in commits {
            switch mergeStatus(for: c) {
            case .eligible, .foreignSelectable, .reverseSelectable:
                eligible += 1
            case .merged:
                merged += 1
            case .inTargetHistory:
                break
            }
        }
        return (eligible, merged)
    }

    private var inspectedCommit: VcsCommit? {
        guard let id = inspectedCommitID else { return nil }
        return commits.first { $0.id == id }
    }

    private var selectedRevisionsSummaryText: String {
        let sorted = sortedSelectedRevisions
        guard !sorted.isEmpty else { return "" }
        let preview = sorted.prefix(6).map { "r\($0)" }.joined(separator: ", ")
        let suffix = sorted.count > 6 ? "…" : ""
        return String(format: L("Selected %d: %@", "已选 %d 项：%@"), sorted.count, preview + suffix)
    }

    private func mergeStatus(for commit: VcsCommit) -> CommitMergeStatus {
        if reverseMerge {
            return .reverseSelectable
        }
        if let summary = mergeinfoSummary {
            if summary.isForeignRepository {
                return .foreignSelectable
            }
            if summary.mergedRevisions.contains(commit.hash) {
                return .merged
            }
            if ignoreAncestry {
                return .eligible
            }
            if summary.eligibleRevisions.contains(commit.hash) {
                return .eligible
            }
            return .inTargetHistory
        }
        if ignoreAncestry {
            return .eligible
        }
        // Before mergeinfo is available (or if mergeinfo could not be resolved), prevent accidental duplicate checking unless cross-repo/ignoreAncestry
        return .inTargetHistory
    }

    private func buildMergeOptions(dryRun: Bool = false) -> SvnMergeOptions {
        SvnMergeOptions(
            mode: .range,
            sourceURL1: cleanSourceURL,
            revisionRange: sortedSelectedRevisions.joined(separator: ","),
            reverseMerge: reverseMerge,
            reintegrate: false,
            dryRun: dryRun,
            recordOnly: recordOnly,
            ignoreAncestry: ignoreAncestry,
            force: force,
            ignoreWhitespace: ignoreWhitespace,
            accept: accept
        )
    }

    // MARK: - Tree & Log Initialization

    private func initializeOnAppear() {
        recentMessages = AppContainer.shared.recentHistoryStore.load().svnCommitMessages
        recentURLs = AppContainer.shared.recentHistoryStore.load().svnRepoURLs
        loadLocalRepositoryURLs()
        initializeTargetAndTree()
        if !cleanSourceURL.isEmpty {
            loadSourceLogAndMergeinfo(reset: true)
        }
    }

    private func loadLocalRepositoryURLs() {
        let svnRepos = AppContainer.shared.repositoryManager.currentConfigSnapshot().repositories
            .filter { $0.vcsType == .svn }
        Task {
            var pairs: [(String, String)] = []
            for repo in svnRepos {
                if let info = try? await AppContainer.shared.svnProvider.info(target: repo.path, workingDirectory: repo.path) {
                    pairs.append((repo.name, SvnURLHelper.trimTrailingSlash(info.url)))
                }
            }
            self.localRepoURLs = pairs
        }
    }

    private func initializeTargetAndTree() {
        let tgt = cleanTargetURL
        guard !tgt.isEmpty || validRepoPath != nil else { return }

        treeInitTask?.cancel()
        isInitializingTree = true
        let initialSrc = cleanSourceURL

        treeInitTask = Task {
            defer {
                if !Task.isCancelled { isInitializingTree = false }
            }
            do {
                let queryTarget = !tgt.isEmpty ? tgt : (validRepoPath ?? "")
                let isRemote = SvnURLHelper.isRemoteURL(queryTarget)
                let info = try await AppContainer.shared.runSvnInteractive(
                    repoPath: validRepoPath,
                    targetURL: isRemote ? queryTarget : nil
                ) { env, auth in
                    try await AppContainer.shared.svnProvider.info(
                        target: queryTarget,
                        workingDirectory: isRemote ? nil : validRepoPath,
                        environment: env,
                        auth: auth
                    )
                }
                guard !Task.isCancelled else { return }

                let cleanInfoURL = SvnURLHelper.trimTrailingSlash(info.url)
                if self.targetURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.targetURL = cleanInfoURL
                }
                let root = SvnURLHelper.trimTrailingSlash(info.repositoryRoot.isEmpty ? cleanInfoURL : info.repositoryRoot)
                self.targetNodeKind = info.nodeKind
                self.targetRepoRootURL = root
                self.browserRootURL = root
                self.browserRootInput = root

                var pathsToExpand = ancestorChain(from: root, toParentOf: cleanInfoURL)
                if !initialSrc.isEmpty, SvnURLHelper.relativePath(of: initialSrc, under: root) != nil {
                    for p in ancestorChain(from: root, toParentOf: initialSrc) where !pathsToExpand.contains(p) {
                        pathsToExpand.append(p)
                    }
                }
                await expandAncestors(pathsToExpand)
            } catch {
                // Keep manual source/browser input usable even if initial target info fails
            }
        }
    }

    private func ancestorChain(from root: String, toParentOf nodeURL: String) -> [String] {
        let cleanRoot = SvnURLHelper.trimTrailingSlash(root)
        let cleanNode = SvnURLHelper.trimTrailingSlash(nodeURL)
        guard !cleanRoot.isEmpty else { return [] }
        guard let rel = SvnURLHelper.relativePath(of: cleanNode, under: cleanRoot), !rel.isEmpty else {
            return [cleanRoot]
        }
        let comps = rel.split(separator: "/").map(String.init)
        var chain = [cleanRoot]
        // Expand ancestors down to parent so sibling branches/tags are immediately visible
        var current = cleanRoot
        for comp in comps.dropLast() {
            current = SvnURLHelper.appendPathSegment(comp, to: current)
            chain.append(current)
        }
        return chain
    }

    private func expandAncestors(_ urls: [String]) async {
        for url in urls {
            if Task.isCancelled { return }
            let clean = SvnURLHelper.trimTrailingSlash(url)
            expandedTreeURLs.insert(clean)
            if treeCache[clean] == nil {
                await fetchTreeChildren(for: clean)
            }
        }
    }

    private func switchBrowserRoot(_ rawURL: String) {
        let clean = SvnURLHelper.trimTrailingSlash(rawURL)
        guard !clean.isEmpty else { return }
        browserRootURL = clean
        browserRootInput = clean
        expandedTreeURLs.insert(clean)
        treeCache[clean] = nil
        Task {
            await fetchTreeChildren(for: clean)
        }
    }

    private func refreshBrowserTree() {
        let root = SvnURLHelper.trimTrailingSlash(browserRootURL)
        guard !root.isEmpty else { return }
        treeCache = [:]
        let toReload = Array(expandedTreeURLs)
        Task {
            for url in toReload {
                await fetchTreeChildren(for: url)
            }
        }
    }

    private func toggleExpandTreeNode(_ url: String) {
        let clean = SvnURLHelper.trimTrailingSlash(url)
        if expandedTreeURLs.contains(clean) {
            expandedTreeURLs.remove(clean)
        } else {
            expandedTreeURLs.insert(clean)
            if treeCache[clean] == nil {
                Task {
                    await fetchTreeChildren(for: clean)
                }
            }
        }
    }

    private func fetchTreeChildren(for folderURL: String) async {
        let clean = SvnURLHelper.trimTrailingSlash(folderURL)
        guard !clean.isEmpty, !loadingTreeURLs.contains(clean) else { return }
        loadingTreeURLs.insert(clean)
        defer { loadingTreeURLs.remove(clean) }

        if let listed = try? await AppContainer.shared.runSvnInteractive(repoPath: validRepoPath, targetURL: clean) { env, auth in
            try await AppContainer.shared.svnProvider.listURL(clean, revision: "HEAD", environment: env, auth: auth)
        } {
            let allowFiles = (targetNodeKind == "file")
            let filtered = listed
                .filter { allowFiles ? true : ($0.kind == .tree) }
                .sorted {
                    if $0.kind != $1.kind { return $0.kind == .tree }
                    return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                }
            treeCache[clean] = filtered
        }
    }

    // MARK: - Source Selection & Log + Mergeinfo Loading

    private func selectSourceFromTree(_ url: String) {
        let clean = SvnURLHelper.trimTrailingSlash(url)
        guard !clean.isEmpty else { return }
        sourceURLInput = clean
        sourceURL = clean
        loadSourceLogAndMergeinfo(reset: true)
    }

    private func applyManualSourceURL() {
        let clean = SvnURLHelper.trimTrailingSlash(sourceURLInput)
        guard !clean.isEmpty else { return }
        sourceURL = clean
        sourceURLInput = clean
        loadSourceLogAndMergeinfo(reset: true)
    }

    private func loadSourceLogAndMergeinfo(reset: Bool) {
        let src = cleanSourceURL
        let tgt = cleanTargetURL
        guard !src.isEmpty else { return }
        if isSameSourceAndTarget && !reverseMerge {
            logLoadTask?.cancel()
            commits = []
            mergeinfoSummary = nil
            mergeinfoError = nil
            logError = nil
            return
        }

        logLoadTask?.cancel()
        if reset {
            commits = []
            selectedRevisions = []
            inspectedCommitID = nil
            lastToggledRevision = nil
            mergeinfoSummary = nil
            mergeinfoError = nil
            logError = nil
            previewAnalysis = nil
            isLoadingLog = true
        } else {
            isLoadingMore = true
        }

        let revisionRange: String?
        if reset {
            revisionRange = nil
        } else if let last = commits.last, let num = Int(last.hash), num > 1 {
            revisionRange = "\(num - 1):1"
        } else {
            isLoadingMore = false
            canLoadMore = false
            return
        }

        let stop = stopOnCopy
        let shouldQueryMergeinfo = reset && !tgt.isEmpty && !reverseMerge && src != tgt

        logLoadTask = Task {
            defer {
                if !Task.isCancelled {
                    isLoadingLog = false
                    isLoadingMore = false
                }
            }
            do {
                let loadedCommits = try await AppContainer.shared.runSvnInteractive(repoPath: validRepoPath, targetURL: src) { env, auth in
                    try await AppContainer.shared.svnProvider.svnLog(
                        target: src,
                        repoPath: nil,
                        revisionRange: revisionRange,
                        limit: pageSize,
                        stopOnCopy: stop,
                        environment: env,
                        auth: auth
                    )
                }
                guard !Task.isCancelled else { return }

                var fetchedSummary: SvnMergeinfoSummary?
                var fetchedMergeinfoErr: String?
                if shouldQueryMergeinfo {
                    do {
                        fetchedSummary = try await fetchMergeinfoCrossHostSafe(sourceURL: src, targetURL: tgt)
                    } catch {
                        fetchedMergeinfoErr = error.localizedDescription
                    }
                }
                guard !Task.isCancelled else { return }

                if reset {
                    self.commits = loadedCommits
                    self.mergeinfoSummary = fetchedSummary
                    self.mergeinfoError = fetchedMergeinfoErr
                    self.canLoadMore = loadedCommits.count >= pageSize
                    if !appliedInitialSelection && !initialRevisionRange.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        if !tgt.isEmpty || reverseMerge {
                            appliedInitialSelection = true
                        }
                        let preselected = parseInitialRevisionTokens(initialRevisionRange, loadedCommits: loadedCommits)
                        if tgt.isEmpty && !reverseMerge {
                            self.selectedRevisions = preselected
                        } else {
                            // Never allow initial selection to include already-merged commits
                            self.selectedRevisions = preselected.filter { rev in
                                guard let match = loadedCommits.first(where: { $0.hash == rev }) else { return reverseMerge }
                                return self.mergeStatus(for: match).canSelect
                            }
                        }
                    }
                    if let first = loadedCommits.first {
                        self.inspectedCommitID = first.id
                    }
                } else {
                    let existing = Set(self.commits.map(\.id))
                    let appended = loadedCommits.filter { !existing.contains($0.id) }
                    self.commits.append(contentsOf: appended)
                    self.canLoadMore = loadedCommits.count >= pageSize
                }
                AppContainer.shared.recentHistoryStore.recordSvnRepoURL(src)
                self.recentURLs = AppContainer.shared.recentHistoryStore.load().svnRepoURLs
            } catch {
                if !Task.isCancelled {
                    if reset {
                        self.logError = error.localizedDescription
                    } else {
                        AlertHelper.showError(error)
                    }
                }
            }
        }
    }

    private func loadMoreRevisions() {
        guard !isLoadingLog && !isLoadingMore && canLoadMore else { return }
        loadSourceLogAndMergeinfo(reset: false)
    }

    private func fetchMergeinfoCrossHostSafe(sourceURL: String, targetURL: String) async throws -> SvnMergeinfoSummary {
        let srcHost = URL(string: sourceURL)?.host?.lowercased() ?? ""
        let tgtHost = URL(string: targetURL)?.host?.lowercased() ?? ""
        if !srcHost.isEmpty && !tgtHost.isEmpty && srcHost != tgtHost {
            // Different hosts: authenticate each URL independently first; UUID mismatch avoids running `svn mergeinfo`.
            let srcInfo = try await AppContainer.shared.runSvnInteractive(repoPath: validRepoPath, targetURL: sourceURL) { env, auth in
                try await AppContainer.shared.svnProvider.info(target: sourceURL, environment: env, auth: auth)
            }
            let tgtInfo = try await AppContainer.shared.runSvnInteractive(repoPath: validRepoPath, targetURL: targetURL) { env, auth in
                try await AppContainer.shared.svnProvider.info(target: targetURL, environment: env, auth: auth)
            }
            let sameUUID = !srcInfo.repositoryUUID.isEmpty && srcInfo.repositoryUUID == tgtInfo.repositoryUUID
            if !sameUUID {
                return SvnMergeinfoSummary(
                    isForeignRepository: true,
                    sourceInfo: srcInfo,
                    targetInfo: tgtInfo,
                    mergedRevisions: [],
                    eligibleRevisions: []
                )
            }
        }
        return try await AppContainer.shared.runSvnInteractive(repoPath: validRepoPath, targetURL: sourceURL) { env, auth in
            try await AppContainer.shared.svnRemoteMergeService.fetchMergeinfoSummary(
                sourceURL: sourceURL,
                targetURL: targetURL,
                environment: env,
                auth: auth
            )
        }
    }

    private func pruneUnselectableRevisions() {
        let allowedHashes = Set(
            commits.filter { mergeStatus(for: $0).canSelect }.map(\.hash)
        )
        selectedRevisions = selectedRevisions.intersection(allowedHashes)
    }

    private func toggleRevision(_ rev: String) {
        let shiftPressed = NSEvent.modifierFlags.contains(.shift)
        if shiftPressed,
           let anchor = lastToggledRevision,
           let anchorIdx = visibleCommits.firstIndex(where: { $0.hash == anchor }),
           let targetIdx = visibleCommits.firstIndex(where: { $0.hash == rev }) {
            let shouldSelect = !selectedRevisions.contains(rev)
            let low = min(anchorIdx, targetIdx)
            let high = max(anchorIdx, targetIdx)
            for idx in low...high {
                let candidate = visibleCommits[idx]
                guard mergeStatus(for: candidate).canSelect else { continue }
                if shouldSelect {
                    selectedRevisions.insert(candidate.hash)
                } else {
                    selectedRevisions.remove(candidate.hash)
                }
            }
            lastToggledRevision = rev
            return
        }

        if selectedRevisions.contains(rev) {
            selectedRevisions.remove(rev)
        } else {
            selectedRevisions.insert(rev)
        }
        lastToggledRevision = rev
    }

    private func openDiffForChangedPath(_ ch: VcsChangedPath, in commit: VcsCommit) {
        guard let revNum = Int(commit.hash), revNum > 1 else { return }
        let src = cleanSourceURL
        let cachedRoot = mergeinfoSummary?.sourceInfo.repositoryRoot ?? ""
        Task {
            do {
                let rootURL: String
                if !cachedRoot.isEmpty {
                    rootURL = cachedRoot
                } else {
                    let info = try await AppContainer.shared.runSvnInteractive(repoPath: validRepoPath, targetURL: src) { env, auth in
                        try await AppContainer.shared.svnProvider.info(target: src, environment: env, auth: auth)
                    }
                    rootURL = info.repositoryRoot
                }
                let fullURL = SvnURLHelper.appendRelativePath(ch.path, to: rootURL)
                AppContainer.shared.windowCoordinator.openDiffBetweenURLs(
                    repoPath: validRepoPath,
                    leftURL: fullURL,
                    leftRev: String(revNum - 1),
                    rightURL: fullURL,
                    rightRev: commit.hash
                )
            } catch {
                AlertHelper.showError(error)
            }
        }
    }

    // MARK: - Preview / Dry Run / Merge Execution / Commit

    private func runPreFlightAnalysis() {
        let tgt = cleanTargetURL
        let opts = buildMergeOptions(dryRun: false)
        isPreviewing = true
        Task {
            defer { isPreviewing = false }
            do {
                let res = try await AppContainer.shared.runSvnInteractive(repoPath: validRepoPath, targetURL: tgt) { env, auth in
                    try await AppContainer.shared.svnRemoteMergeService.analyzeMerge(
                        targetURL: tgt,
                        options: opts,
                        environment: env,
                        auth: auth
                    )
                }
                self.previewAnalysis = res
                self.showAnalysisSheet = true
            } catch {
                AlertHelper.showError(error)
            }
        }
    }

    private func runDryRun() {
        let tgt = cleanTargetURL
        let opts = buildMergeOptions(dryRun: true)
        let cached = previewAnalysis
        let fullDepth = useFullDepth
        isPreviewing = true
        Task {
            defer { isPreviewing = false }
            do {
                let out = try await AppContainer.shared.runSvnInteractive(repoPath: validRepoPath, targetURL: tgt) { env, auth in
                    try await AppContainer.shared.svnRemoteMergeService.dryRunMerge(
                        targetURL: tgt,
                        options: opts,
                        analysis: cached,
                        useFullDepth: fullDepth,
                        environment: env,
                        auth: auth
                    )
                }
                self.dryRunOutput = out
                self.showDryRunSheet = true
            } catch {
                AlertHelper.showError(error)
            }
        }
    }

    private func startMergePreparation() {
        guard canProceedWithMerge else { return }
        let src = cleanSourceURL
        let tgt = cleanTargetURL
        AppContainer.shared.recentHistoryStore.recordSvnRepoURL(src)
        AppContainer.shared.recentHistoryStore.recordSvnRepoURL(tgt)

        let opts = buildMergeOptions(dryRun: false)
        let cached = previewAnalysis
        let fullDepth = useFullDepth
        progressLines = []
        outOfDateErrorText = nil
        hasCommitted = false
        phase = .running

        activeTask = Task {
            do {
                let session = try await AppContainer.shared.runSvnInteractive(repoPath: validRepoPath, targetURL: tgt) { env, auth in
                    try await AppContainer.shared.svnRemoteMergeService.prepareAndMerge(
                        targetURL: tgt,
                        options: opts,
                        analysis: cached,
                        useFullDepth: fullDepth,
                        environment: env,
                        auth: auth
                    ) { line, _ in
                        Task { @MainActor in
                            self.progressLines.append(line)
                        }
                    }
                }
                guard !Task.isCancelled else {
                    AppContainer.shared.svnRemoteMergeService.discardSession(session)
                    return
                }
                self.activeSession = session
                self.commitMessage = session.suggestedCommitMessage
                self.phase = .review
            } catch {
                if !Task.isCancelled {
                    self.phase = .select
                    AlertHelper.showError(error)
                }
            }
        }
    }

    private func refreshSession() {
        guard let session = activeSession else { return }
        isResolvingOrCommitting = true
        Task {
            defer { isResolvingOrCommitting = false }
            do {
                self.activeSession = try await AppContainer.shared.svnRemoteMergeService.refreshSessionStatus(session)
            } catch {
                AlertHelper.showError(error)
            }
        }
    }

    private func resolveSingleConflict(_ entry: SvnDetailedStatusItem, accept: SvnConflictAccept) {
        guard let session = activeSession else { return }
        isResolvingOrCommitting = true
        Task {
            defer { isResolvingOrCommitting = false }
            do {
                self.activeSession = try await AppContainer.shared.svnRemoteMergeService.resolveConflict(
                    in: session,
                    paths: [entry.item.absolutePath],
                    accept: accept
                )
            } catch {
                AlertHelper.showError(error)
            }
        }
    }

    private func openExternalMergeTool(for absPath: String, in session: SvnRemoteMergeSession) {
        Task {
            let dir = URL(fileURLWithPath: absPath).deletingLastPathComponent()
            let baseName = URL(fileURLWithPath: absPath).lastPathComponent
            let fm = FileManager.default
            let siblings = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []

            let mineFile = siblings.first(where: { $0 == "\(baseName).working" || $0 == "\(baseName).mine" })
                .map { dir.appendingPathComponent($0).path } ?? absPath

            let remoteCandidates = siblings.filter {
                $0.hasPrefix("\(baseName).merge-right.") || $0.hasPrefix("\(baseName).r")
            }.sorted()
            let remoteFile = remoteCandidates.last.map { dir.appendingPathComponent($0).path } ?? absPath

            let baseCandidates = siblings.filter {
                $0.hasPrefix("\(baseName).merge-left.") || $0.hasPrefix("\(baseName).r")
            }.sorted()
            var baseFile = baseCandidates.first.map { dir.appendingPathComponent($0).path }

            if baseFile == nil {
                let tempBase = fm.temporaryDirectory.appendingPathComponent("svn-base-\(UUID().uuidString.prefix(6))-\(baseName)")
                try? await AppContainer.shared.svnProvider.extractFile(
                    repoPath: session.tempWorkingCopyPath,
                    path: absPath,
                    revision: "BASE",
                    to: tempBase.path
                )
                baseFile = tempBase.path
            }

            let prefs = AppContainer.shared.repositoryManager.currentConfigSnapshot().preferences
            do {
                let launched = try AppContainer.shared.diffToolManager.launchMerge(
                    basePath: baseFile ?? absPath,
                    localPath: mineFile,
                    remotePath: remoteFile,
                    mergedPath: absPath,
                    preferences: prefs
                )
                if !launched {
                    AlertHelper.showInfo(
                        L("No Merge Tool Configured", "未配置合并工具"),
                        message: L("Please choose a Merge Tool in RepoShell General Preferences.", "请在 RepoShell 通用偏好设置中选择外部合并工具。")
                    )
                }
            } catch {
                AlertHelper.showError(error)
            }
        }
    }

    private func updateOutOfDateSession() {
        guard let session = activeSession else { return }
        isResolvingOrCommitting = true
        Task {
            defer { isResolvingOrCommitting = false }
            do {
                let updated = try await AppContainer.shared.runSvnInteractive(repoPath: validRepoPath, targetURL: session.targetURL) { env, auth in
                    try await AppContainer.shared.svnRemoteMergeService.updateSessionForOutOfDate(
                        session,
                        environment: env,
                        auth: auth
                    )
                }
                self.activeSession = updated
                self.outOfDateErrorText = nil
            } catch {
                AlertHelper.showError(error)
            }
        }
    }

    private func executeRemoteCommit() {
        guard let session = activeSession else { return }
        let prefs = AppContainer.shared.repositoryManager.currentConfigSnapshot().preferences
        let trimmed = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        if prefs.checkEmptyCommitMessage && trimmed.isEmpty {
            AlertHelper.showInfo(
                L("Commit Message Required", "请填写提交信息"),
                message: L("Commit message cannot be empty (configurable in General preferences).", "提交信息不能为空（可在通用偏好设置中关闭此检查）。")
            )
            return
        }

        isResolvingOrCommitting = true
        outOfDateErrorText = nil
        Task {
            defer { isResolvingOrCommitting = false }
            do {
                let res = try await AppContainer.shared.runSvnInteractive(repoPath: validRepoPath, targetURL: session.targetURL) { env, auth in
                    try await AppContainer.shared.svnRemoteMergeService.commitSession(
                        session,
                        message: trimmed,
                        environment: env,
                        auth: auth
                    )
                }
                self.hasCommitted = true
                self.activeSession = nil
                AppContainer.shared.recentHistoryStore.recordSvnCommitMessage(trimmed)
                onCommitted?()
                let committedLine = res.stdout.components(separatedBy: .newlines).first { $0.contains("Committed revision") }
                    ?? L("Remote merge committed successfully.", "远端合并已成功提交。")
                AlertHelper.showInfo(L("Remote Merge Committed", "远端合并已提交"), message: committedLine)
                AppContainer.shared.windowCoordinator.closeWindow(key: windowKey)
            } catch {
                let lower = error.localizedDescription.lowercased()
                if lower.contains("e155011") || lower.contains("e160028") || lower.contains("out of date") {
                    self.outOfDateErrorText = error.localizedDescription
                } else {
                    AlertHelper.showError(error)
                }
            }
        }
    }

    private func discardCurrentSession() {
        if let session = activeSession {
            AppContainer.shared.svnRemoteMergeService.discardSession(session)
            activeSession = nil
        }
    }

    // MARK: - Small UI Helpers

    private func urlQuickMenu(
        includeTargetRoot: Bool,
        onPick: @escaping (String) -> Void
    ) -> some View {
        Menu {
            if includeTargetRoot && !targetRepoRootURL.isEmpty {
                Button(L("Target Repository Root", "目标所在仓库根目录") + " (\(SvnURLHelper.displayName(of: targetRepoRootURL)))") {
                    onPick(targetRepoRootURL)
                }
                Divider()
            }
            if !localRepoURLs.isEmpty {
                Section(header: Text(L("Monitored SVN Repositories", "已托管本地 SVN 仓库"))) {
                    ForEach(localRepoURLs, id: \.url) { item in
                        Button("\(item.name) — \(item.url)") {
                            onPick(item.url)
                        }
                    }
                }
            }
            if !recentURLs.isEmpty {
                Section(header: Text(L("Recent Remote URLs", "最近访问的远端地址"))) {
                    ForEach(recentURLs, id: \.self) { url in
                        Button(url) {
                            onPick(url)
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "clock.arrow.circlepath")
        }
        .menuStyle(.borderlessButton)
        .frame(width: 24)
        .disabled((!includeTargetRoot || targetRepoRootURL.isEmpty) && localRepoURLs.isEmpty && recentURLs.isEmpty)
        .help(L("Switch Repository / Recent URLs", "切换本地仓库或最近访问的远端 URL"))
    }

    private func displayRelativePath(_ rel: String) -> String {
        if rel.isEmpty || rel == "." {
            return ". " + L("(target root properties / mergeinfo)", "（目标根目录属性 / 合并记录）")
        }
        return rel
    }

    private func badgePill(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14))
            .foregroundColor(color)
            .cornerRadius(4)
    }

    private func parseInitialRevisionTokens(_ text: String, loadedCommits: [VcsCommit]) -> Set<String> {
        var result = Set<String>()
        let loadedInts = Set(loadedCommits.compactMap { Int($0.hash) })
        for raw in text.split(separator: ",") {
            let token = String(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            if token.contains(":") {
                let parts = token.split(separator: ":", maxSplits: 1).compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                if parts.count == 2 {
                    let low = min(parts[0], parts[1])
                    let high = max(parts[0], parts[1])
                    for revNum in loadedInts where revNum >= low && revNum <= high {
                        result.insert(String(revNum))
                    }
                }
            } else {
                let clean = AppContainer.shared.svnProvider.cleanRevision(token)
                if !clean.isEmpty {
                    result.insert(clean)
                }
            }
        }
        return result
    }
}

// MARK: - Embedded Lazy Tree Row

private struct SvnMergeSourceTreeRow: View {
    let nodeURL: String
    let name: String
    let depth: Int
    let isDirectory: Bool
    let selectedSourceURL: String
    let targetURL: String
    let expandedURLs: Set<String>
    let treeCache: [String: [VcsTreeEntry]]
    let loadingURLs: Set<String>
    let onSelect: (String) -> Void
    let onToggleExpand: (String) -> Void

    var body: some View {
        let cleanSelf = SvnURLHelper.trimTrailingSlash(nodeURL)
        let isSelectedSource = !selectedSourceURL.isEmpty && cleanSelf == selectedSourceURL
        let isTarget = !targetURL.isEmpty && cleanSelf == targetURL
        let isExpanded = expandedURLs.contains(cleanSelf)
        let isLoading = loadingURLs.contains(cleanSelf)
        let children = treeCache[cleanSelf] ?? []

        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                if isDirectory {
                    Button {
                        onToggleExpand(cleanSelf)
                    } label: {
                        if isLoading {
                            ProgressView().controlSize(.mini).frame(width: 14, height: 14)
                        } else {
                            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundColor(.secondary)
                                .frame(width: 14, height: 14)
                        }
                    }
                    .buttonStyle(.plain)
                } else {
                    Spacer().frame(width: 14)
                }

                Image(systemName: isDirectory ? (isExpanded ? "folder.fill" : "folder") : "doc")
                    .font(.system(size: 12))
                    .foregroundColor(isSelectedSource ? .accentColor : (isTarget ? .orange : .accentColor.opacity(0.85)))

                Text(name)
                    .font(.system(size: 12, weight: isSelectedSource ? .semibold : .regular))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                if isTarget {
                    Text(L("Target", "目标"))
                        .font(.system(size: 9.5, weight: .semibold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.orange.opacity(0.16))
                        .foregroundColor(.orange)
                        .cornerRadius(3)
                }
                if isSelectedSource {
                    Text(L("Source", "来源"))
                        .font(.system(size: 9.5, weight: .semibold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.18))
                        .foregroundColor(.accentColor)
                        .cornerRadius(3)
                }
            }
            .padding(.leading, CGFloat(depth) * 14 + 4)
            .padding(.trailing, 6)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(isSelectedSource ? Color.accentColor.opacity(0.14) : Color.clear)
            )
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                onSelect(cleanSelf)
                if isDirectory {
                    onToggleExpand(cleanSelf)
                }
            }
            .onTapGesture {
                onSelect(cleanSelf)
            }

            if isExpanded && isDirectory {
                ForEach(children) { child in
                    SvnMergeSourceTreeRow(
                        nodeURL: SvnURLHelper.appendPathSegment(child.name, to: cleanSelf),
                        name: child.name,
                        depth: depth + 1,
                        isDirectory: child.kind == .tree,
                        selectedSourceURL: selectedSourceURL,
                        targetURL: targetURL,
                        expandedURLs: expandedURLs,
                        treeCache: treeCache,
                        loadingURLs: loadingURLs,
                        onSelect: onSelect,
                        onToggleExpand: onToggleExpand
                    )
                }
            }
        }
    }
}

// MARK: - Optional Target Picker Sheet (only when Target was not pre-locked)

private struct SvnTargetPickerSheet: View {
    let repoPath: String?
    let initialURL: String
    let localRepoURLs: [(name: String, url: String)]
    let recentURLs: [String]
    let onConfirm: (String) -> Void
    let onCancel: () -> Void

    @State private var rootURL: String = ""
    @State private var rootInput: String = ""
    @State private var selectedURL: String = ""
    @State private var expandedURLs: Set<String> = []
    @State private var treeCache: [String: [VcsTreeEntry]] = [:]
    @State private var loadingURLs: Set<String> = []

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(L("Select Merge Target Path:", "选择合并目标路径："))
                    .font(.headline)
                Spacer()
            }
            .padding(12)

            Divider()

            HStack(spacing: 6) {
                TextField("", text: $rootInput, prompt: Text("https://svn.example.com/repo"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .onSubmit {
                        switchRoot(rootInput)
                    }
                Button(L("Go", "转到")) {
                    switchRoot(rootInput)
                }
                .controlSize(.small)

                if !localRepoURLs.isEmpty || !recentURLs.isEmpty {
                    Menu {
                        ForEach(localRepoURLs, id: \.url) { item in
                            Button("\(item.name) — \(item.url)") { switchRoot(item.url) }
                        }
                        if !localRepoURLs.isEmpty && !recentURLs.isEmpty { Divider() }
                        ForEach(recentURLs, id: \.self) { url in
                            Button(url) { switchRoot(url) }
                        }
                    } label: {
                        Image(systemName: "clock.arrow.circlepath")
                    }
                    .menuStyle(.borderlessButton)
                    .frame(width: 24)
                }
            }
            .padding(10)

            Divider()

            ScrollView {
                let cleanRoot = SvnURLHelper.trimTrailingSlash(rootURL)
                if !cleanRoot.isEmpty {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        SvnMergeSourceTreeRow(
                            nodeURL: cleanRoot,
                            name: SvnURLHelper.displayName(of: cleanRoot),
                            depth: 0,
                            isDirectory: true,
                            selectedSourceURL: SvnURLHelper.trimTrailingSlash(selectedURL),
                            targetURL: "",
                            expandedURLs: expandedURLs,
                            treeCache: treeCache,
                            loadingURLs: loadingURLs,
                            onSelect: { url in selectedURL = url },
                            onToggleExpand: { url in toggleExpand(url) }
                        )
                    }
                    .padding(8)
                }
            }
            .background(Color(nsColor: .textBackgroundColor))

            Divider()

            HStack(spacing: 8) {
                Text(selectedURL.isEmpty ? L("Click a folder above", "请在上方选择目录") : selectedURL)
                    .font(.caption.monospaced())
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button(L("Cancel", "取消"), action: onCancel)
                    .keyboardShortcut(.escape, modifiers: [])
                Button(L("Set as Target", "设为合并目标")) {
                    onConfirm(selectedURL)
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.return, modifiers: .command)
            }
            .padding(12)
        }
        .frame(width: 560, height: 460)
        .onAppear {
            let start = SvnURLHelper.trimTrailingSlash(initialURL)
            if !start.isEmpty {
                Task {
                    if let info = try? await AppContainer.shared.runSvnInteractive(repoPath: repoPath, targetURL: start) { env, auth in
                        try await AppContainer.shared.svnProvider.info(target: start, environment: env, auth: auth)
                    } {
                        let r = SvnURLHelper.trimTrailingSlash(info.repositoryRoot.isEmpty ? start : info.repositoryRoot)
                        switchRoot(r)
                    } else {
                        switchRoot(start)
                    }
                }
            } else if let firstLocal = localRepoURLs.first?.url {
                switchRoot(firstLocal)
            }
        }
    }

    private func switchRoot(_ url: String) {
        let clean = SvnURLHelper.trimTrailingSlash(url)
        guard !clean.isEmpty else { return }
        rootURL = clean
        rootInput = clean
        selectedURL = clean
        expandedURLs = [clean]
        Task { await fetchChildren(for: clean) }
    }

    private func toggleExpand(_ url: String) {
        let clean = SvnURLHelper.trimTrailingSlash(url)
        if expandedURLs.contains(clean) {
            expandedURLs.remove(clean)
        } else {
            expandedURLs.insert(clean)
            if treeCache[clean] == nil {
                Task { await fetchChildren(for: clean) }
            }
        }
    }

    private func fetchChildren(for url: String) async {
        let clean = SvnURLHelper.trimTrailingSlash(url)
        guard !clean.isEmpty, !loadingURLs.contains(clean) else { return }
        loadingURLs.insert(clean)
        defer { loadingURLs.remove(clean) }

        if let listed = try? await AppContainer.shared.runSvnInteractive(repoPath: repoPath, targetURL: clean) { env, auth in
            try await AppContainer.shared.svnProvider.listURL(clean, revision: "HEAD", environment: env, auth: auth)
        } {
            treeCache[clean] = listed.sorted {
                if $0.kind != $1.kind { return $0.kind == .tree }
                return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        }
    }
}
