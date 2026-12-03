import SwiftUI
import RepoShellShared
import RepoShellVcs
import RepoShellServices

struct SvnPropertiesWindowView: View {
    let repoPath: String?
    let target: String
    var isRemoteURL: Bool = false
    var onModified: (() -> Void)? = nil

    @State private var properties: [SvnPropertyEntry] = []
    @State private var selectedName: String?
    @State private var editName: String = "svn:externals"
    @State private var editValue: String = ""
    @State private var recursive: Bool = false
    @State private var isLoading: Bool = false
    @State private var isBusy: Bool = false
    @State private var detailUpdateTask: Task<Void, Never>?

    // svn:externals visual editor state
    @State private var externalsUseVisual: Bool = true
    @State private var externalEntries: [SvnExternalEntry] = []
    @State private var preservedExternalComments: [String] = []
    @State private var isSyncingExternalsText: Bool = false

    // Remote commit prompt
    @State private var pendingRemoteCommit: PendingRemotePropAction?

    private struct PendingRemotePropAction: Identifiable {
        let id = UUID()
        let propName: String
        let propValue: String?
        let isDelete: Bool
        let defaultMessage: String
    }

    private let presetNames = [
        "svn:externals",
        "svn:ignore",
        "svn:global-ignores",
        "svn:auto-props",
        "svn:needs-lock",
        "svn:eol-style",
        "svn:executable",
        "svn:mime-type",
        "svn:keywords"
    ]

    private var validRepoPath: String? {
        guard let repoPath else { return nil }
        let trimmed = repoPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !SvnURLHelper.isRemoteURL(trimmed) else { return nil }
        return trimmed
    }

    private var effectiveRemote: Bool {
        isRemoteURL || SvnURLHelper.isRemoteURL(target)
    }

    private var isEditingExternals: Bool {
        editName.trimmingCharacters(in: .whitespacesAndNewlines) == "svn:externals"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: effectiveRemote ? "network" : "folder")
                    .font(.caption)
                    .foregroundColor(.accentColor)
                Text(target)
                    .font(.caption.monospaced())
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                if effectiveRemote {
                    Text(L("Remote Commit", "直接提交远端"))
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.14))
                        .foregroundColor(.accentColor)
                        .cornerRadius(4)
                }
                Spacer()
                Button {
                    refresh()
                } label: {
                    if isLoading {
                        ProgressView().controlSize(.small).frame(width: 14, height: 14)
                    } else {
                        Label(L("Refresh", "刷新"), systemImage: "arrow.clockwise")
                    }
                }
                .controlSize(.small)
            }
            .padding(10)

            Divider()

            HSplitView {
                VStack(spacing: 0) {
                    List(properties, selection: $selectedName) { prop in
                        SvnPropertyRowView(prop: prop)
                            .equatable()
                            .tag(prop.name)
                    }
                    .onChange(of: selectedName) { name in
                        schedulePropertyEditorUpdate(for: name)
                    }
                }
                .frame(minWidth: 190, idealWidth: 220, maxWidth: 280)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        TextField(L("Property name:", "属性名称："), text: $editName)
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: editName) { newName in
                                if newName.trimmingCharacters(in: .whitespacesAndNewlines) == "svn:externals" {
                                    syncEntriesFromText()
                                }
                            }
                        Menu(L("Presets", "常用预设")) {
                            ForEach(presetNames, id: \.self) { preset in
                                Button(preset) {
                                    editName = preset
                                    if let existing = properties.first(where: { $0.name == preset }) {
                                        selectedName = existing.name
                                        editValue = existing.value
                                    } else {
                                        selectedName = nil
                                        if preset == "svn:needs-lock" || preset == "svn:executable" {
                                            editValue = "*"
                                        } else if preset == "svn:eol-style" {
                                            editValue = "native"
                                        } else if preset == "svn:externals" {
                                            editValue = ""
                                        }
                                    }
                                    if preset == "svn:externals" {
                                        syncEntriesFromText()
                                    }
                                }
                            }
                        }
                        .fixedSize()
                    }

                    if editName.trimmingCharacters(in: .whitespacesAndNewlines) == "svn:mergeinfo" {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.orange)
                            Text(L(
                                "Caution: svn:mergeinfo tracks branch merge history. Modify only when intentionally adjusting merge tracking.",
                                "注意：svn:mergeinfo 用于记录分支合并历史，仅在明确需要修正合并记录时修改。"
                            ))
                            .font(.caption)
                            .foregroundColor(.secondary)
                        }
                        .padding(6)
                        .background(Color.orange.opacity(0.10))
                        .cornerRadius(6)
                    }

                    if isEditingExternals {
                        HStack {
                            Picker("", selection: $externalsUseVisual) {
                                Text(L("Visual Editor", "可视化编辑")).tag(true)
                                Text(L("Raw Text", "原始文本")).tag(false)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 220)
                            .onChange(of: externalsUseVisual) { useVisual in
                                if useVisual {
                                    syncEntriesFromText()
                                } else {
                                    syncTextFromEntries()
                                }
                            }

                            Spacer()

                            if externalsUseVisual {
                                Button {
                                    externalEntries.append(SvnExternalEntry(localPath: "vendor", url: "^/"))
                                    syncTextFromEntries()
                                } label: {
                                    Label(L("Add External", "添加外部引用"), systemImage: "plus.circle")
                                }
                                .controlSize(.small)
                            }
                        }

                        if externalsUseVisual {
                            externalsVisualEditor
                        } else {
                            rawValueEditor
                        }
                    } else {
                        rawValueEditor
                    }

                    HStack {
                        if !effectiveRemote {
                            Toggle(L("Apply recursively (-R)", "递归应用到子目录 (-R)"), isOn: $recursive)
                        } else {
                            Text(hasSvnmucc
                                 ? L("Uses svnmucc atomic remote commit (0 files downloaded).", "使用 svnmucc 原子提交（无需下载任何文件）。")
                                 : L("Uses empty-depth temporary WC commit (0 files downloaded).", "使用空深度临时副本提交（无需下载文件）。"))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button(L("Delete", "删除")) {
                            deleteProperty()
                        }
                        .disabled(isBusy || editName.trimmingCharacters(in: .whitespaces).isEmpty)

                        Button(effectiveRemote ? L("Commit Property…", "提交属性变更…") : L("Save Property", "保存属性")) {
                            saveProperty()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isBusy || editName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                .padding(10)
            }
        }
        .onAppear(perform: refresh)
        .onDisappear {
            detailUpdateTask?.cancel()
            detailUpdateTask = nil
        }
        .sheet(item: $pendingRemoteCommit) { action in
            SvnRemotePropertyCommitSheet(
                targetURL: target,
                propName: action.propName,
                isDelete: action.isDelete,
                initialMessage: action.defaultMessage
            ) { commitMsg in
                pendingRemoteCommit = nil
                executeRemotePropertyMutation(action: action, message: commitMsg)
            } onCancel: {
                pendingRemoteCommit = nil
            }
        }
    }

    private var rawValueEditor: some View {
        TextEditor(text: $editValue)
            .font(.system(.body, design: .monospaced))
            .border(Color.secondary.opacity(0.25))
            .onChange(of: editValue) { _ in
                if isEditingExternals && !isSyncingExternalsText && !externalsUseVisual {
                    syncEntriesFromText()
                }
            }
    }

    private var externalsVisualEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            if externalEntries.isEmpty {
                EmptyStateBox(
                    systemImage: "link.badge.plus",
                    title: L("No Externals Defined", "暂无外部引用"),
                    subtitle: L("Click \"Add External\" above to link a folder from the same or another SVN repository.", "点击上方「添加外部引用」将同仓库或其他仓库目录映射为子目录。")
                )
                .background(Color(nsColor: .textBackgroundColor))
                .border(Color.secondary.opacity(0.25))
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        HStack(spacing: 6) {
                            Text(L("Local Folder", "本地目录名"))
                                .frame(width: 120, alignment: .leading)
                            Text(L("External URL (^/… or https://…)", "外部仓库地址 (^/… 或完整 URL)"))
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text("-r")
                                .frame(width: 56, alignment: .leading)
                            Text("@Peg")
                                .frame(width: 56, alignment: .leading)
                            Spacer().frame(width: 24)
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 4)

                        ForEach($externalEntries) { $entry in
                            HStack(spacing: 6) {
                                TextField("vendor/lib", text: $entry.localPath)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 120)
                                    .onChange(of: entry.localPath) { _ in syncTextFromEntries() }

                                TextField("^/libs/shared", text: $entry.url)
                                    .textFieldStyle(.roundedBorder)
                                    .onChange(of: entry.url) { _ in syncTextFromEntries() }

                                TextField("HEAD", text: $entry.operativeRevision)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 56)
                                    .onChange(of: entry.operativeRevision) { _ in syncTextFromEntries() }

                                TextField("", text: $entry.pegRevision)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 56)
                                    .onChange(of: entry.pegRevision) { _ in syncTextFromEntries() }

                                Button {
                                    externalEntries.removeAll { $0.id == entry.id }
                                    syncTextFromEntries()
                                } label: {
                                    Image(systemName: "trash")
                                        .foregroundColor(.secondary)
                                }
                                .buttonStyle(.plain)
                                .frame(width: 24)
                            }
                        }
                    }
                    .padding(6)
                }
                .background(Color(nsColor: .textBackgroundColor))
                .border(Color.secondary.opacity(0.25))
            }

            Text(L(
                "Tip: Supports full URLs, ^/repo-relative, ../folder-relative, and optional -r / @peg revision pinning.",
                "提示：支持完整 URL、^/仓库根相对路径、../同级相对路径，以及可选的 -r / @peg 固定版本号。"
            ))
            .font(.caption2)
            .foregroundColor(.secondary)
        }
    }

    private var hasSvnmucc: Bool {
        (try? AppContainer.shared.svnProvider.resolvedExecutable())?.svnmuccURL != nil
    }

    private func syncEntriesFromText() {
        let parsed = SvnExternalsParser.parse(editValue)
        externalEntries = parsed.entries
        preservedExternalComments = parsed.preservedComments
    }

    private func syncTextFromEntries() {
        isSyncingExternalsText = true
        editValue = SvnExternalsParser.serialize(externalEntries, preservedComments: preservedExternalComments)
        isSyncingExternalsText = false
    }

    private func schedulePropertyEditorUpdate(for name: String?) {
        detailUpdateTask?.cancel()
        guard let name, let found = properties.first(where: { $0.name == name }) else {
            detailUpdateTask = nil
            return
        }
        detailUpdateTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 25_000_000)
            guard !Task.isCancelled else { return }
            editName = found.name
            editValue = found.value
            if found.name == "svn:externals" {
                syncEntriesFromText()
            }
            detailUpdateTask = nil
        }
    }

    private func refresh() {
        isLoading = true
        Task {
            defer { isLoading = false }
            do {
                let list = try await AppContainer.shared.runSvnInteractive(
                    repoPath: validRepoPath,
                    targetURL: effectiveRemote ? target : nil
                ) { env, auth in
                    try await AppContainer.shared.svnProvider.listProperties(
                        repoPath: validRepoPath,
                        target: target,
                        environment: env,
                        auth: auth
                    )
                }
                self.properties = list
                if let sel = selectedName, let hit = list.first(where: { $0.name == sel }) {
                    editName = hit.name
                    editValue = hit.value
                } else if let ext = list.first(where: { $0.name == "svn:externals" }) {
                    selectedName = ext.name
                    editName = ext.name
                    editValue = ext.value
                } else if let first = list.first {
                    selectedName = first.name
                    editName = first.name
                    editValue = first.value
                }
                if editName.trimmingCharacters(in: .whitespacesAndNewlines) == "svn:externals" {
                    syncEntriesFromText()
                }
            } catch {
                AlertHelper.showError(error)
            }
        }
    }

    private func saveProperty() {
        let propName = editName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !propName.isEmpty else { return }
        if propName == "svn:externals" && externalsUseVisual {
            syncTextFromEntries()
        }
        let valueToSave = editValue

        if effectiveRemote {
            let displayName = SvnURLHelper.displayName(of: target)
            pendingRemoteCommit = PendingRemotePropAction(
                propName: propName,
                propValue: valueToSave,
                isDelete: false,
                defaultMessage: "Set \(propName) on \(displayName)"
            )
            return
        }

        guard let localRepo = validRepoPath else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                _ = try await AppContainer.shared.svnProvider.setProperty(
                    repoPath: localRepo,
                    target: target,
                    name: propName,
                    value: valueToSave,
                    recursive: recursive
                )
                self.selectedName = propName
                AppContainer.shared.triggerRefresh(repoPath: localRepo)
                onModified?()
                refresh()
            } catch {
                AlertHelper.showError(error)
            }
        }
    }

    private func deleteProperty() {
        let propName = editName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !propName.isEmpty else { return }

        if effectiveRemote {
            let displayName = SvnURLHelper.displayName(of: target)
            pendingRemoteCommit = PendingRemotePropAction(
                propName: propName,
                propValue: nil,
                isDelete: true,
                defaultMessage: "Remove \(propName) on \(displayName)"
            )
            return
        }

        guard let localRepo = validRepoPath else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                _ = try await AppContainer.shared.svnProvider.deleteProperty(
                    repoPath: localRepo,
                    target: target,
                    name: propName,
                    recursive: recursive
                )
                if self.selectedName == propName {
                    self.selectedName = nil
                }
                AppContainer.shared.triggerRefresh(repoPath: localRepo)
                onModified?()
                refresh()
            } catch {
                AlertHelper.showError(error)
            }
        }
    }

    private func executeRemotePropertyMutation(action: PendingRemotePropAction, message: String) {
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                _ = try await AppContainer.shared.runSvnInteractive(repoPath: validRepoPath, targetURL: target) { env, auth in
                    if action.isDelete {
                        return try await AppContainer.shared.svnProvider.deleteRemoteProperty(
                            url: target,
                            name: action.propName,
                            message: message,
                            environment: env,
                            auth: auth
                        )
                    } else {
                        return try await AppContainer.shared.svnProvider.setRemoteProperty(
                            url: target,
                            name: action.propName,
                            value: action.propValue ?? "",
                            message: message,
                            environment: env,
                            auth: auth
                        )
                    }
                }
                if action.isDelete {
                    if self.selectedName == action.propName {
                        self.selectedName = nil
                    }
                    editValue = ""
                    if action.propName == "svn:externals" {
                        externalEntries = []
                        preservedExternalComments = []
                    }
                } else {
                    self.selectedName = action.propName
                }
                onModified?()
                refresh()
            } catch {
                AlertHelper.showError(error)
            }
        }
    }
}

private struct SvnPropertyRowView: View, Equatable {
    let prop: SvnPropertyEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(prop.name).font(.headline)
            Text(prop.value.replacingOccurrences(of: "\n", with: " "))
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
    }
}

private struct SvnRemotePropertyCommitSheet: View {
    let targetURL: String
    let propName: String
    let isDelete: Bool
    let onConfirm: (String) -> Void
    let onCancel: () -> Void

    @State private var message: String

    init(
        targetURL: String,
        propName: String,
        isDelete: Bool,
        initialMessage: String,
        onConfirm: @escaping (String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.targetURL = targetURL
        self.propName = propName
        self.isDelete = isDelete
        self.onConfirm = onConfirm
        self.onCancel = onCancel
        _message = State(initialValue: initialMessage)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(isDelete
                 ? L("Commit Remote Property Deletion", "提交删除远端属性")
                 : L("Commit Remote Property Change", "提交远端属性修改"))
                .font(.headline)

            Text("\(propName) @ \(targetURL)")
                .font(.caption.monospaced())
                .foregroundColor(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)

            TextField(L("Commit Message:", "提交备注："), text: $message)
                .textFieldStyle(.roundedBorder)

            HStack {
                Spacer()
                Button(L("Cancel", "取消"), action: onCancel)
                    .keyboardShortcut(.escape, modifiers: [])
                Button(L("Commit", "提交")) {
                    onConfirm(message)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding()
        .frame(width: 480)
    }
}
