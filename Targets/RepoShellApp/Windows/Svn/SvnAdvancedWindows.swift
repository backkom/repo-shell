import Cocoa
import SwiftUI
import RepoShellShared
import RepoShellVcs
import RepoShellServices

// MARK: - SVN Repo-browser

private struct SvnExternalDisplayItem: Identifiable, Equatable {
    var id: String {
        "\(entry.localPath)::\(entry.url)::\(entry.operativeRevision)::\(entry.pegRevision)"
    }
    let entry: SvnExternalEntry
    let resolvedURL: String?
}

struct SvnRepoBrowserWindowView: View {
    let repoPath: String?
    var initialURL: String = ""
    var initialRevision: String = "HEAD"

    @State private var currentURL: String = ""
    @State private var revision: String = "HEAD"
    @State private var repoRootURL: String = ""
    @State private var entries: [VcsTreeEntry] = []
    @State private var externalEntries: [SvnExternalDisplayItem] = []
    @State private var selectedNode: SvnBrowserTreeNode? = nil
    @State private var expandedNodeIDs: Set<String> = []
    @State private var folderCache: [String: [VcsTreeEntry]] = [:]
    @State private var externalCache: [String: [SvnExternalDisplayItem]] = [:]
    @State private var loadingTreeKeys: Set<String> = []
    @State private var loadingTreeCounts: [String: Int] = [:]
    @State private var repoRootCache: [String: String] = [:]
    @State private var lastLoadedRevision: String = "HEAD"
    @State private var selectedEntryIDs: Set<String> = []
    @State private var markedURL: String? = nil
    @State private var isLoading: Bool = false
    @State private var loadTask: Task<Void, Never>?
    @State private var promptMode: BrowserPromptMode?
    @State private var recentURLs: [String] = []
    @State private var localRepoURLs: [(name: String, url: String)] = []

    enum BrowserPromptMode: Identifiable {
        case mkdir(parentURL: String)
        case copyOrMove(sourceURL: String, isMove: Bool)
        case delete(urls: [String])
        case uploadFile(localFile: URL, destinationDirURL: String)

        var id: String {
            switch self {
            case .mkdir(let parentURL): return "mkdir-\(parentURL)"
            case .copyOrMove(let s, let m): return "\(m ? "move" : "copy")-\(s)"
            case .delete(let u): return "del-\(u.joined(separator: ","))"
            case .uploadFile(let f, let d): return "upload-\(f.path)-\(d)"
            }
        }
    }

    private var validRepoPath: String? {
        guard let repoPath else { return nil }
        let trimmed = repoPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !SvnURLHelper.isRemoteURL(trimmed) else { return nil }
        return trimmed
    }

    var body: some View {
        VStack(spacing: 0) {
            // URL bar
            HStack(spacing: 8) {
                Button {
                    navigateUp()
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(!canNavigateUp)
                .help(L("Parent Folder", "上一级目录"))

                TextField(L("SVN URL (e.g. https://svn.example.com/repo/trunk)…", "SVN 地址（如 https://svn.example.com/repo/trunk）…"), text: $currentURL)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { submitURLBar() }

                if !localRepoURLs.isEmpty || !recentURLs.isEmpty {
                    Menu {
                        if !localRepoURLs.isEmpty {
                            Section(L("Monitored SVN Repositories", "本地监控的 SVN 仓库")) {
                                ForEach(localRepoURLs, id: \.url) { item in
                                    Button("\(item.name) — \(item.url)") {
                                        switchToRootURL(item.url)
                                    }
                                }
                            }
                        }
                        if !recentURLs.isEmpty {
                            Section(L("Recent URLs", "最近访问的 URL")) {
                                ForEach(recentURLs, id: \.self) { url in
                                    Button(url) {
                                        switchToRootURL(url)
                                    }
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "clock.arrow.circlepath")
                    }
                    .menuStyle(.borderedButton)
                    .fixedSize()
                    .help(L("Recent / Repository URLs", "最近地址 / 仓库地址"))
                }

                TextField("HEAD", text: $revision)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 76)
                    .onSubmit { submitURLBar() }

                Button(L("Go", "转到")) { submitURLBar() }
                    .buttonStyle(.borderedProminent)

                Button {
                    AppContainer.shared.windowCoordinator.openSvnRepoBrowser(
                        repoPath: validRepoPath,
                        initialURL: currentURL,
                        revision: effectiveRevision,
                        forceNewWindow: true
                    )
                } label: {
                    Image(systemName: "plus.rectangle.on.rectangle")
                }
                .help(L("Open New Repo-browser Window", "新建版本库浏览器窗口"))
            }
            .padding(10)

            Divider()

            // Toolbar
            HStack(spacing: 8) {
                Button {
                    promptMode = .mkdir(parentURL: currentURL)
                } label: {
                    Label(L("New Folder…", "新建文件夹…"), systemImage: "folder.badge.plus")
                }
                .disabled(currentURL.isEmpty)

                Button {
                    promptUploadFile(to: currentURL)
                } label: {
                    Label(L("Upload File…", "上传文件…"), systemImage: "arrow.up.doc")
                }
                .disabled(currentURL.isEmpty)

                Button {
                    AppContainer.shared.windowCoordinator.openSvnLog(repoPath: validRepoPath, target: selectedURLOrCurrent)
                } label: {
                    Label(L("Show Log", "显示日志"), systemImage: "clock.arrow.circlepath")
                }
                .disabled(selectedURLOrCurrent.isEmpty)

                Button {
                    let target = selectedURLOrCurrent
                    let preSource = (markedURL != nil && SvnURLHelper.trimTrailingSlash(markedURL!) != SvnURLHelper.trimTrailingSlash(target))
                        ? markedURL!
                        : ""
                    AppContainer.shared.windowCoordinator.openSvnRemoteMerge(
                        repoPath: validRepoPath,
                        initialSourceURL: preSource,
                        initialTargetURL: target,
                        lockTarget: true,
                        onCommitted: { reloadActiveDirectory() }
                    )
                } label: {
                    Label(L("Merge into Here…", "合并到此路径…"), systemImage: "arrow.triangle.merge")
                }
                .disabled(selectedURLOrCurrent.isEmpty)

                Button {
                    let propTarget = selectedURLOrCurrent
                    AppContainer.shared.windowCoordinator.openSvnProperties(
                        repoPath: validRepoPath,
                        target: propTarget,
                        isRemoteURL: true,
                        onModified: {
                            invalidateCache(for: propTarget)
                            reloadActiveDirectory(invalidateCache: false)
                        }
                    )
                } label: {
                    Label(L("Properties…", "属性…"), systemImage: "slider.horizontal.3")
                }
                .disabled(selectedURLOrCurrent.isEmpty)

                Button {
                    AppContainer.shared.windowCoordinator.openSvnCheckout(initialURL: selectedURLOrCurrent)
                } label: {
                    Label(L("Checkout…", "签出…"), systemImage: "arrow.down.doc")
                }
                .disabled(selectedURLOrCurrent.isEmpty)

                Button {
                    AppContainer.shared.windowCoordinator.openSvnExport(source: selectedURLOrCurrent, repoPath: validRepoPath, revision: effectiveRevision)
                } label: {
                    Label(L("Export…", "导出…"), systemImage: "square.and.arrow.up")
                }
                .disabled(selectedURLOrCurrent.isEmpty)

                Spacer()

                if selectedEntries.count == 2 {
                    Button(L("Compare Selected…", "对比所选两项…")) {
                        AppContainer.shared.windowCoordinator.openSvnCompareURLs(
                            repoPath: validRepoPath,
                            url1: urlForEntry(selectedEntries[0]),
                            rev1: effectiveRevision,
                            url2: urlForEntry(selectedEntries[1]),
                            rev2: effectiveRevision
                        )
                    }
                } else if let entry = singleSelectedEntry {
                    Button(L("Branch / Tag…", "分支 / 标签…")) {
                        AppContainer.shared.windowCoordinator.openSvnBranchTag(
                            repoPath: validRepoPath,
                            initialSourceURL: urlForEntry(entry),
                            initialRepoRootURL: effectiveRepoRootForSelected,
                            initialRevision: effectiveRevision,
                            onCompleted: { reloadActiveDirectory() }
                        )
                    }
                    Button(L("Rename / Move…", "重命名 / 移动…")) {
                        promptMode = .copyOrMove(sourceURL: urlForEntry(entry), isMove: true)
                    }
                }
                if !selectedEntries.isEmpty {
                    Button(L("Delete…", "删除…")) {
                        promptMode = .delete(urls: selectedEntries.map { urlForEntry($0) })
                    }
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            Divider()

            // Marked Source/Compare Bar
            if let marked = markedURL {
                HStack(spacing: 8) {
                    Image(systemName: "pin.fill")
                        .font(.caption)
                        .foregroundColor(.accentColor)
                    Text(L("Marked:", "已标记：") + " \(marked)")
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    if !selectedURLOrCurrent.isEmpty && SvnURLHelper.trimTrailingSlash(selectedURLOrCurrent) != SvnURLHelper.trimTrailingSlash(marked) {
                        Button(L("Merge Marked → Selected", "合并已标记 → 当前")) {
                            AppContainer.shared.windowCoordinator.openSvnRemoteMerge(
                                repoPath: validRepoPath,
                                initialSourceURL: marked,
                                initialTargetURL: selectedURLOrCurrent,
                                lockTarget: true,
                                onCommitted: { reloadActiveDirectory() }
                            )
                        }
                        Button(L("Compare with Marked", "与已标记对比")) {
                            AppContainer.shared.windowCoordinator.openSvnCompareURLs(
                                repoPath: validRepoPath,
                                url1: marked,
                                rev1: effectiveRevision,
                                url2: selectedURLOrCurrent,
                                rev2: effectiveRevision
                            )
                        }
                    }
                    Button(L("Clear", "清除")) {
                        markedURL = nil
                    }
                }
                .controlSize(.mini)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.accentColor.opacity(0.08))

                Divider()
            }

            // Breadcrumb bar
            if !currentURL.isEmpty {
                breadcrumbBar
                Divider()
            }

            HSplitView {
                // Left Pane: Remote SVN Folder Tree
                folderTreePane

                // Right Pane: Directory Listing Table
                VStack(spacing: 0) {
                    TableColumnHeaderBar(
                        columns: [
                            TableColumnSpec(L("Name", "名称")),
                            TableColumnSpec(L("Revision", "修订"), width: 72, alignment: .trailing),
                            TableColumnSpec(L("Size", "大小"), width: 80, alignment: .trailing)
                        ],
                        horizontalPadding: 12,
                        spacing: 8
                    )

                    if currentURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        standaloneWelcomeView
                    } else if isLoading && entries.isEmpty && externalEntries.isEmpty {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if entries.isEmpty && externalEntries.isEmpty {
                        EmptyStateBox(
                            systemImage: "sidebar.squares.left",
                            title: L("Empty Directory", "空目录"),
                            subtitle: currentURL
                        )
                        .contextMenu {
                            remoteContextMenu(
                                for: currentURL,
                                name: SvnURLHelper.displayName(of: currentURL),
                                isDirectory: true,
                                multiTargetURLs: [currentURL],
                                treeNode: selectedNode
                            )
                        }
                    } else {
                        List(selection: $selectedEntryIDs) {
                            ForEach(entries) { entry in
                                SvnRepoBrowserRowView(entry: entry)
                                    .equatable()
                                    .onListRowDoubleClick {
                                        if entry.kind == .tree {
                                            if let active = selectedNode {
                                                navigateToNode(active.childFolder(named: entry.name), expandTarget: true)
                                            } else {
                                                submitURL(urlForEntry(entry))
                                            }
                                        } else {
                                            extractAndOpen(entry)
                                        }
                                    }
                                    .tag(entry.id)
                                    .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 12))
                                    .contentShape(Rectangle())
                                    .contextMenu {
                                        let targetURL = urlForEntry(entry)
                                        let multiTargets = resolvedTargetURLs(clickedEntry: entry)
                                        let childNode = (entry.kind == .tree) ? selectedNode?.childFolder(named: entry.name) : nil
                                        remoteContextMenu(
                                            for: targetURL,
                                            name: entry.name,
                                            isDirectory: entry.kind == .tree,
                                            multiTargetURLs: multiTargets,
                                            clickedEntry: entry,
                                            treeNode: childNode
                                        )
                                    }
                            }

                            if !externalEntries.isEmpty {
                                Section(header: Text(L("Externals (svn:externals)", "外部引用目录 (svn:externals)"))) {
                                    ForEach(externalEntries) { ext in
                                        HStack(spacing: 8) {
                                            SvnExternalFolderIcon(isExpanded: false, size: 14)
                                            Text(ext.entry.localPath)
                                                .font(.system(size: 12.5, weight: .medium))
                                                .lineLimit(1)
                                            Text("→ \(ext.entry.url)" + (ext.entry.operativeRevision.isEmpty ? "" : " (r\(ext.entry.operativeRevision))"))
                                                .font(.caption.monospaced())
                                                .foregroundColor(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            Spacer()
                                        }
                                        .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 12))
                                        .contentShape(Rectangle())
                                        .onListRowDoubleClick {
                                            openExternalEntryInTree(ext)
                                        }
                                        .contextMenu {
                                            if let resolved = ext.resolvedURL {
                                                Button(L("Open External Folder", "打开外部引用目录")) {
                                                    openExternalEntryInTree(ext)
                                                }
                                                Button(L("Switch Root to External Location", "切换根目录到外部引用地址")) {
                                                    let rev = ext.entry.effectivePinnedRevision ?? revision
                                                    if !rev.isEmpty {
                                                        revision = rev
                                                    }
                                                    switchToRootURL(resolved)
                                                }
                                                Button(L("Open External in New Window", "在新窗口打开外部地址")) {
                                                    AppContainer.shared.windowCoordinator.openSvnRepoBrowser(
                                                        repoPath: validRepoPath,
                                                        initialURL: resolved,
                                                        revision: ext.entry.effectivePinnedRevision ?? effectiveRevision,
                                                        forceNewWindow: true
                                                    )
                                                }
                                                Button(L("Show External Log", "查看外部地址日志")) {
                                                    AppContainer.shared.windowCoordinator.openSvnLog(repoPath: validRepoPath, target: resolved)
                                                }
                                                Button(L("Copy Resolved URL", "拷贝解析后 URL")) {
                                                    NSPasteboard.general.clearContents()
                                                    NSPasteboard.general.setString(resolved, forType: .string)
                                                }
                                                Divider()
                                            }
                                            Button(L("Edit svn:externals…", "编辑 svn:externals…")) {
                                                let target = selectedNode?.remoteURL ?? currentURL
                                                AppContainer.shared.windowCoordinator.openSvnProperties(
                                                    repoPath: validRepoPath,
                                                    target: target,
                                                    isRemoteURL: true,
                                                    onModified: {
                                                        invalidateCache(for: target)
                                                        reloadActiveDirectory(invalidateCache: false)
                                                    }
                                                )
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .listStyle(.inset)
                        .environment(\.defaultMinListRowHeight, 22)
                    }
                }
            }
        }
        .onAppear(perform: initializeAndLoad)
        .onDisappear {
            loadTask?.cancel()
            loadTask = nil
        }
        .sheet(item: $promptMode) { mode in
            SvnBrowserOperationSheet(
                mode: mode,
                baseURL: currentURL,
                repoPath: validRepoPath
            ) {
                promptMode = nil
                handleSheetOperationCompleted(for: mode)
            } onCancel: {
                promptMode = nil
            }
        }
    }

    @ViewBuilder
    private var breadcrumbBar: some View {
        HStack(spacing: 4) {
            Image(systemName: "server.rack")
                .font(.caption)
                .foregroundColor(.accentColor)
            if let crumbs = selectedNode?.breadcrumbs, !crumbs.isEmpty {
                ForEach(Array(crumbs.enumerated()), id: \.element.id) { idx, crumb in
                    if idx > 0 {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9))
                            .foregroundColor(.secondary)
                    }
                    Button {
                        if let targetNode = SvnBrowserTreeNode.fromBreadcrumbs(Array(crumbs[0...idx])) {
                            navigateToNode(targetNode, expandTarget: true)
                        }
                    } label: {
                        HStack(spacing: 3) {
                            if crumb.isExternal {
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 8.5, weight: .bold))
                            }
                            Text(crumb.name)
                        }
                        .foregroundColor(crumb.isExternal ? .green : nil)
                    }
                    .buttonStyle(.link)
                }
            } else {
                let rootBase = effectiveRootURL
                Button(SvnURLHelper.displayName(of: rootBase)) {
                    submitURL(rootBase)
                }
                .buttonStyle(.link)
                let relSegs = relativeBreadcrumbSegments
                ForEach(Array(relSegs.enumerated()), id: \.offset) { idx, seg in
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                    Button(seg) {
                        let rel = relSegs[0...idx].joined(separator: "/")
                        let target = SvnURLHelper.appendRelativePath(rel, to: rootBase)
                        submitURL(target)
                    }
                    .buttonStyle(.link)
                }
            }
            Spacer()
        }
        .font(.system(size: 12))
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))
    }

    @ViewBuilder
    private var folderTreePane: some View {
        ScrollView {
            if let rootNode = rootTreeNode {
                LazyVStack(alignment: .leading, spacing: 1) {
                    SvnFolderTreeRow(
                        node: rootNode,
                        depth: 0,
                        selectedNodeID: selectedNode?.id,
                        expandedNodeIDs: expandedNodeIDs,
                        folderCache: folderCache,
                        externalCache: externalCache,
                        loadingTreeKeys: loadingTreeKeys,
                        defaultRevision: revision,
                        childrenProvider: mergedChildNodes(for:),
                        onRowClick: handleTreeRowClick(_:),
                        onRowDoubleClick: handleTreeRowDoubleClick(_:),
                        onToggleExpand: toggleExpandNode(_:)
                    ) { treeNode in
                        remoteContextMenu(
                            for: treeNode.remoteURL,
                            name: treeNode.name,
                            isDirectory: true,
                            multiTargetURLs: [treeNode.remoteURL],
                            treeNode: treeNode
                        )
                    }
                }
                .padding(6)
            }
        }
        .frame(minWidth: 195, idealWidth: 235, maxWidth: 340)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.35))
    }

    private var standaloneWelcomeView: some View {
        ScrollView {
            VStack(spacing: 14) {
                EmptyStateBox(
                    systemImage: "server.rack",
                    title: L("Enter SVN Repository URL", "输入 SVN 版本库地址"),
                    subtitle: L(
                        "Browse remote SVN repositories, edit folder properties (svn:externals), inspect logs, or merge changes without checking out.",
                        "输入任意 SVN 线上地址，无需本地签出即可浏览目录、编辑属性（含 externals）、查看日志并执行合并提交。"
                    )
                )
                .frame(height: 150)

                if !localRepoURLs.isEmpty || !recentURLs.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        if !localRepoURLs.isEmpty {
                            Text(L("Monitored SVN Repositories", "本地监控的 SVN 仓库"))
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.secondary)
                            ForEach(localRepoURLs, id: \.url) { item in
                                Button {
                                    switchToRootURL(item.url)
                                } label: {
                                    HStack {
                                        Image(systemName: "server.rack")
                                        Text(item.name).fontWeight(.medium)
                                        Text(item.url).font(.caption.monospaced()).foregroundColor(.secondary).lineLimit(1)
                                        Spacer()
                                    }
                                }
                                .buttonStyle(.link)
                            }
                        }
                        if !recentURLs.isEmpty {
                            Text(L("Recent URLs", "最近访问的 URL"))
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.secondary)
                                .padding(.top, 4)
                            ForEach(recentURLs.prefix(10), id: \.self) { url in
                                Button {
                                    switchToRootURL(url)
                                } label: {
                                    HStack {
                                        Image(systemName: "clock")
                                        Text(url).font(.caption.monospaced()).lineLimit(1)
                                        Spacer()
                                    }
                                }
                                .buttonStyle(.link)
                            }
                        }
                    }
                    .frame(maxWidth: 520, alignment: .leading)
                    .padding()
                    .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
                    .cornerRadius(8)
                }
            }
            .padding()
        }
    }

    @ViewBuilder
    private func remoteContextMenu(
        for targetURL: String,
        name: String,
        isDirectory: Bool,
        multiTargetURLs: [String],
        clickedEntry: VcsTreeEntry? = nil,
        treeNode: SvnBrowserTreeNode? = nil
    ) -> some View {
        let activeRev = treeNode?.pinnedRevision ?? effectiveRevision
        let menuRepoRoot = treeNode?.repoRootURL ?? effectiveRepoRootForSelected

        if isDirectory {
            Button(L("Open Folder", "打开目录")) {
                if let treeNode {
                    navigateToNode(treeNode, expandTarget: true)
                } else {
                    submitURL(targetURL)
                }
            }
            if treeNode?.isExternal == true {
                Button(L("Open External in New Window", "在新窗口打开外部地址")) {
                    AppContainer.shared.windowCoordinator.openSvnRepoBrowser(
                        repoPath: validRepoPath,
                        initialURL: targetURL,
                        revision: activeRev,
                        forceNewWindow: true
                    )
                }
                if let parent = treeNode?.parentNode {
                    Button(L("Edit Parent svn:externals…", "编辑上级 svn:externals…")) {
                        AppContainer.shared.windowCoordinator.openSvnProperties(
                            repoPath: validRepoPath,
                            target: parent.remoteURL,
                            isRemoteURL: true,
                            onModified: {
                                refreshTreeTarget(url: parent.remoteURL, node: parent)
                            }
                        )
                    }
                }
            }
        } else if let entry = clickedEntry {
            Button(L("Open / Extract File…", "打开 / 提取文件…")) {
                extractAndOpen(entry)
            }
            Button(L("Save Revision As…", "另存文件至…")) {
                saveFileAs(entry)
            }
        }

        Divider()

        Button(L("Show Log", "显示日志")) {
            AppContainer.shared.windowCoordinator.openSvnLog(repoPath: validRepoPath, target: targetURL)
        }

        Button(L("Merge into This Path (No Checkout)…", "合并到此路径（免签出）…")) {
            let preSource = (markedURL != nil && SvnURLHelper.trimTrailingSlash(markedURL!) != SvnURLHelper.trimTrailingSlash(targetURL))
                ? markedURL!
                : ""
            AppContainer.shared.windowCoordinator.openSvnRemoteMerge(
                repoPath: validRepoPath,
                initialSourceURL: preSource,
                initialTargetURL: targetURL,
                lockTarget: true,
                onCommitted: { refreshTreeTarget(url: targetURL, node: treeNode) }
            )
        }

        Button(L("Mark as Compare / Merge Source", "标记为对比 / 合并来源")) {
            markedURL = targetURL
        }

        if multiTargetURLs.count == 2 {
            Button(L("Compare Two Selected URLs…", "对比所选两项…")) {
                AppContainer.shared.windowCoordinator.openSvnCompareURLs(
                    repoPath: validRepoPath,
                    url1: multiTargetURLs[0],
                    rev1: activeRev,
                    url2: multiTargetURLs[1],
                    rev2: activeRev
                )
            }
        } else if let marked = markedURL,
                  SvnURLHelper.trimTrailingSlash(marked) != SvnURLHelper.trimTrailingSlash(targetURL) {
            Button(String(format: L("Compare with \"%@\"…", "与「%@」对比…"), SvnURLHelper.displayName(of: marked))) {
                AppContainer.shared.windowCoordinator.openSvnCompareURLs(
                    repoPath: validRepoPath,
                    url1: marked,
                    rev1: activeRev,
                    url2: targetURL,
                    rev2: activeRev
                )
            }
        }

        Divider()

        Button(L("Properties (Externals, Ignore…)…", "属性 (Externals, Ignore…)…")) {
            AppContainer.shared.windowCoordinator.openSvnProperties(
                repoPath: validRepoPath,
                target: targetURL,
                isRemoteURL: true,
                onModified: { refreshTreeTarget(url: targetURL, node: treeNode) }
            )
        }
        Button(L("SVN Info…", "SVN 信息…")) {
            AppContainer.shared.windowCoordinator.openSvnInfo(repoPath: validRepoPath, target: targetURL, isRemoteURL: true)
        }
        if !isDirectory {
            Button(L("Blame…", "追溯…")) {
                AppContainer.shared.windowCoordinator.openBlameResult(
                    repoPath: validRepoPath ?? "",
                    filePath: targetURL,
                    revision: activeRev,
                    ignoreWhitespace: false,
                    hideAuthorAndDate: false,
                    vcsType: .svn
                )
            }
        }

        Divider()

        if isDirectory {
            Button(L("New Folder Here…", "在此新建文件夹…")) {
                promptMode = .mkdir(parentURL: SvnURLHelper.trimTrailingSlash(targetURL))
            }
            Button(L("Upload File Here…", "上传文件到此目录…")) {
                promptUploadFile(to: targetURL)
            }
        }
        Button(L("Branch / Tag…", "创建分支 / 标签…")) {
            AppContainer.shared.windowCoordinator.openSvnBranchTag(
                repoPath: validRepoPath,
                initialSourceURL: targetURL,
                initialRepoRootURL: menuRepoRoot,
                initialRevision: activeRev,
                onCompleted: { reloadActiveDirectory() }
            )
        }
        Button(L("Copy to…", "拷贝到…")) {
            promptMode = .copyOrMove(sourceURL: targetURL, isMove: false)
        }
        Button(L("Move / Rename…", "移动 / 重命名…")) {
            promptMode = .copyOrMove(sourceURL: targetURL, isMove: true)
        }
        Button(multiTargetURLs.count > 1
               ? String(format: L("Delete %d Items…", "删除所选 %d 项…"), multiTargetURLs.count)
               : L("Delete…", "删除…")) {
            promptMode = .delete(urls: multiTargetURLs)
        }
        if !isDirectory {
            Button(L("Break Lock…", "强制解锁…")) {
                breakRemoteLock(urls: multiTargetURLs)
            }
        }

        Divider()

        Button(L("Checkout…", "签出…")) {
            AppContainer.shared.windowCoordinator.openSvnCheckout(initialURL: targetURL)
        }
        Button(L("Export…", "导出…")) {
            AppContainer.shared.windowCoordinator.openSvnExport(source: targetURL, repoPath: validRepoPath, revision: activeRev)
        }
        Button(multiTargetURLs.count > 1 ? L("Copy Selected URLs", "拷贝所选 URL") : L("Copy URL", "拷贝 URL")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(multiTargetURLs.joined(separator: "\n"), forType: .string)
        }
        Button(L("Refresh", "刷新")) {
            refreshTreeTarget(url: targetURL, node: treeNode)
        }
    }

    private func sortTreeEntries(_ list: [VcsTreeEntry]) -> [VcsTreeEntry] {
        list.sorted {
            if $0.kind != $1.kind { return $0.kind == .tree }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    private var selectedEntries: [VcsTreeEntry] {
        entries.filter { selectedEntryIDs.contains($0.id) }
    }

    private var singleSelectedEntry: VcsTreeEntry? {
        selectedEntries.count == 1 ? selectedEntries.first : nil
    }

    private var activeDirectoryURL: String {
        selectedNode?.remoteURL ?? currentURL
    }

    private var selectedURLOrCurrent: String {
        if let single = singleSelectedEntry {
            return urlForEntry(single)
        }
        return activeDirectoryURL
    }

    private func resolvedTargetURLs(clickedEntry: VcsTreeEntry) -> [String] {
        if selectedEntryIDs.contains(clickedEntry.id) && selectedEntries.count > 1 {
            return selectedEntries.map { urlForEntry($0) }
        }
        return [urlForEntry(clickedEntry)]
    }

    private var effectiveRevision: String {
        if let pinned = selectedNode?.pinnedRevision, !pinned.isEmpty {
            return pinned
        }
        let trimmed = revision.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "HEAD" : trimmed
    }

    private var rootTreeNode: SvnBrowserTreeNode? {
        guard !effectiveRootURL.isEmpty else { return nil }
        return SvnBrowserTreeNode.root(url: effectiveRootURL, repoRootURL: effectiveRootURL)
    }

    private var effectiveRepoRootForSelected: String {
        if let nodeRoot = selectedNode?.repoRootURL, !nodeRoot.isEmpty {
            return nodeRoot
        }
        let key = SvnURLHelper.canonicalKey(activeDirectoryURL)
        if let cached = repoRootCache[key], !cached.isEmpty {
            return cached
        }
        return effectiveRootURL
    }

    private var canNavigateUp: Bool {
        if selectedNode?.parentNode != nil {
            return true
        }
        let cleanCur = SvnURLHelper.trimTrailingSlash(currentURL)
        guard !cleanCur.isEmpty else { return false }
        if !repoRootURL.isEmpty {
            let cleanRoot = SvnURLHelper.trimTrailingSlash(repoRootURL)
            if cleanCur.hasPrefix(cleanRoot) {
                return cleanCur.count > cleanRoot.count
            }
        }
        return SvnURLHelper.parentURL(of: cleanCur) != nil
    }

    private func navigateUp() {
        if let parent = selectedNode?.parentNode {
            navigateToNode(parent, expandTarget: false)
            return
        }
        guard let next = SvnURLHelper.parentURL(of: currentURL) else { return }
        submitURL(next)
    }

    private func urlForEntry(_ entry: VcsTreeEntry) -> String {
        SvnURLHelper.appendPathSegment(entry.name, to: activeDirectoryURL)
    }

    private var effectiveRootURL: String {
        let raw = repoRootURL.isEmpty ? currentURL : repoRootURL
        return SvnURLHelper.trimTrailingSlash(raw)
    }

    private var relativeBreadcrumbSegments: [String] {
        guard let rel = SvnURLHelper.relativePath(of: currentURL, under: effectiveRootURL), !rel.isEmpty else {
            return []
        }
        return rel.split(separator: "/").map(String.init)
    }

    private func mergedChildNodes(for node: SvnBrowserTreeNode) -> [SvnBrowserTreeNode] {
        let key = node.cacheKey(defaultRevision: revision)
        let folders = folderCache[key] ?? []
        let externals = externalCache[key] ?? []

        var result: [SvnBrowserTreeNode] = folders.map { entry in
            node.childFolder(named: entry.name)
        }

        var seenExternalKeys: [String: Int] = [:]
        for ext in externals {
            guard let resolved = ext.resolvedURL, !resolved.isEmpty else { continue }
            let cleanLocal = ext.entry.cleanedLocalPath.isEmpty
                ? SvnURLHelper.displayName(of: resolved)
                : ext.entry.cleanedLocalPath
            let dedupKey = "\(cleanLocal)::\(SvnURLHelper.canonicalKey(resolved))"
            let dupIndex = seenExternalKeys[dedupKey, default: 0]
            seenExternalKeys[dedupKey] = dupIndex + 1
            result.append(node.childExternal(entry: ext.entry, resolvedURL: resolved, duplicateIndex: dupIndex))
        }

        return result.sorted { a, b in
            let cmp = a.name.localizedCaseInsensitiveCompare(b.name)
            if cmp != .orderedSame {
                return cmp == .orderedAscending
            }
            if a.isExternal != b.isExternal {
                return !a.isExternal
            }
            return a.id < b.id
        }
    }

    private func handleTreeRowClick(_ node: SvnBrowserTreeNode) {
        guard selectedNode?.id != node.id else { return }
        selectedNode = node
        selectedEntryIDs = []
        entries = []
        externalEntries = []
        currentURL = node.remoteURL
        loadDirectory(for: node, allowRootDiscovery: false)
    }

    private func handleTreeRowDoubleClick(_ node: SvnBrowserTreeNode) {
        if selectedNode?.id != node.id {
            handleTreeRowClick(node)
        }
        let key = node.cacheKey(defaultRevision: revision)
        let isKnownLeaf = folderCache[key] != nil && externalCache[key] != nil && mergedChildNodes(for: node).isEmpty
        guard !isKnownLeaf else { return }
        toggleExpandNode(node)
    }

    private func toggleExpandNode(_ node: SvnBrowserTreeNode) {
        if expandedNodeIDs.contains(node.id) {
            expandedNodeIDs.remove(node.id)
        } else {
            expandedNodeIDs.insert(node.id)
            let key = node.cacheKey(defaultRevision: revision)
            if folderCache[key] == nil || externalCache[key] == nil {
                loadTreeChildren(for: node)
            }
        }
    }

    private func navigateToNode(_ node: SvnBrowserTreeNode, expandTarget: Bool = true) {
        if selectedNode?.id != node.id || SvnURLHelper.canonicalKey(currentURL) != SvnURLHelper.canonicalKey(node.remoteURL) {
            selectedEntryIDs = []
            entries = []
            externalEntries = []
        }
        selectedNode = node
        currentURL = node.remoteURL

        for crumb in node.breadcrumbs.dropLast() {
            expandedNodeIDs.insert(crumb.id)
        }
        if expandTarget {
            expandedNodeIDs.insert(node.id)
        }

        loadDirectory(for: node, allowRootDiscovery: false)
    }

    private func openExternalEntryInTree(_ ext: SvnExternalDisplayItem) {
        guard let resolved = ext.resolvedURL else { return }
        if let active = selectedNode {
            let cleanLocal = ext.entry.cleanedLocalPath.isEmpty
                ? SvnURLHelper.displayName(of: resolved)
                : ext.entry.cleanedLocalPath
            let extNode = mergedChildNodes(for: active).first(where: {
                $0.isExternal &&
                $0.name == cleanLocal &&
                SvnURLHelper.canonicalKey($0.remoteURL) == SvnURLHelper.canonicalKey(resolved)
            }) ?? active.childExternal(entry: ext.entry, resolvedURL: resolved)
            navigateToNode(extNode, expandTarget: true)
        } else {
            let rev = ext.entry.effectivePinnedRevision ?? revision
            if !rev.isEmpty {
                revision = rev
            }
            switchToRootURL(resolved)
        }
    }

    private func switchToRootURL(_ url: String) {
        let clean = SvnURLHelper.trimTrailingSlash(url)
        guard !clean.isEmpty else { return }
        repoRootURL = ""
        selectedNode = nil
        selectedEntryIDs = []
        entries = []
        externalEntries = []
        folderCache = [:]
        externalCache = [:]
        repoRootCache = [:]
        let rootNode = SvnBrowserTreeNode.root(url: clean)
        selectedNode = rootNode
        expandedNodeIDs = [rootNode.id]
        currentURL = clean
        let trimmedRev = revision.trimmingCharacters(in: .whitespacesAndNewlines)
        lastLoadedRevision = trimmedRev.isEmpty ? "HEAD" : trimmedRev
        loadDirectory(for: rootNode, allowRootDiscovery: true)
    }

    private func submitURL(_ rawURL: String) {
        currentURL = SvnURLHelper.trimTrailingSlash(rawURL)
        submitURLBar()
    }

    private func submitURLBar() {
        let typedURL = SvnURLHelper.trimTrailingSlash(currentURL)
        guard !typedURL.isEmpty else { return }
        let trimmedRev = revision.trimmingCharacters(in: .whitespacesAndNewlines)
        let typedRev = trimmedRev.isEmpty ? "HEAD" : trimmedRev

        if typedRev != lastLoadedRevision {
            lastLoadedRevision = typedRev
            folderCache = [:]
            externalCache = [:]
        }

        if let active = selectedNode,
           SvnURLHelper.canonicalKey(typedURL) == SvnURLHelper.canonicalKey(active.remoteURL) {
            invalidateCache(for: active.remoteURL)
            loadDirectory(for: active, allowRootDiscovery: false)
        } else if !repoRootURL.isEmpty,
                  SvnURLHelper.relativePath(of: typedURL, under: repoRootURL) != nil {
            let canonical = SvnBrowserTreeNode.canonicalNode(forURL: typedURL, underRoot: repoRootURL)
            navigateToNode(canonical, expandTarget: true)
            loadAncestorFoldersIfNeeded(for: canonical)
        } else {
            switchToRootURL(typedURL)
        }
    }

    private func reloadActiveDirectory(invalidateCache shouldInvalidate: Bool = true) {
        if let active = selectedNode {
            if shouldInvalidate {
                invalidateCache(for: active.remoteURL)
            }
            loadDirectory(for: active, allowRootDiscovery: false)
        } else {
            if shouldInvalidate {
                invalidateCache(for: currentURL)
            }
            submitURLBar()
        }
    }

    private func refreshTreeTarget(url: String, node: SvnBrowserTreeNode?) {
        let matchingExpanded = expandedNodes(matchingURL: url)
        invalidateCache(for: url)
        if let node, selectedNode?.id == node.id {
            loadDirectory(for: node, allowRootDiscovery: false)
        } else if node == nil && SvnURLHelper.canonicalKey(url) == SvnURLHelper.canonicalKey(activeDirectoryURL) {
            reloadActiveDirectory(invalidateCache: false)
        } else if let node {
            loadTreeChildren(for: node, forceReload: true)
        }
        for expNode in matchingExpanded where expNode.id != node?.id && expNode.id != selectedNode?.id {
            loadTreeChildren(for: expNode, forceReload: true)
        }
    }

    private func handleSheetOperationCompleted(for mode: BrowserPromptMode) {
        switch mode {
        case .mkdir(let parentURL), .uploadFile(_, let parentURL):
            refreshTreeTarget(url: parentURL, node: nil)
            if SvnURLHelper.canonicalKey(parentURL) != SvnURLHelper.canonicalKey(activeDirectoryURL) {
                reloadActiveDirectory(invalidateCache: true)
            }
        case .copyOrMove(let sourceURL, _):
            if let srcParent = SvnURLHelper.parentURL(of: sourceURL) {
                refreshTreeTarget(url: srcParent, node: nil)
            }
            reloadActiveDirectory(invalidateCache: true)
        case .delete(let urls):
            let parents = Set(urls.compactMap { SvnURLHelper.parentURL(of: $0) })
            for parent in parents {
                refreshTreeTarget(url: parent, node: nil)
            }
            reloadActiveDirectory(invalidateCache: true)
        }
    }

    private func expandedNodes(matchingURL url: String) -> [SvnBrowserTreeNode] {
        guard let root = rootTreeNode else { return [] }
        let targetKey = SvnURLHelper.canonicalKey(url)
        var matches: [SvnBrowserTreeNode] = []
        var stack: [(node: SvnBrowserTreeNode, depth: Int)] = [(root, 0)]
        while let current = stack.popLast() {
            if SvnURLHelper.canonicalKey(current.node.remoteURL) == targetKey {
                matches.append(current.node)
            }
            guard expandedNodeIDs.contains(current.node.id), current.depth < 40 else { continue }
            for child in mergedChildNodes(for: current.node) {
                stack.append((child, current.depth + 1))
            }
        }
        return matches
    }

    private func invalidateCache(for url: String) {
        let prefix = "\(SvnURLHelper.canonicalKey(url))@@"
        folderCache = folderCache.filter { !$0.key.hasPrefix(prefix) }
        externalCache = externalCache.filter { !$0.key.hasPrefix(prefix) }
    }

    private func beginTreeLoading(_ key: String) {
        loadingTreeCounts[key, default: 0] += 1
        loadingTreeKeys.insert(key)
    }

    private func endTreeLoading(_ key: String) {
        let next = max(0, (loadingTreeCounts[key] ?? 1) - 1)
        if next == 0 {
            loadingTreeCounts.removeValue(forKey: key)
            loadingTreeKeys.remove(key)
        } else {
            loadingTreeCounts[key] = next
        }
    }

    private func parseExternals(
        from props: [SvnPropertyEntry]?,
        folderURL: String,
        repoRoot: String?
    ) -> [SvnExternalDisplayItem] {
        guard let extVal = props?.first(where: { $0.name == "svn:externals" })?.value else {
            return []
        }
        let parsed = SvnExternalsParser.parse(extVal).entries
        return parsed.map { entry in
            SvnExternalDisplayItem(
                entry: entry,
                resolvedURL: SvnURLHelper.resolveExternalURL(entry.url, folderURL: folderURL, repoRootURL: repoRoot)
            )
        }
    }

    private func loadTreeChildren(for node: SvnBrowserTreeNode, forceReload: Bool = false) {
        let key = node.cacheKey(defaultRevision: revision)
        if !forceReload && (loadingTreeKeys.contains(key) || (folderCache[key] != nil && externalCache[key] != nil)) {
            return
        }

        let target = SvnURLHelper.trimTrailingSlash(node.remoteURL)
        guard !target.isEmpty else { return }
        let revRaw = node.pinnedRevision ?? revision
        let trimmedRev = revRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let rev: String? = trimmedRev.isEmpty ? nil : trimmedRev
        let targetCanon = SvnURLHelper.canonicalKey(target)
        let knownRoot = node.repoRootURL ?? repoRootCache[targetCanon]

        beginTreeLoading(key)
        Task {
            defer { endTreeLoading(key) }
            if let res = try? await AppContainer.shared.runSvnInteractive(repoPath: validRepoPath, targetURL: target) { env, auth in
                async let listTask = AppContainer.shared.svnProvider.listURL(target, revision: rev, environment: env, auth: auth)
                async let propsTask: [SvnPropertyEntry]? = try? await AppContainer.shared.svnProvider.listProperties(
                    repoPath: nil,
                    target: target,
                    revision: rev,
                    environment: env,
                    auth: auth
                )
                async let infoTask: SvnInfoResult? = (knownRoot == nil)
                    ? (try? await AppContainer.shared.svnProvider.info(target: target, revision: rev, environment: env, auth: auth))
                    : nil
                let (listed, props, info) = try await (listTask, propsTask, infoTask)
                return (listed, props, info)
            } {
                var rootForExternals = knownRoot
                if let info = res.2, !info.repositoryRoot.isEmpty {
                    let discovered = SvnURLHelper.trimTrailingSlash(info.repositoryRoot)
                    self.repoRootCache[targetCanon] = discovered
                    rootForExternals = discovered
                } else if rootForExternals == nil, !self.repoRootURL.isEmpty,
                          SvnURLHelper.relativePath(of: target, under: self.repoRootURL) != nil {
                    rootForExternals = SvnURLHelper.trimTrailingSlash(self.repoRootURL)
                }

                self.folderCache[key] = res.0.filter { $0.kind == .tree }.sorted {
                    $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                }
                self.externalCache[key] = parseExternals(from: res.1, folderURL: target, repoRoot: rootForExternals)
            }
        }
    }

    private func loadAncestorFoldersIfNeeded(for node: SvnBrowserTreeNode) {
        let crumbs = node.breadcrumbs
        guard crumbs.count > 1 else { return }
        for idx in 0..<(crumbs.count - 1) {
            if let ancestor = SvnBrowserTreeNode.fromBreadcrumbs(Array(crumbs[0...idx])) {
                let key = ancestor.cacheKey(defaultRevision: revision)
                if folderCache[key] == nil || externalCache[key] == nil {
                    loadTreeChildren(for: ancestor)
                }
            }
        }
    }

    private func initializeAndLoad() {
        revision = initialRevision
        let trimmedInitRev = initialRevision.trimmingCharacters(in: .whitespacesAndNewlines)
        lastLoadedRevision = trimmedInitRev.isEmpty ? "HEAD" : trimmedInitRev
        recentURLs = AppContainer.shared.recentHistoryStore.load().svnRepoURLs
        loadLocalRepositoryURLs()

        if !initialURL.isEmpty {
            let clean = SvnURLHelper.trimTrailingSlash(initialURL)
            let initialNode = SvnBrowserTreeNode.root(url: clean)
            currentURL = clean
            selectedNode = initialNode
            expandedNodeIDs = [initialNode.id]
            loadDirectory(for: initialNode, allowRootDiscovery: true)
            return
        }
        guard let validRepoPath else { return }
        Task {
            if let info = try? await AppContainer.shared.svnProvider.info(target: validRepoPath, workingDirectory: validRepoPath) {
                let cleanURL = SvnURLHelper.trimTrailingSlash(info.url)
                let cleanRoot = SvnURLHelper.trimTrailingSlash(info.repositoryRoot)
                self.repoRootURL = cleanRoot
                let canonical = SvnBrowserTreeNode.canonicalNode(
                    forURL: cleanURL,
                    underRoot: cleanRoot.isEmpty ? cleanURL : cleanRoot
                )
                self.selectedNode = canonical
                self.currentURL = canonical.remoteURL
                self.expandedNodeIDs = Set(canonical.breadcrumbs.map(\.id))
                loadDirectory(for: canonical, allowRootDiscovery: false, loadAncestorsAfter: true)
            }
        }
    }

    private func loadLocalRepositoryURLs() {
        let svnRepos = AppContainer.shared.repositoryManager.currentConfigSnapshot().repositories
            .filter { $0.vcsType == .svn }
        Task {
            var list: [(String, String)] = []
            for repo in svnRepos {
                if let info = try? await AppContainer.shared.svnProvider.info(target: repo.path, workingDirectory: repo.path) {
                    list.append((repo.name, info.url))
                }
            }
            self.localRepoURLs = list
        }
    }

    private func loadDirectory(
        for node: SvnBrowserTreeNode,
        allowRootDiscovery: Bool,
        loadAncestorsAfter: Bool = false
    ) {
        let target = SvnURLHelper.trimTrailingSlash(node.remoteURL)
        guard !target.isEmpty else { return }
        loadTask?.cancel()
        isLoading = true
        let key = node.cacheKey(defaultRevision: revision)
        beginTreeLoading(key)
        let revRaw = node.pinnedRevision ?? revision
        let trimmedRev = revRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let rev: String? = trimmedRev.isEmpty ? nil : trimmedRev
        let currentRoot = SvnURLHelper.trimTrailingSlash(repoRootURL)
        let targetCanon = SvnURLHelper.canonicalKey(target)
        let cachedNodeRoot = node.repoRootURL ?? repoRootCache[targetCanon]
        let needsInfo = (allowRootDiscovery && (currentRoot.isEmpty || SvnURLHelper.relativePath(of: target, under: currentRoot) == nil))
            || (!allowRootDiscovery && cachedNodeRoot == nil)

        loadTask = Task {
            defer {
                endTreeLoading(key)
                if !Task.isCancelled { isLoading = false }
            }
            do {
                let res = try await AppContainer.shared.runSvnInteractive(repoPath: validRepoPath, targetURL: target) { env, auth in
                    async let listTask = AppContainer.shared.svnProvider.listURL(target, revision: rev, environment: env, auth: auth)
                    async let infoTask: SvnInfoResult? = needsInfo
                        ? (try? await AppContainer.shared.svnProvider.info(target: target, revision: rev, environment: env, auth: auth))
                        : nil
                    async let propsTask: [SvnPropertyEntry]? = try? await AppContainer.shared.svnProvider.listProperties(
                        repoPath: nil,
                        target: target,
                        revision: rev,
                        environment: env,
                        auth: auth
                    )
                    let (listed, resolvedInfo, props) = try await (listTask, infoTask, propsTask)
                    return (listed, resolvedInfo, props)
                }

                let isStillActive = allowRootDiscovery
                    ? (SvnURLHelper.canonicalKey(currentURL) == targetCanon)
                    : (selectedNode?.id == node.id)
                guard !Task.isCancelled, isStillActive else { return }

                var resolvedNode = node
                var rootForExternals = cachedNodeRoot
                var shouldLoadAncestors = loadAncestorsAfter

                if allowRootDiscovery {
                    if let resolvedInfo = res.1, !resolvedInfo.repositoryRoot.isEmpty {
                        let nextRoot = SvnURLHelper.trimTrailingSlash(resolvedInfo.repositoryRoot)
                        if SvnURLHelper.canonicalKey(self.repoRootURL) != SvnURLHelper.canonicalKey(nextRoot) {
                            self.repoRootURL = nextRoot
                            self.folderCache = [:]
                            self.externalCache = [:]
                            self.repoRootCache = [:]
                        }
                        let canonical = SvnBrowserTreeNode.canonicalNode(forURL: target, underRoot: nextRoot)
                        self.selectedNode = canonical
                        self.expandedNodeIDs.formUnion(canonical.breadcrumbs.map(\.id))
                        resolvedNode = canonical
                        rootForExternals = nextRoot
                        shouldLoadAncestors = true
                    } else if self.selectedNode == nil {
                        let fallback = SvnBrowserTreeNode.root(url: target)
                        self.selectedNode = fallback
                        self.expandedNodeIDs.insert(fallback.id)
                        resolvedNode = fallback
                    }
                } else if let resolvedInfo = res.1, !resolvedInfo.repositoryRoot.isEmpty {
                    let discovered = SvnURLHelper.trimTrailingSlash(resolvedInfo.repositoryRoot)
                    self.repoRootCache[targetCanon] = discovered
                    rootForExternals = discovered
                }

                if rootForExternals == nil, !self.repoRootURL.isEmpty,
                   SvnURLHelper.relativePath(of: target, under: self.repoRootURL) != nil {
                    rootForExternals = SvnURLHelper.trimTrailingSlash(self.repoRootURL)
                }

                AppContainer.shared.recentHistoryStore.recordSvnRepoURL(target)
                self.recentURLs = AppContainer.shared.recentHistoryStore.load().svnRepoURLs

                let sorted = sortTreeEntries(res.0)
                let resolvedKey = resolvedNode.cacheKey(defaultRevision: revision)
                self.entries = sorted
                self.folderCache[resolvedKey] = sorted.filter { $0.kind == .tree }

                let exts = parseExternals(from: res.2, folderURL: target, repoRoot: rootForExternals)
                self.externalEntries = exts
                self.externalCache[resolvedKey] = exts

                if shouldLoadAncestors {
                    loadAncestorFoldersIfNeeded(for: resolvedNode)
                }
            } catch {
                if !Task.isCancelled {
                    AlertHelper.showError(error)
                }
            }
        }
    }

    private func extractAndOpen(_ entry: VcsTreeEntry) {
        let remoteURL = urlForEntry(entry)
        let rev = effectiveRevision
        Task {
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString.prefix(6))-\(entry.name)")
            do {
                try await AppContainer.shared.runSvnInteractive(repoPath: validRepoPath, targetURL: remoteURL) { env, auth in
                    try await AppContainer.shared.svnProvider.extractFile(
                        repoPath: validRepoPath ?? "",
                        path: remoteURL,
                        revision: rev,
                        to: temp.path,
                        environment: env,
                        auth: auth
                    )
                }
                NSWorkspace.shared.open(temp)
            } catch {
                AlertHelper.showError(error)
            }
        }
    }

    private func saveFileAs(_ entry: VcsTreeEntry) {
        let remoteURL = urlForEntry(entry)
        let rev = effectiveRevision
        guard let dest = AlertHelper.saveFile(title: L("Save File As", "保存文件至"), defaultName: entry.name) else { return }
        Task {
            do {
                try await AppContainer.shared.runSvnInteractive(repoPath: validRepoPath, targetURL: remoteURL) { env, auth in
                    try await AppContainer.shared.svnProvider.extractFile(
                        repoPath: validRepoPath ?? "",
                        path: remoteURL,
                        revision: rev,
                        to: dest.path,
                        environment: env,
                        auth: auth
                    )
                }
            } catch {
                AlertHelper.showError(error)
            }
        }
    }

    private func promptUploadFile(to destinationDirURL: String) {
        guard !destinationDirURL.isEmpty,
              let fileURL = AlertHelper.pickFile(title: L("Select File to Upload to SVN", "选择要上传到 SVN 的文件")) else {
            return
        }
        promptMode = .uploadFile(localFile: fileURL, destinationDirURL: destinationDirURL)
    }

    private func breakRemoteLock(urls: [String]) {
        guard !urls.isEmpty else { return }
        guard AlertHelper.confirm(
            title: L("Break Lock", "强制解锁"),
            message: String(format: L("Forcefully break server lock on %d item(s)?", "确定强制解除服务器上的 %d 个锁吗？"), urls.count)
        ) else { return }
        Task {
            do {
                _ = try await AppContainer.shared.runSvnInteractive(repoPath: validRepoPath, targetURL: urls.first) { env, auth in
                    try await AppContainer.shared.svnProvider.remoteUnlock(
                        urls: urls,
                        force: true,
                        environment: env,
                        auth: auth
                    )
                }
                reloadActiveDirectory()
            } catch {
                AlertHelper.showError(error)
            }
        }
    }
}

private struct SvnRepoBrowserRowView: View, Equatable {
    let entry: VcsTreeEntry

    var body: some View {
        HStack(spacing: 8) {
            FileTypeIconView(path: entry.name, isDirectory: entry.kind == .tree)
            Text(entry.name)
                .font(.system(size: 12.5))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(entry.objectHash)
                .font(.caption.monospacedDigit())
                .foregroundColor(.secondary)
                .frame(width: 72, alignment: .trailing)
            Text(entry.size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "")
                .font(.caption.monospacedDigit())
                .foregroundColor(.secondary)
                .frame(width: 80, alignment: .trailing)
        }
    }
}

private struct SvnExternalFolderIcon: View {
    let isExpanded: Bool
    var size: CGFloat = 12

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Image(systemName: isExpanded ? "folder.fill" : "folder")
                .font(.system(size: size))
                .foregroundColor(.green)

            Image(systemName: "arrow.up.right")
                .font(.system(size: max(5.5, size * 0.45), weight: .bold))
                .foregroundColor(.white)
                .padding(1.5)
                .background(
                    Circle()
                        .fill(Color.green)
                        .overlay(
                            Circle()
                                .stroke(Color(nsColor: .controlBackgroundColor), lineWidth: 1)
                        )
                )
                .offset(x: 2, y: 2)
        }
        .frame(width: size + 4, height: size + 2)
    }
}

private struct SvnFolderTreeRow<MenuContent: View>: View {
    let node: SvnBrowserTreeNode
    let depth: Int
    let selectedNodeID: String?
    let expandedNodeIDs: Set<String>
    let folderCache: [String: [VcsTreeEntry]]
    let externalCache: [String: [SvnExternalDisplayItem]]
    let loadingTreeKeys: Set<String>
    let defaultRevision: String
    let childrenProvider: (SvnBrowserTreeNode) -> [SvnBrowserTreeNode]
    let onRowClick: (SvnBrowserTreeNode) -> Void
    let onRowDoubleClick: (SvnBrowserTreeNode) -> Void
    let onToggleExpand: (SvnBrowserTreeNode) -> Void
    @ViewBuilder let contextMenuBuilder: (_ node: SvnBrowserTreeNode) -> MenuContent

    var body: some View {
        let isSelected = selectedNodeID == node.id
        let isExpanded = expandedNodeIDs.contains(node.id)
        let key = node.cacheKey(defaultRevision: defaultRevision)
        let isLoading = loadingTreeKeys.contains(key)
        let hasCachedChildren = folderCache[key] != nil && externalCache[key] != nil
        let children = childrenProvider(node)
        let isKnownLeaf = hasCachedChildren && children.isEmpty

        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 0) {
                Color.clear
                    .frame(width: CGFloat(depth) * 14 + 4, height: 22)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        onRowClick(node)
                    }
                    .onListRowDoubleClick {
                        onRowDoubleClick(node)
                    }

                Group {
                    if isLoading {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.55)
                            .frame(width: 16, height: 22)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                onRowClick(node)
                            }
                            .onListRowDoubleClick {
                                onRowDoubleClick(node)
                            }
                    } else if isKnownLeaf {
                        Color.clear
                            .frame(width: 16, height: 22)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                onRowClick(node)
                            }
                            .onListRowDoubleClick {
                                onRowDoubleClick(node)
                            }
                    } else {
                        Button {
                            onToggleExpand(node)
                        } label: {
                            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundColor(.secondary)
                                .frame(width: 16, height: 22)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }

                HStack(spacing: 4) {
                    if node.isExternal {
                        SvnExternalFolderIcon(isExpanded: isExpanded, size: 12)
                    } else {
                        Image(systemName: isExpanded ? "folder.fill" : "folder")
                            .font(.system(size: 12))
                            .foregroundColor(.accentColor)
                            .frame(width: 16, height: 14)
                    }

                    Text(node.name)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if node.isExternal, let pinned = node.pinnedRevision, !pinned.isEmpty {
                        let revTag = (pinned.hasPrefix("r") || pinned.hasPrefix("R")) ? pinned : "r\(pinned)"
                        Text("@\(revTag)")
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 0)
                }
                .padding(.leading, 2)
                .padding(.trailing, 6)
                .frame(minHeight: 22)
                .contentShape(Rectangle())
                .onTapGesture {
                    onRowClick(node)
                }
                .onListRowDoubleClick {
                    onRowDoubleClick(node)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
            )
            .help(tooltipText)
            .contextMenu {
                contextMenuBuilder(node)
            }

            if isExpanded && depth < 40 {
                ForEach(children) { child in
                    SvnFolderTreeRow(
                        node: child,
                        depth: depth + 1,
                        selectedNodeID: selectedNodeID,
                        expandedNodeIDs: expandedNodeIDs,
                        folderCache: folderCache,
                        externalCache: externalCache,
                        loadingTreeKeys: loadingTreeKeys,
                        defaultRevision: defaultRevision,
                        childrenProvider: childrenProvider,
                        onRowClick: onRowClick,
                        onRowDoubleClick: onRowDoubleClick,
                        onToggleExpand: onToggleExpand,
                        contextMenuBuilder: contextMenuBuilder
                    )
                }
            }
        }
    }

    private var tooltipText: String {
        guard node.isExternal else { return node.remoteURL }
        if let pinned = node.pinnedRevision, !pinned.isEmpty {
            let revTag = (pinned.hasPrefix("r") || pinned.hasPrefix("R")) ? pinned : "r\(pinned)"
            return "\(L("External", "外部引用")) → \(node.remoteURL) (\(revTag))"
        }
        return "\(L("External", "外部引用")) → \(node.remoteURL)"
    }
}

private struct SvnBrowserOperationSheet: View {
    let mode: SvnRepoBrowserWindowView.BrowserPromptMode
    let baseURL: String
    let repoPath: String?
    let onDone: () -> Void
    let onCancel: () -> Void

    @State private var inputValue: String = ""
    @State private var message: String = ""
    @State private var isBusy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(titleText).font(.headline)
            switch mode {
            case .delete(let urls):
                ScrollView {
                    Text(urls.joined(separator: "\n"))
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 110)
            case .uploadFile(let localFile, _):
                Text(L("Local file:", "本地文件：") + " \(localFile.path)")
                    .font(.caption.monospaced())
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                TextField(fieldLabel, text: $inputValue)
                    .textFieldStyle(.roundedBorder)
            default:
                TextField(fieldLabel, text: $inputValue)
                    .textFieldStyle(.roundedBorder)
            }

            TextField(L("Commit Message:", "提交信息："), text: $message)
                .textFieldStyle(.roundedBorder)

            HStack {
                Spacer()
                Button(L("Cancel", "取消"), action: onCancel)
                    .keyboardShortcut(.escape, modifiers: [])
                Button(L("Execute", "确定")) { execute() }
                    .buttonStyle(.borderedProminent)
                    .disabled(isBusy)
                    .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding()
        .frame(width: 500)
        .onAppear {
            switch mode {
            case .mkdir:
                inputValue = "NewFolder"
                message = "Create folder"
            case .copyOrMove(let src, let isMove):
                inputValue = src
                message = isMove ? "Move item" : "Copy item"
            case .delete(let urls):
                message = urls.count == 1 ? "Delete \(SvnURLHelper.displayName(of: urls[0]))" : "Delete \(urls.count) items"
            case .uploadFile(let file, let destDir):
                inputValue = SvnURLHelper.appendPathSegment(file.lastPathComponent, to: destDir)
                message = "Upload \(file.lastPathComponent)"
            }
        }
    }

    private var titleText: String {
        switch mode {
        case .mkdir: return L("Create Remote Folder", "新建远端目录")
        case .copyOrMove(_, let isMove): return isMove ? L("Remote Move / Rename", "远端移动 / 重命名") : L("Remote Copy", "远端拷贝")
        case .delete: return L("Delete Remote Item(s)", "删除远端项")
        case .uploadFile: return L("Upload File to SVN", "上传文件到远端仓库")
        }
    }

    private var fieldLabel: String {
        if case .mkdir = mode { return L("Folder Name:", "文件夹名称：") }
        return L("Destination URL:", "目标 URL：")
    }

    private var interactionTargetURL: String {
        switch mode {
        case .mkdir(let parentURL):
            return parentURL
        case .copyOrMove(let src, _):
            return src
        case .delete(let urls):
            return urls.first ?? baseURL
        case .uploadFile(_, let dir):
            return dir
        }
    }

    private func execute() {
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                _ = try await AppContainer.shared.runSvnInteractive(repoPath: repoPath, targetURL: interactionTargetURL) { env, auth in
                    switch mode {
                    case .mkdir(let parentURL):
                        let destURL = SvnURLHelper.appendPathSegment(inputValue, to: parentURL)
                        return try await AppContainer.shared.svnProvider.remoteMakeDirectory(
                            url: destURL,
                            message: message,
                            environment: env,
                            auth: auth
                        )
                    case .copyOrMove(let src, let isMove):
                        return try await AppContainer.shared.svnProvider.remoteCopyOrMove(
                            sourceURL: src,
                            destinationURL: inputValue,
                            isMove: isMove,
                            message: message,
                            environment: env,
                            auth: auth
                        )
                    case .delete(let urls):
                        return try await AppContainer.shared.svnProvider.remoteDelete(
                            urls: urls,
                            message: message,
                            environment: env,
                            auth: auth
                        )
                    case .uploadFile(let localFile, _):
                        return try await AppContainer.shared.svnProvider.remoteUploadFile(
                            localFilePath: localFile.path,
                            destinationURL: inputValue,
                            message: message,
                            environment: env,
                            auth: auth
                        )
                    }
                }
                onDone()
            } catch {
                AlertHelper.showError(error)
            }
        }
    }
}

// MARK: - SVN Branch / Tag

struct SvnBranchTagWindowView: View {
    let repoPath: String?
    var initialSourceURL: String? = nil
    var initialRepoRootURL: String? = nil
    var initialRevision: String = "HEAD"
    var windowKey: String? = nil
    var onCompleted: (() -> Void)? = nil

    @State private var currentURL: String = ""
    @State private var repoRootURL: String = ""
    @State private var destinationURL: String = ""
    @State private var sourceMode: Int = 0 // 0=HEAD, 1=WC, 2=Revision
    @State private var specificRevision: String = ""
    @State private var message: String = ""
    @State private var switchAfterCopy: Bool = false

    private var validRepoPath: String? {
        guard let repoPath else { return nil }
        let trimmed = repoPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !SvnURLHelper.isRemoteURL(trimmed) else { return nil }
        return trimmed
    }

    private var effectiveWindowKey: String {
        windowKey ?? "svn-branch-\(initialSourceURL ?? validRepoPath ?? "")"
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section(header: Text(L("Source", "拷贝源"))) {
                    TextField(L("Source URL:", "源 URL："), text: $currentURL)
                        .textFieldStyle(.roundedBorder)
                    Picker(L("Copy From:", "来源："), selection: $sourceMode) {
                        Text(L("HEAD revision in repository", "版本库最新修订 (HEAD)")).tag(0)
                        if validRepoPath != nil && initialSourceURL == nil {
                            Text(L("Working copy", "当前工作副本")).tag(1)
                        }
                        Text(L("Specific revision", "指定修订号")).tag(2)
                    }
                    if sourceMode == 2 {
                        TextField(L("Revision:", "修订号："), text: $specificRevision)
                            .textFieldStyle(.roundedBorder)
                    }
                }

                Section(header: Text(L("Destination URL", "目标分支/标签 URL"))) {
                    TextField("https://.../branches/feature-x", text: $destinationURL)
                        .textFieldStyle(.roundedBorder)
                    HStack(spacing: 8) {
                        Button("branches/") { setQuickPrefix("branches") }
                        Button("tags/") { setQuickPrefix("tags") }
                        Spacer()
                    }
                    .controlSize(.small)
                }

                Section(header: Text(L("Commit Message & Options", "提交信息与选项"))) {
                    TextField(L("Log message:", "提交备注："), text: $message)
                        .textFieldStyle(.roundedBorder)
                    if validRepoPath != nil && initialSourceURL == nil {
                        Toggle(L("Switch working copy to new branch / tag", "创建后切换工作副本到新分支 / 标签"), isOn: $switchAfterCopy)
                    }
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Spacer()
                Button(L("Cancel", "取消")) {
                    AppContainer.shared.windowCoordinator.closeWindow(key: effectiveWindowKey)
                }
                .keyboardShortcut(.escape, modifiers: [])
                Button(L("Create Branch / Tag", "创建分支 / 标签")) {
                    let src = (sourceMode == 1 && validRepoPath != nil) ? validRepoPath! : currentURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    let rev = sourceMode == 2 ? specificRevision : (sourceMode == 0 ? "HEAD" : nil)
                    let dest = destinationURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    let msg = message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Branch/Tag" : message
                    let doSwitch = switchAfterCopy && validRepoPath != nil
                    let localRepo = validRepoPath
                    let completion = onCompleted

                    AppContainer.shared.windowCoordinator.closeWindow(key: effectiveWindowKey)
                    AppContainer.shared.windowCoordinator.runTaskWithProgress(
                        title: L("SVN Branch / Tag", "SVN 分支 / 标签"),
                        repoPath: localRepo
                    ) { onLine in
                        let res = try await AppContainer.shared.runSvnInteractive(repoPath: localRepo, targetURL: dest) { env, auth in
                            let copyRes = try await AppContainer.shared.svnProvider.branchOrTag(
                                repoPath: localRepo,
                                source: src,
                                destinationURL: dest,
                                revision: rev,
                                message: msg,
                                makeParents: true,
                                environment: env,
                                auth: auth,
                                onOutputLine: { line, _ in onLine(line) }
                            )
                            if doSwitch, let localRepo {
                                _ = try await AppContainer.shared.svnProvider.switchBranch(
                                    repoPath: localRepo,
                                    url: dest,
                                    environment: env,
                                    auth: auth,
                                    onOutputLine: { line, _ in onLine(line) }
                                )
                            }
                            return copyRes
                        }
                        if let completion {
                            await MainActor.run { completion() }
                        }
                        return res
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(destinationURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || currentURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.return, modifiers: .command)
            }
            .padding()
        }
        .onAppear {
            if let initialSourceURL, !initialSourceURL.isEmpty {
                currentURL = initialSourceURL
                if !initialRevision.isEmpty && initialRevision.uppercased() != "HEAD" {
                    sourceMode = 2
                    specificRevision = initialRevision
                }
            }
            if let initialRepoRootURL, !initialRepoRootURL.isEmpty {
                repoRootURL = initialRepoRootURL
                if destinationURL.isEmpty {
                    let cleanRoot = SvnURLHelper.trimTrailingSlash(initialRepoRootURL)
                    destinationURL = "\(cleanRoot)/branches/"
                }
            }
            Task {
                let targetToQuery = !currentURL.isEmpty ? currentURL : (validRepoPath ?? "")
                guard !targetToQuery.isEmpty else { return }
                let isRemote = SvnURLHelper.isRemoteURL(targetToQuery)
                if let info = try? await AppContainer.shared.runSvnInteractive(
                    repoPath: validRepoPath,
                    targetURL: isRemote ? targetToQuery : nil
                ) { env, auth in
                    try await AppContainer.shared.svnProvider.info(
                        target: targetToQuery,
                        workingDirectory: isRemote ? nil : validRepoPath,
                        environment: env,
                        auth: auth
                    )
                } {
                    if self.currentURL.isEmpty {
                        self.currentURL = info.url
                    }
                    if self.repoRootURL.isEmpty {
                        self.repoRootURL = info.repositoryRoot
                    }
                    if self.destinationURL.isEmpty && !info.repositoryRoot.isEmpty {
                        let cleanRoot = SvnURLHelper.trimTrailingSlash(info.repositoryRoot)
                        self.destinationURL = "\(cleanRoot)/branches/"
                    }
                }
            }
        }
    }

    private func setQuickPrefix(_ sub: String) {
        let cleanRoot = SvnURLHelper.trimTrailingSlash(repoRootURL)
        guard !cleanRoot.isEmpty else { return }
        let srcName = SvnURLHelper.displayName(of: currentURL)
        if srcName.isEmpty || srcName == SvnURLHelper.displayName(of: cleanRoot) {
            destinationURL = "\(cleanRoot)/\(sub)/"
        } else {
            destinationURL = "\(cleanRoot)/\(sub)/\(srcName)"
        }
    }
}

// MARK: - SVN Switch

struct SvnSwitchWindowView: View {
    let repoPath: String

    @State private var targetURL: String = ""
    @State private var useHead: Bool = true
    @State private var revision: String = ""
    @State private var ignoreAncestry: Bool = false
    @State private var ignoreExternals: Bool = false
    @State private var force: Bool = false
    @State private var accept: SvnConflictAccept = .postpone

    var body: some View {
        VStack(spacing: 0) {
            Form {
                TextField(L("Switch to URL:", "切换到 URL："), text: $targetURL)
                    .textFieldStyle(.roundedBorder)
                Toggle(L("HEAD revision", "最新修订 (HEAD)"), isOn: $useHead)
                if !useHead {
                    TextField(L("Revision:", "修订号："), text: $revision)
                        .textFieldStyle(.roundedBorder)
                }
                Toggle(L("Ignore ancestry (--ignore-ancestry)", "忽略祖先关系 (--ignore-ancestry)"), isOn: $ignoreAncestry)
                Toggle(L("Ignore externals (--ignore-externals)", "忽略外部定义"), isOn: $ignoreExternals)
                Toggle(L("Force (--force)", "强制切换 (--force)"), isOn: $force)
                Picker(L("On Conflict:", "遇到冲突时："), selection: $accept) {
                    ForEach(SvnConflictAccept.allCases, id: \.self) { c in
                        Text(c.displayTitle).tag(c)
                    }
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Spacer()
                Button(L("Cancel", "取消")) {
                    AppContainer.shared.windowCoordinator.closeWindow(key: "svn-switch-\(repoPath)")
                }
                .keyboardShortcut(.escape, modifiers: [])
                Button(L("Switch", "切换")) {
                    let url = targetURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    let rev = useHead ? nil : revision
                    let ignAnc = ignoreAncestry
                    let ignExt = ignoreExternals
                    let f = force
                    let acc = accept

                    AppContainer.shared.windowCoordinator.closeWindow(key: "svn-switch-\(repoPath)")
                    AppContainer.shared.windowCoordinator.runTaskWithProgress(
                        title: L("SVN Switch", "SVN 切换"),
                        repoPath: repoPath
                    ) { onLine in
                        try await AppContainer.shared.runSvnInteractive(repoPath: repoPath, targetURL: url) { env, auth in
                            try await AppContainer.shared.svnProvider.switchBranch(
                                repoPath: repoPath,
                                url: url,
                                revision: rev,
                                ignoreAncestry: ignAnc,
                                ignoreExternals: ignExt,
                                force: f,
                                accept: acc,
                                environment: env,
                                auth: auth,
                                onOutputLine: { line, _ in onLine(line) }
                            )
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(targetURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.return, modifiers: .command)
            }
            .padding()
        }
        .onAppear {
            Task {
                if let info = try? await AppContainer.shared.svnProvider.info(target: repoPath, workingDirectory: repoPath) {
                    targetURL = info.url
                }
            }
        }
    }
}

// MARK: - SVN Merge Wizard

struct SvnMergeWindowView: View {
    let repoPath: String

    @State private var mode: SvnMergeMode = .range
    @State private var url1: String = ""
    @State private var url2: String = ""
    @State private var revRange: String = ""
    @State private var rev1: String = ""
    @State private var rev2: String = "HEAD"
    @State private var reverseMerge: Bool = false
    @State private var reintegrate: Bool = false
    @State private var recordOnly: Bool = false
    @State private var ignoreAncestry: Bool = false
    @State private var ignoreWhitespace: Bool = false
    @State private var force: Bool = false
    @State private var accept: SvnConflictAccept = .postpone

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Picker(L("Merge Mode:", "合并模式："), selection: $mode) {
                    Text(L("Merge a range of revisions", "合并一定范围的修订版本")).tag(SvnMergeMode.range)
                    Text(L("Merge two different trees", "合并两个不同的分支目录树")).tag(SvnMergeMode.twoTrees)
                }
                .pickerStyle(.radioGroup)

                if mode == .range {
                    Section(header: Text(L("Revision Range Merge", "修订范围配置"))) {
                        TextField(L("URL to merge from:", "合并源 URL："), text: $url1)
                            .textFieldStyle(.roundedBorder)
                        Toggle(L("Reintegrate branch (automatic merge)", "重整合分支（不填范围时自动合并整个分支）"), isOn: $reintegrate)
                        if !reintegrate {
                            TextField(L("Revision range (e.g. 10-20 or 12,15, empty=all):", "版本号范围（如 10:20 或 12,15，留空合并全部）："), text: $revRange)
                                .textFieldStyle(.roundedBorder)
                            Toggle(L("Reverse merge", "反向合并"), isOn: $reverseMerge)
                        }
                        Toggle(L("Only record mergeinfo (--record-only)", "仅记录合并信息 (--record-only)"), isOn: $recordOnly)
                    }
                } else {
                    Section(header: Text(L("Two Trees Configuration", "双向目录树对比"))) {
                        TextField(L("From URL:", "起始 URL："), text: $url1)
                            .textFieldStyle(.roundedBorder)
                        TextField(L("From Revision (e.g. HEAD or rev):", "起始版本："), text: $rev1)
                            .textFieldStyle(.roundedBorder)
                        TextField(L("To URL:", "目标 URL："), text: $url2)
                            .textFieldStyle(.roundedBorder)
                        TextField(L("To Revision (e.g. HEAD or rev):", "目标版本："), text: $rev2)
                            .textFieldStyle(.roundedBorder)
                    }
                }

                Section(header: Text(L("Merge Options", "合并选项"))) {
                    Toggle(L("Ignore ancestry (--ignore-ancestry)", "忽略祖先历史 (--ignore-ancestry)"), isOn: $ignoreAncestry)
                    Toggle(L("Ignore whitespace changes (-x -w)", "忽略空白符变更 (-x -w)"), isOn: $ignoreWhitespace)
                    Toggle(L("Force (--force)", "强制合并 (--force)"), isOn: $force)
                    Picker(L("On Conflict:", "冲突解决策略："), selection: $accept) {
                        ForEach(SvnConflictAccept.allCases, id: \.self) { c in
                            Text(c.displayTitle).tag(c)
                        }
                    }
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Button(L("Test Merge (--dry-run)", "模拟合并 (--dry-run)")) {
                    runMerge(dryRun: true)
                }
                .disabled(url1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Spacer()
                Button(L("Cancel", "取消")) {
                    AppContainer.shared.windowCoordinator.closeWindow(key: "svn-merge-\(repoPath)")
                }
                .keyboardShortcut(.escape, modifiers: [])
                Button(L("Merge", "执行合并")) {
                    runMerge(dryRun: false)
                }
                .buttonStyle(.borderedProminent)
                .disabled(url1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.return, modifiers: .command)
            }
            .padding()
        }
        .onAppear {
            Task {
                if let info = try? await AppContainer.shared.svnProvider.info(target: repoPath, workingDirectory: repoPath) {
                    if url1.isEmpty { url1 = info.url }
                    if url2.isEmpty { url2 = info.url }
                }
            }
        }
    }

    private func runMerge(dryRun: Bool) {
        let normalizedRange = revRange.replacingOccurrences(of: "-", with: ":")
        let opts = SvnMergeOptions(
            mode: mode,
            sourceURL1: url1.trimmingCharacters(in: .whitespacesAndNewlines),
            revision1: rev1,
            sourceURL2: url2.trimmingCharacters(in: .whitespacesAndNewlines),
            revision2: rev2,
            revisionRange: normalizedRange,
            reverseMerge: reverseMerge,
            reintegrate: reintegrate,
            dryRun: dryRun,
            recordOnly: recordOnly,
            ignoreAncestry: ignoreAncestry,
            force: force,
            ignoreWhitespace: ignoreWhitespace,
            accept: accept
        )
        if !dryRun {
            AppContainer.shared.windowCoordinator.closeWindow(key: "svn-merge-\(repoPath)")
        }
        AppContainer.shared.windowCoordinator.runTaskWithProgress(
            title: dryRun ? L("SVN Test Merge (--dry-run)", "SVN 模拟合并") : L("SVN Merge", "SVN 合并"),
            repoPath: dryRun ? nil : repoPath
        ) { onLine in
            try await AppContainer.shared.runSvnInteractive(repoPath: repoPath, targetURL: opts.sourceURL1) { env, auth in
                try await AppContainer.shared.svnProvider.merge(
                    repoPath: repoPath,
                    options: opts,
                    environment: env,
                    auth: auth,
                    onOutputLine: { line, _ in onLine(line) }
                )
            }
        }
    }
}

// MARK: - SVN Get Lock / Release Lock

struct SvnLockUnlockWindowView: View {
    let repoPath: String
    let targetPaths: [String]
    let isUnlock: Bool

    @State private var comment: String = ""
    @State private var force: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Text(String(format: L("Target items: %d", "已选择 %d 个目标"), max(1, targetPaths.count)))
                    .font(.headline)
                if !isUnlock {
                    TextField(L("Lock comment (optional):", "锁备注信息（可选）："), text: $comment)
                        .textFieldStyle(.roundedBorder)
                }
                Toggle(
                    isUnlock
                        ? L("Break locks owned by others (--force)", "强制破坏其他用户的锁 (--force)")
                        : L("Steal locks owned by others (--force)", "强行抢夺现有锁 (--force)"),
                    isOn: $force
                )
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Spacer()
                Button(L("Cancel", "取消")) {
                    AppContainer.shared.windowCoordinator.closeWindow(key: "svn-\(isUnlock ? "unlock" : "lock")-\(repoPath)")
                }
                .keyboardShortcut(.escape, modifiers: [])
                Button(isUnlock ? L("Release Lock", "释放锁") : L("Get Lock", "获取锁")) {
                    let f = force
                    let msg = comment
                    AppContainer.shared.windowCoordinator.closeWindow(key: "svn-\(isUnlock ? "unlock" : "lock")-\(repoPath)")
                    AppContainer.shared.windowCoordinator.runTaskWithProgress(
                        title: isUnlock ? L("SVN Release Lock", "SVN 释放锁") : L("SVN Get Lock", "SVN 获取锁"),
                        repoPath: repoPath
                    ) { onLine in
                        try await AppContainer.shared.runSvnInteractive(repoPath: repoPath) { env, auth in
                            if isUnlock {
                                return try await AppContainer.shared.svnProvider.unlock(
                                    repoPath: repoPath,
                                    paths: targetPaths,
                                    force: f,
                                    environment: env,
                                    auth: auth,
                                    onOutputLine: { line, _ in onLine(line) }
                                )
                            } else {
                                return try await AppContainer.shared.svnProvider.lock(
                                    repoPath: repoPath,
                                    paths: targetPaths,
                                    message: msg,
                                    force: f,
                                    environment: env,
                                    auth: auth,
                                    onOutputLine: { line, _ in onLine(line) }
                                )
                            }
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
            }
            .padding()
        }
    }
}

// MARK: - SVN Relocate & Import & Blame & Compare & Patches

struct SvnRelocateWindowView: View {
    let repoPath: String

    @State private var fromURL: String = ""
    @State private var toURL: String = ""

    var body: some View {
        VStack(spacing: 0) {
            Form {
                TextField(L("From URL (current):", "原仓库 URL："), text: $fromURL)
                    .textFieldStyle(.roundedBorder)
                TextField(L("To URL (new):", "新仓库 URL："), text: $toURL)
                    .textFieldStyle(.roundedBorder)
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Spacer()
                Button(L("Cancel", "取消")) {
                    AppContainer.shared.windowCoordinator.closeWindow(key: "svn-relocate-\(repoPath)")
                }
                .keyboardShortcut(.escape, modifiers: [])
                Button(L("Relocate", "重定位")) {
                    let from = fromURL
                    let to = toURL
                    AppContainer.shared.windowCoordinator.closeWindow(key: "svn-relocate-\(repoPath)")
                    AppContainer.shared.windowCoordinator.runTaskWithProgress(
                        title: L("SVN Relocate", "SVN 重定位"),
                        repoPath: repoPath
                    ) { onLine in
                        try await AppContainer.shared.runSvnInteractive(repoPath: repoPath, targetURL: to) { env, auth in
                            try await AppContainer.shared.svnProvider.relocate(
                                repoPath: repoPath,
                                fromURL: from,
                                toURL: to,
                                environment: env,
                                auth: auth,
                                onOutputLine: { line, _ in onLine(line) }
                            )
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(toURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.return, modifiers: .command)
            }
            .padding()
        }
        .onAppear {
            Task {
                if let info = try? await AppContainer.shared.svnProvider.info(target: repoPath, workingDirectory: repoPath) {
                    fromURL = info.url
                    toURL = info.url
                }
            }
        }
    }
}

struct SvnImportWindowView: View {
    let initialLocalPath: String

    @State private var localPath: String
    @State private var remoteURL: String = ""
    @State private var message: String = "Initial import"
    @State private var noIgnore: Bool = false
    @State private var noAutoProps: Bool = false
    @State private var recentURLs: [String] = []

    init(initialLocalPath: String) {
        self.initialLocalPath = initialLocalPath
        _localPath = State(initialValue: initialLocalPath)
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                HStack {
                    TextField(L("Local Folder:", "本地文件夹："), text: $localPath)
                        .textFieldStyle(.roundedBorder)
                    Button(L("Browse…", "浏览…")) {
                        if let u = AlertHelper.pickFolder(title: L("Select Folder to Import", "选择要导入的文件夹")) {
                            localPath = u.path
                        }
                    }
                }
                HStack {
                    TextField(L("Remote SVN URL:", "目标 SVN 地址："), text: $remoteURL)
                        .textFieldStyle(.roundedBorder)
                    if !recentURLs.isEmpty {
                        Picker("", selection: $remoteURL) {
                            Text(L("History…", "历史…")).tag("")
                            ForEach(recentURLs, id: \.self) { Text($0).tag($0) }
                        }
                        .labelsHidden()
                        .frame(width: 110)
                    }
                }
                TextField(L("Commit Message:", "提交备注："), text: $message)
                    .textFieldStyle(.roundedBorder)
                Toggle(L("Include ignored files (--no-ignore)", "包含忽略文件 (--no-ignore)"), isOn: $noIgnore)
                Toggle(L("Disable auto-props (--no-auto-props)", "禁用自动属性 (--no-auto-props)"), isOn: $noAutoProps)
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Spacer()
                Button(L("Cancel", "取消")) {
                    AppContainer.shared.windowCoordinator.closeWindow(key: "svn-import-\(initialLocalPath)")
                }
                .keyboardShortcut(.escape, modifiers: [])
                Button(L("Import", "导入")) {
                    let lp = localPath
                    let url = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    let msg = message
                    let ni = noIgnore
                    let nap = noAutoProps
                    AppContainer.shared.recentHistoryStore.recordSvnRepoURL(url)
                    AppContainer.shared.windowCoordinator.closeWindow(key: "svn-import-\(initialLocalPath)")
                    AppContainer.shared.windowCoordinator.runTaskWithProgress(
                        title: L("SVN Import", "SVN 导入"),
                        repoPath: nil
                    ) { onLine in
                        try await AppContainer.shared.runSvnInteractive(repoPath: nil, targetURL: url) { env, auth in
                            try await AppContainer.shared.svnProvider.importDirectory(
                                localPath: lp,
                                remoteURL: url,
                                message: msg,
                                noIgnore: ni,
                                noAutoProps: nap,
                                environment: env,
                                auth: auth,
                                onOutputLine: { line, _ in onLine(line) }
                            )
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(remoteURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.return, modifiers: .command)
            }
            .padding()
        }
        .onAppear { recentURLs = AppContainer.shared.recentHistoryStore.load().svnRepoURLs }
    }
}

struct SvnBlameDialogView: View {
    let repoPath: String
    let filePath: String
    var windowKey: String? = nil
    var remoteSession: RemoteSession? = nil

    @State private var revision: String = "HEAD"
    @State private var ignoreWhitespace: Bool = false
    @State private var hideAuthorAndDate: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            if let remoteSession {
                RemoteSessionBanner(session: remoteSession)
            }
            Form {
                Text(URL(fileURLWithPath: filePath).lastPathComponent)
                    .font(.headline)
                TextField(L("Revision or Range (e.g. HEAD or 1:HEAD):", "版本号或范围（如 HEAD 或 1:HEAD）："), text: $revision)
                    .textFieldStyle(.roundedBorder)
                Toggle(L("Ignore whitespace changes (-x -w)", "忽略空白字符 (-x -w)"), isOn: $ignoreWhitespace)
                Toggle(L("Hide author and timestamp", "隐藏作者和时间戳"), isOn: $hideAuthorAndDate)
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Spacer()
                Button(L("Cancel", "取消")) {
                    AppContainer.shared.windowCoordinator.closeWindow(key: windowKey ?? "blame-dlg-\(filePath)")
                }
                .keyboardShortcut(.escape, modifiers: [])
                Button(L("Blame", "追溯")) {
                    let rev = revision.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "HEAD" : revision
                    let iw = ignoreWhitespace
                    let hide = hideAuthorAndDate
                    AppContainer.shared.windowCoordinator.closeWindow(key: windowKey ?? "blame-dlg-\(filePath)")
                    AppContainer.shared.windowCoordinator.openBlameResult(
                        repoPath: repoPath,
                        filePath: filePath,
                        revision: rev,
                        ignoreWhitespace: iw,
                        hideAuthorAndDate: hide,
                        vcsType: .svn,
                        remoteSession: remoteSession
                    )
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
            }
            .padding()
        }
    }
}

struct SvnCompareRevisionsWindowView: View {
    let repoPath: String?
    var initialRev1: String = "1"
    var initialRev2: String = "HEAD"
    var initialURL1: String? = nil
    var initialURL2: String? = nil
    var remoteSession: RemoteSession? = nil

    @State private var url1: String
    @State private var url2: String
    @State private var rev1: String
    @State private var rev2: String
    @State private var isUrl1File: Bool = false
    @State private var changedPaths: [VcsChangedPath] = []
    @State private var selectedID: String?
    @State private var isLoading: Bool = false

    init(
        repoPath: String?,
        initialRev1: String = "1",
        initialRev2: String = "HEAD",
        url1: String? = nil,
        url2: String? = nil,
        remoteSession: RemoteSession? = nil
    ) {
        self.repoPath = repoPath
        self.initialRev1 = initialRev1
        self.initialRev2 = initialRev2
        self.initialURL1 = url1
        self.initialURL2 = url2
        self.remoteSession = remoteSession
        _url1 = State(initialValue: url1 ?? "")
        _url2 = State(initialValue: url2 ?? url1 ?? "")
        _rev1 = State(initialValue: initialRev1)
        _rev2 = State(initialValue: initialRev2)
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

    private var isRemoteURLCompare: Bool {
        !url1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !url2.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            if let remoteSession {
                RemoteSessionBanner(session: remoteSession)
            }
            VStack(spacing: 8) {
                if initialURL1 != nil || isRemoteURLCompare {
                    HStack(spacing: 8) {
                        TextField(L("URL 1:", "源 URL 1："), text: $url1)
                            .textFieldStyle(.roundedBorder)
                        TextField("HEAD", text: $rev1)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 84)
                    }
                    HStack(spacing: 8) {
                        TextField(L("URL 2:", "目标 URL 2："), text: $url2)
                            .textFieldStyle(.roundedBorder)
                        TextField("HEAD", text: $rev2)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 84)
                        Button(L("Compare", "开始对比")) { compare() }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    HStack(spacing: 10) {
                        TextField(L("From Revision:", "起始版本："), text: $rev1)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 140)
                        Text("↔")
                        TextField(L("To Revision:", "目标版本："), text: $rev2)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 140)
                        Button(L("Compare", "开始对比")) { compare() }
                            .buttonStyle(.borderedProminent)
                        Spacer()
                    }
                }
            }
            .padding(10)

            Divider()

            TableColumnHeaderBar(
                columns: [
                    TableColumnSpec("", width: 24, alignment: .center),
                    TableColumnSpec(L("Path", "路径"))
                ],
                horizontalPadding: 12,
                spacing: 8
            )

            if isLoading && changedPaths.isEmpty {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if changedPaths.isEmpty {
                EmptyStateBox(
                    systemImage: "arrow.left.arrow.right.square",
                    title: L("No Differences", "没有差异文件"),
                    subtitle: isRemoteURLCompare
                        ? L("No changes detected between the two remote URLs/revisions.", "两个远端路径/版本之间没有差异。")
                        : L("Enter two SVN revision numbers (e.g. 10 and 25) and click Compare.", "输入两个 SVN 版本号（如 10 和 25）并点击「开始对比」。")
                )
            } else {
                List(changedPaths, selection: $selectedID) { ch in
                    SvnCompareRowView(ch: ch)
                        .equatable()
                        .contentShape(Rectangle())
                        .onListRowDoubleClick {
                            openDiff(for: ch)
                        }
                        .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 12))
                        .tag(ch.id)
                }
            }
        }
        .onAppear {
            if isRemoteURLCompare || (!rev1.isEmpty && !rev2.isEmpty && rev1 != "1") {
                compare()
            }
        }
    }

    private func compare() {
        isLoading = true
        let remoteCompare = isRemoteURLCompare
        let u1 = SvnURLHelper.trimTrailingSlash(url1)
        let u2 = SvnURLHelper.trimTrailingSlash(url2)
        let r1 = rev1.trimmingCharacters(in: .whitespacesAndNewlines)
        let r2 = rev2.trimmingCharacters(in: .whitespacesAndNewlines)

        let svn = activeSvnProvider
        let session = remoteSession

        Task {
            defer { isLoading = false }
            do {
                if remoteCompare {
                    let (summary, info1) = try await AppContainer.shared.runSvnInteractive(
                        repoPath: validRepoPath,
                        targetURL: u1,
                        remoteSession: session
                    ) { env, auth in
                        async let diffTask = svn.diffSummarizeURLs(
                            url1: u1,
                            rev1: r1,
                            url2: u2,
                            rev2: r2,
                            environment: env,
                            auth: auth
                        )
                        async let infoTask = try? await svn.info(
                            target: u1,
                            revision: r1,
                            environment: env,
                            auth: auth
                        )
                        return try await (diffTask, infoTask)
                    }
                    self.isUrl1File = (info1?.nodeKind == "file")
                    self.changedPaths = summary.map { VcsChangedPath(action: $0.action, path: $0.path) }
                } else if let localRepo = validRepoPath {
                    let res = try await AppContainer.shared.runSvnInteractive(
                        repoPath: localRepo,
                        remoteSession: session
                    ) { env, auth in
                        try await svn.diffRevisions(
                            target: ".",
                            repoPath: localRepo,
                            rev1: r1,
                            rev2: r2,
                            environment: env,
                            auth: auth
                        )
                    }
                    self.isUrl1File = false
                    self.changedPaths = res
                }
            } catch {
                AlertHelper.showError(error)
            }
        }
    }

    private func openDiff(for ch: VcsChangedPath) {
        if isRemoteURLCompare {
            let u1 = SvnURLHelper.trimTrailingSlash(url1)
            let u2 = SvnURLHelper.trimTrailingSlash(url2)
            let leftURL = isUrl1File ? u1 : SvnURLHelper.appendRelativePath(ch.path, to: u1)
            let rightURL = isUrl1File ? u2 : SvnURLHelper.appendRelativePath(ch.path, to: u2)
            AppContainer.shared.windowCoordinator.openDiffBetweenURLs(
                repoPath: validRepoPath,
                leftURL: leftURL,
                leftRev: rev1,
                rightURL: rightURL,
                rightRev: rev2,
                remoteSession: remoteSession
            )
        } else if let localRepo = validRepoPath {
            let raw = "\(localRepo)/\(ch.path)"
            let abs = remoteSession != nil ? PathUtils.normalizeRemotePath(raw) : PathUtils.normalize(raw)
            AppContainer.shared.windowCoordinator.openDiffBetweenRevisions(
                repoPath: localRepo,
                filePath: abs,
                leftRev: rev1,
                rightRev: rev2,
                vcsType: .svn,
                remoteSession: remoteSession
            )
        }
    }
}

private struct SvnCompareRowView: View, Equatable {
    let ch: VcsChangedPath

    var body: some View {
        HStack(spacing: 8) {
            VcsActionBadge(action: ch.action)
                .frame(width: 24)
            FileTypeIconView(path: ch.path)
            Text(ch.path)
                .font(.system(size: 12.5))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
        }
    }
}

struct SvnCreatePatchWindowView: View {
    let repoPath: String
    let targetPaths: [String]

    @State private var destinationFile: String = ""
    @State private var revisionRange: String = ""

    var body: some View {
        VStack(spacing: 0) {
            Form {
                HStack {
                    TextField(L("Save Patch File:", "保存补丁文件："), text: $destinationFile)
                        .textFieldStyle(.roundedBorder)
                    Button(L("Browse…", "浏览…")) {
                        if let u = AlertHelper.saveFile(title: L("Save SVN Patch", "保存 SVN 补丁"), defaultName: "changes.patch") {
                            destinationFile = u.path
                        }
                    }
                }
                TextField(L("Revision range (optional, empty = WC changes):", "修订范围（可选，留空生成当前工作副本改动补丁）："), text: $revisionRange)
                    .textFieldStyle(.roundedBorder)
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Spacer()
                Button(L("Cancel", "取消")) {
                    AppContainer.shared.windowCoordinator.closeWindow(key: "svn-mkpatch-\(repoPath)")
                }
                .keyboardShortcut(.escape, modifiers: [])
                Button(L("Create Patch", "生成补丁")) {
                    let dest = destinationFile.trimmingCharacters(in: .whitespacesAndNewlines)
                    let rev = revisionRange.trimmingCharacters(in: .whitespacesAndNewlines)
                    AppContainer.shared.windowCoordinator.closeWindow(key: "svn-mkpatch-\(repoPath)")
                    AppContainer.shared.windowCoordinator.runTaskWithProgress(
                        title: L("Create Patch", "创建补丁"),
                        repoPath: repoPath
                    ) { _ in
                        try await AppContainer.shared.svnProvider.createPatch(
                            repoPath: repoPath,
                            paths: targetPaths,
                            destinationFile: dest,
                            revisionRange: rev.isEmpty ? nil : rev
                        )
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(destinationFile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.return, modifiers: .command)
            }
            .padding()
        }
    }
}

struct SvnApplyPatchWindowView: View {
    let repoPath: String

    @State private var patchFile: String = ""
    @State private var stripCount: Int = 0
    @State private var reverseDiff: Bool = false
    @State private var ignoreWhitespace: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                HStack {
                    TextField(L("Patch File:", "补丁文件："), text: $patchFile)
                        .textFieldStyle(.roundedBorder)
                    Button(L("Browse…", "浏览…")) {
                        if let u = AlertHelper.pickFile(title: L("Select Patch File", "选择补丁文件")) {
                            patchFile = u.path
                        }
                    }
                }
                Stepper(
                    value: $stripCount,
                    in: 0...10
                ) {
                    Text(L("Strip leading path components (--strip):", "剥离路径前缀层级 (--strip):") + " \(stripCount)")
                }
                Toggle(L("Reverse patch (--reverse-diff)", "反向应用补丁 (--reverse-diff)"), isOn: $reverseDiff)
                Toggle(L("Ignore whitespace (--ignore-whitespace)", "忽略空白字符"), isOn: $ignoreWhitespace)
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Button(L("Dry Run", "模拟测试 (--dry-run)")) { runPatch(dryRun: true) }
                    .disabled(patchFile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Spacer()
                Button(L("Cancel", "取消")) {
                    AppContainer.shared.windowCoordinator.closeWindow(key: "svn-appatch-\(repoPath)")
                }
                .keyboardShortcut(.escape, modifiers: [])
                Button(L("Apply Patch", "应用补丁")) { runPatch(dryRun: false) }
                    .buttonStyle(.borderedProminent)
                    .disabled(patchFile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.return, modifiers: .command)
            }
            .padding()
        }
    }

    private func runPatch(dryRun: Bool) {
        let pf = patchFile.trimmingCharacters(in: .whitespacesAndNewlines)
        let strip = stripCount
        let rev = reverseDiff
        let iw = ignoreWhitespace
        if !dryRun {
            AppContainer.shared.windowCoordinator.closeWindow(key: "svn-appatch-\(repoPath)")
        }
        AppContainer.shared.windowCoordinator.runTaskWithProgress(
            title: dryRun ? L("Test Apply Patch", "模拟应用补丁") : L("Apply Patch", "应用补丁"),
            repoPath: dryRun ? nil : repoPath
        ) { onLine in
            try await AppContainer.shared.svnProvider.applyPatch(
                repoPath: repoPath,
                patchFile: pf,
                stripCount: strip,
                reverseDiff: rev,
                dryRun: dryRun,
                ignoreWhitespace: iw,
                onOutputLine: { line, _ in onLine(line) }
            )
        }
    }
}
