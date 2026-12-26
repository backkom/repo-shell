import Foundation

public struct RGBColor: Codable, Equatable, Sendable {
    public var r: Int
    public var g: Int
    public var b: Int

    public init(r: Int, g: Int, b: Int) {
        self.r = r
        self.g = g
        self.b = b
    }
}

public struct StatusTextColors: Codable, Equatable, Sendable {
    public var added: RGBColor
    public var deleted: RGBColor
    public var merged: RGBColor
    public var modified: RGBColor
    public var unmerged: RGBColor

    public init(
        added: RGBColor,
        deleted: RGBColor,
        merged: RGBColor,
        modified: RGBColor,
        unmerged: RGBColor
    ) {
        self.added = added
        self.deleted = deleted
        self.merged = merged
        self.modified = modified
        self.unmerged = unmerged
    }

    public static let defaultLight = StatusTextColors(
        added: RGBColor(r: 102, g: 0, b: 102),
        deleted: RGBColor(r: 102, g: 0, b: 0),
        merged: RGBColor(r: 0, g: 102, b: 0),
        modified: RGBColor(r: 0, g: 51, b: 153),
        unmerged: RGBColor(r: 255, g: 0, b: 0)
    )

    public static let defaultDark = StatusTextColors(
        added: RGBColor(r: 204, g: 0, b: 109),
        deleted: RGBColor(r: 204, g: 63, b: 2),
        merged: RGBColor(r: 0, g: 192, b: 0),
        modified: RGBColor(r: 50, g: 123, b: 246),
        unmerged: RGBColor(r: 255, g: 0, b: 0)
    )
}

public enum AuthMode: String, Codable, CaseIterable, Sendable {
    case none
    case userPassword
    case sshKey
}

public struct RepoAuthConfig: Codable, Equatable, Sendable {
    public var mode: AuthMode
    public var username: String
    public var sshKeyPath: String
    public var sshPort: Int

    public init(
        mode: AuthMode = .none,
        username: String = "",
        sshKeyPath: String = "",
        sshPort: Int = 22
    ) {
        self.mode = mode
        self.username = username
        self.sshKeyPath = sshKeyPath
        self.sshPort = sshPort
    }
}

public struct SSHHostConfig: Codable, Equatable, Hashable, Sendable {
    public var host: String
    public var user: String
    public var port: Int?
    public var identityFile: String

    enum CodingKeys: String, CodingKey {
        case host
        case user
        case port
        case identityFile
    }

    public init(
        host: String,
        user: String = "",
        port: Int? = nil,
        identityFile: String = ""
    ) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        var resolvedHost = trimmedHost
        var resolvedUser = user.trimmingCharacters(in: .whitespacesAndNewlines)
        var resolvedPort = port

        if resolvedUser.isEmpty, let atIdx = resolvedHost.firstIndex(of: "@") {
            let u = String(resolvedHost[..<atIdx]).trimmingCharacters(in: .whitespaces)
            let h = String(resolvedHost[resolvedHost.index(after: atIdx)...]).trimmingCharacters(in: .whitespaces)
            if !u.isEmpty && !h.isEmpty {
                resolvedUser = u
                resolvedHost = h
            }
        }

        if resolvedPort == nil,
           resolvedHost.filter({ $0 == ":" }).count == 1,
           let colonIdx = resolvedHost.lastIndex(of: ":") {
            let hostPart = String(resolvedHost[..<colonIdx]).trimmingCharacters(in: .whitespaces)
            let portPart = String(resolvedHost[resolvedHost.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
            if !hostPart.isEmpty, let parsed = Int(portPart), (1...65535).contains(parsed) {
                resolvedHost = hostPart
                resolvedPort = parsed
            }
        }

        self.host = resolvedHost
        self.user = resolvedUser
        if let resolvedPort, (1...65535).contains(resolvedPort) {
            self.port = resolvedPort
        } else {
            self.port = nil
        }
        self.identityFile = identityFile.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let host = try c.decode(String.self, forKey: .host)
        let user = try c.decodeIfPresent(String.self, forKey: .user) ?? ""
        let port = try c.decodeIfPresent(Int.self, forKey: .port)
        let identityFile = try c.decodeIfPresent(String.self, forKey: .identityFile) ?? ""
        self.init(host: host, user: user, port: port, identityFile: identityFile)
    }

    public var sshDestination: String {
        user.isEmpty ? host : "\(user)@\(host)"
    }

    public var displayLabel: String {
        if let port, port != 22 {
            return "\(sshDestination):\(port)"
        }
        return sshDestination
    }

    public var normalizedKey: String {
        let h = host.lowercased()
        let u = user.lowercased()
        let base = u.isEmpty ? h : "\(u)@\(h)"
        if let port, port != 22 {
            return "\(base):\(port)"
        }
        return base
    }
}

public struct RepositoryEntry: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var path: String
    public var name: String
    public var vcsType: VcsType
    public var isAutoDiscovered: Bool
    public var parentRootPath: String?
    public var authConfig: RepoAuthConfig
    public var starCount: Int
    public var remoteHost: SSHHostConfig?

    public var isStarred: Bool {
        get { starCount > 0 }
        set { starCount = newValue ? max(starCount, 1) : 0 }
    }

    public static func clampStarCount(_ value: Int) -> Int {
        min(max(value, 0), 3)
    }

    enum CodingKeys: String, CodingKey {
        case id
        case path
        case name
        case vcsType
        case isAutoDiscovered
        case parentRootPath
        case authConfig
        case isStarred
        case starCount
        case remoteHost
    }

    public init(
        id: UUID = UUID(),
        path: String,
        name: String? = nil,
        vcsType: VcsType = .git,
        isAutoDiscovered: Bool = false,
        parentRootPath: String? = nil,
        authConfig: RepoAuthConfig = RepoAuthConfig(),
        isStarred: Bool = false,
        starCount: Int? = nil,
        remoteHost: SSHHostConfig? = nil
    ) {
        let norm = remoteHost != nil ? PathUtils.normalizeRemotePath(path) : PathUtils.normalize(path)
        self.id = id
        self.path = norm
        self.name = name ?? URL(fileURLWithPath: norm).lastPathComponent
        self.vcsType = vcsType
        self.isAutoDiscovered = isAutoDiscovered
        self.parentRootPath = parentRootPath.map {
            remoteHost != nil ? PathUtils.normalizeRemotePath($0) : PathUtils.normalize($0)
        }
        self.authConfig = authConfig
        self.starCount = Self.clampStarCount(starCount ?? (isStarred ? 1 : 0))
        self.remoteHost = remoteHost
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        let decodedRemoteHost = try c.decodeIfPresent(SSHHostConfig.self, forKey: .remoteHost)
        self.remoteHost = decodedRemoteHost
        let rawPath = try c.decode(String.self, forKey: .path)
        let norm = decodedRemoteHost != nil ? PathUtils.normalizeRemotePath(rawPath) : PathUtils.normalize(rawPath)
        self.path = norm
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? URL(fileURLWithPath: norm).lastPathComponent
        self.vcsType = try c.decodeIfPresent(VcsType.self, forKey: .vcsType) ?? .git
        self.isAutoDiscovered = try c.decodeIfPresent(Bool.self, forKey: .isAutoDiscovered) ?? false
        let rawParent = try c.decodeIfPresent(String.self, forKey: .parentRootPath)
        self.parentRootPath = rawParent.map {
            decodedRemoteHost != nil ? PathUtils.normalizeRemotePath($0) : PathUtils.normalize($0)
        }
        self.authConfig = try c.decodeIfPresent(RepoAuthConfig.self, forKey: .authConfig) ?? RepoAuthConfig()
        if let decodedStarCount = try c.decodeIfPresent(Int.self, forKey: .starCount) {
            self.starCount = Self.clampStarCount(decodedStarCount)
        } else {
            let legacyStarred = try c.decodeIfPresent(Bool.self, forKey: .isStarred) ?? false
            self.starCount = legacyStarred ? 1 : 0
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(path, forKey: .path)
        try c.encode(name, forKey: .name)
        try c.encode(vcsType, forKey: .vcsType)
        try c.encode(isAutoDiscovered, forKey: .isAutoDiscovered)
        try c.encodeIfPresent(parentRootPath, forKey: .parentRootPath)
        try c.encode(authConfig, forKey: .authConfig)
        try c.encode(starCount > 0, forKey: .isStarred)
        try c.encode(starCount, forKey: .starCount)
        try c.encodeIfPresent(remoteHost, forKey: .remoteHost)
    }

    public var isRemote: Bool {
        remoteHost != nil
    }

    public var storageKey: String {
        if let remoteHost {
            return "ssh://\(remoteHost.normalizedKey)\(path)"
        }
        return path
    }

    public var displayPath: String {
        if let remoteHost {
            return "\(remoteHost.displayLabel):\(path)"
        }
        return path
    }

    public static func sortedForDisplay(_ repos: [RepositoryEntry]) -> [RepositoryEntry] {
        repos.sorted { lhs, rhs in
            if lhs.starCount != rhs.starCount {
                return lhs.starCount > rhs.starCount
            }
            let nameCmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if nameCmp != .orderedSame {
                return nameCmp == .orderedAscending
            }
            return lhs.storageKey.localizedStandardCompare(rhs.storageKey) == .orderedAscending
        }
    }
}

public struct WorkspaceScanRoot: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var path: String
    public var maxDepth: Int
    public var enabled: Bool
    public var remoteHost: SSHHostConfig?

    enum CodingKeys: String, CodingKey {
        case id
        case path
        case maxDepth
        case enabled
        case remoteHost
    }

    public init(
        id: UUID = UUID(),
        path: String,
        maxDepth: Int = 3,
        enabled: Bool = true,
        remoteHost: SSHHostConfig? = nil
    ) {
        self.id = id
        self.path = remoteHost != nil ? PathUtils.normalizeRemotePath(path) : PathUtils.normalize(path)
        self.maxDepth = max(1, min(maxDepth, 8))
        self.enabled = enabled
        self.remoteHost = remoteHost
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        let path = try c.decode(String.self, forKey: .path)
        let maxDepth = try c.decodeIfPresent(Int.self, forKey: .maxDepth) ?? 3
        let enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        let remoteHost = try c.decodeIfPresent(SSHHostConfig.self, forKey: .remoteHost)
        self.init(id: id, path: path, maxDepth: maxDepth, enabled: enabled, remoteHost: remoteHost)
    }

    public var isRemote: Bool {
        remoteHost != nil
    }

    public var storageKey: String {
        if let remoteHost {
            return "ssh://\(remoteHost.normalizedKey)\(path)"
        }
        return path
    }

    public var displayLabel: String {
        if let remoteHost {
            return "\(remoteHost.displayLabel):\(path)"
        }
        return path
    }
}

public enum AppLanguage: String, Codable, CaseIterable, Sendable {
    case system
    case en
    case zhHans = "zh-Hans"
}

public struct AppPreferences: Codable, Equatable, Sendable {
    public var cascadeMenu: Bool
    public var showMenuIcons: Bool
    public var showInMenuBar: Bool
    public var showPreferencesOnLaunch: Bool
    public var showSecurityWarning: Bool
    public var useBundledGit: Bool
    public var externalGitPath: String
    public var diffToolId: String
    public var customDiffCommand: String
    public var mergeToolId: String
    public var customMergeCommand: String
    public var useFinderTagsForCloudDrives: Bool
    public var useFinderTagsForLocalRepos: Bool
    public var checkEmptyCommitMessage: Bool
    public var commitAutoPush: Bool
    public var commitShowUntracked: Bool
    public var enableTrashOnDelete: Bool
    public var showHiddenFilesInRepoBrowser: Bool
    public var language: AppLanguage
    public var lightColors: StatusTextColors
    public var darkColors: StatusTextColors
    public var hasCompletedSetupWizard: Bool
    public var cloudDriveIndicators: [String]
    public var topLevelMenuActions: [MenuAction]
    public var useBundledSvn: Bool
    public var externalSvnPath: String
    public var svnDylibPath: String
    public var svnLogLimit: Int
    public var svnDeleteForce: Bool
    public var svnTopLevelMenuActions: [MenuAction]
    public var autoCheckUpdates: Bool

    public static let defaultTopLevelMenuActions: [MenuAction] = [
        .gitCommit,
        .gitPull,
        .gitFetch,
        .gitPush,
        .showLog
    ]

    public static let promotableMenuActions: [MenuAction] = [
        .gitCommit,
        .gitPull,
        .gitFetch,
        .gitPush,
        .showLog,
        .checkForModifications,
        .diff,
        .revert,
        .stashPush,
        .checkout,
        .repoBrowser,
        .blame
    ]

    public static let defaultSvnTopLevelMenuActions: [MenuAction] = [
        .svnUpdate,
        .svnCommit,
        .showLog,
        .checkForModifications
    ]

    public static let promotableSvnMenuActions: [MenuAction] = [
        .svnUpdate,
        .svnUpdateToRevision,
        .svnCommit,
        .showLog,
        .checkForModifications,
        .diff,
        .revert,
        .svnCleanup,
        .svnLock,
        .svnUnlock,
        .svnProperties,
        .repoBrowser
    ]

    enum CodingKeys: String, CodingKey {
        case cascadeMenu
        case showMenuIcons
        case showInMenuBar
        case showPreferencesOnLaunch
        case showSecurityWarning
        case useBundledGit
        case externalGitPath
        case diffToolId
        case customDiffCommand
        case mergeToolId
        case customMergeCommand
        case useFinderTagsForCloudDrives
        case useFinderTagsForLocalRepos
        case checkEmptyCommitMessage
        case commitAutoPush
        case commitShowUntracked
        case enableTrashOnDelete
        case showHiddenFilesInRepoBrowser
        case language
        case lightColors
        case darkColors
        case hasCompletedSetupWizard
        case cloudDriveIndicators
        case topLevelMenuActions
        case useBundledSvn
        case externalSvnPath
        case svnDylibPath
        case svnLogLimit
        case svnDeleteForce
        case svnTopLevelMenuActions
        case autoCheckUpdates
    }

    public init(
        cascadeMenu: Bool = true,
        showMenuIcons: Bool = true,
        showInMenuBar: Bool = false,
        showPreferencesOnLaunch: Bool = true,
        showSecurityWarning: Bool = true,
        useBundledGit: Bool = true,
        externalGitPath: String = "/usr/bin/git",
        diffToolId: String = "auto",
        customDiffCommand: String = "",
        mergeToolId: String = "auto",
        customMergeCommand: String = "",
        useFinderTagsForCloudDrives: Bool = true,
        useFinderTagsForLocalRepos: Bool = false,
        checkEmptyCommitMessage: Bool = true,
        commitAutoPush: Bool = false,
        commitShowUntracked: Bool = true,
        enableTrashOnDelete: Bool = true,
        showHiddenFilesInRepoBrowser: Bool = false,
        language: AppLanguage = .system,
        lightColors: StatusTextColors = .defaultLight,
        darkColors: StatusTextColors = .defaultDark,
        hasCompletedSetupWizard: Bool = false,
        cloudDriveIndicators: [String] = [
            "Library/CloudStorage",
            "Library/Mobile Documents",
            "Dropbox",
            "OneDrive",
            "Google Drive",
            "SynologyDrive",
            "Box"
        ],
        topLevelMenuActions: [MenuAction] = AppPreferences.defaultTopLevelMenuActions,
        useBundledSvn: Bool = false,
        externalSvnPath: String = "",
        svnDylibPath: String = "",
        svnLogLimit: Int = 100,
        svnDeleteForce: Bool = false,
        svnTopLevelMenuActions: [MenuAction] = AppPreferences.defaultSvnTopLevelMenuActions,
        autoCheckUpdates: Bool = true
    ) {
        self.cascadeMenu = cascadeMenu
        self.showMenuIcons = showMenuIcons
        self.showInMenuBar = showInMenuBar
        self.showPreferencesOnLaunch = showPreferencesOnLaunch
        self.showSecurityWarning = showSecurityWarning
        self.useBundledGit = useBundledGit
        self.externalGitPath = externalGitPath
        self.diffToolId = diffToolId
        self.customDiffCommand = customDiffCommand
        self.mergeToolId = mergeToolId
        self.customMergeCommand = customMergeCommand
        self.useFinderTagsForCloudDrives = useFinderTagsForCloudDrives
        self.useFinderTagsForLocalRepos = useFinderTagsForLocalRepos
        self.checkEmptyCommitMessage = checkEmptyCommitMessage
        self.commitAutoPush = commitAutoPush
        self.commitShowUntracked = commitShowUntracked
        self.enableTrashOnDelete = enableTrashOnDelete
        self.showHiddenFilesInRepoBrowser = showHiddenFilesInRepoBrowser
        self.language = language
        self.lightColors = lightColors
        self.darkColors = darkColors
        self.hasCompletedSetupWizard = hasCompletedSetupWizard
        self.cloudDriveIndicators = cloudDriveIndicators
        self.topLevelMenuActions = topLevelMenuActions
        self.useBundledSvn = useBundledSvn
        self.externalSvnPath = externalSvnPath
        self.svnDylibPath = svnDylibPath
        self.svnLogLimit = svnLogLimit
        self.svnDeleteForce = svnDeleteForce
        self.svnTopLevelMenuActions = svnTopLevelMenuActions
        self.autoCheckUpdates = autoCheckUpdates
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AppPreferences()
        self.cascadeMenu = try c.decodeIfPresent(Bool.self, forKey: .cascadeMenu) ?? defaults.cascadeMenu
        self.showMenuIcons = try c.decodeIfPresent(Bool.self, forKey: .showMenuIcons) ?? defaults.showMenuIcons
        self.showInMenuBar = try c.decodeIfPresent(Bool.self, forKey: .showInMenuBar) ?? defaults.showInMenuBar
        self.showPreferencesOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .showPreferencesOnLaunch) ?? defaults.showPreferencesOnLaunch
        self.showSecurityWarning = try c.decodeIfPresent(Bool.self, forKey: .showSecurityWarning) ?? defaults.showSecurityWarning
        self.useBundledGit = try c.decodeIfPresent(Bool.self, forKey: .useBundledGit) ?? defaults.useBundledGit
        self.externalGitPath = try c.decodeIfPresent(String.self, forKey: .externalGitPath) ?? defaults.externalGitPath
        self.diffToolId = try c.decodeIfPresent(String.self, forKey: .diffToolId) ?? defaults.diffToolId
        self.customDiffCommand = try c.decodeIfPresent(String.self, forKey: .customDiffCommand) ?? defaults.customDiffCommand
        self.mergeToolId = try c.decodeIfPresent(String.self, forKey: .mergeToolId) ?? defaults.mergeToolId
        self.customMergeCommand = try c.decodeIfPresent(String.self, forKey: .customMergeCommand) ?? defaults.customMergeCommand
        self.useFinderTagsForCloudDrives = try c.decodeIfPresent(Bool.self, forKey: .useFinderTagsForCloudDrives) ?? defaults.useFinderTagsForCloudDrives
        self.useFinderTagsForLocalRepos = try c.decodeIfPresent(Bool.self, forKey: .useFinderTagsForLocalRepos) ?? defaults.useFinderTagsForLocalRepos
        self.checkEmptyCommitMessage = try c.decodeIfPresent(Bool.self, forKey: .checkEmptyCommitMessage) ?? defaults.checkEmptyCommitMessage
        self.commitAutoPush = try c.decodeIfPresent(Bool.self, forKey: .commitAutoPush) ?? defaults.commitAutoPush
        self.commitShowUntracked = try c.decodeIfPresent(Bool.self, forKey: .commitShowUntracked) ?? defaults.commitShowUntracked
        self.enableTrashOnDelete = try c.decodeIfPresent(Bool.self, forKey: .enableTrashOnDelete) ?? defaults.enableTrashOnDelete
        self.showHiddenFilesInRepoBrowser = try c.decodeIfPresent(Bool.self, forKey: .showHiddenFilesInRepoBrowser) ?? defaults.showHiddenFilesInRepoBrowser
        self.language = try c.decodeIfPresent(AppLanguage.self, forKey: .language) ?? defaults.language
        self.lightColors = try c.decodeIfPresent(StatusTextColors.self, forKey: .lightColors) ?? defaults.lightColors
        self.darkColors = try c.decodeIfPresent(StatusTextColors.self, forKey: .darkColors) ?? defaults.darkColors
        self.hasCompletedSetupWizard = try c.decodeIfPresent(Bool.self, forKey: .hasCompletedSetupWizard) ?? defaults.hasCompletedSetupWizard
        self.cloudDriveIndicators = try c.decodeIfPresent([String].self, forKey: .cloudDriveIndicators) ?? defaults.cloudDriveIndicators
        self.topLevelMenuActions = try c.decodeIfPresent([MenuAction].self, forKey: .topLevelMenuActions) ?? Self.defaultTopLevelMenuActions
        self.useBundledSvn = try c.decodeIfPresent(Bool.self, forKey: .useBundledSvn) ?? defaults.useBundledSvn
        self.externalSvnPath = try c.decodeIfPresent(String.self, forKey: .externalSvnPath) ?? defaults.externalSvnPath
        self.svnDylibPath = try c.decodeIfPresent(String.self, forKey: .svnDylibPath) ?? defaults.svnDylibPath
        self.svnLogLimit = try c.decodeIfPresent(Int.self, forKey: .svnLogLimit) ?? defaults.svnLogLimit
        self.svnDeleteForce = try c.decodeIfPresent(Bool.self, forKey: .svnDeleteForce) ?? defaults.svnDeleteForce
        self.svnTopLevelMenuActions = try c.decodeIfPresent([MenuAction].self, forKey: .svnTopLevelMenuActions) ?? Self.defaultSvnTopLevelMenuActions
        self.autoCheckUpdates = try c.decodeIfPresent(Bool.self, forKey: .autoCheckUpdates) ?? defaults.autoCheckUpdates
    }
}

public struct SharedConfig: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var repositories: [RepositoryEntry]
    public var workspaceRoots: [WorkspaceScanRoot]
    public var excludedPaths: [String]
    public var preferences: AppPreferences

    public init(
        schemaVersion: Int = 1,
        repositories: [RepositoryEntry] = [],
        workspaceRoots: [WorkspaceScanRoot] = [],
        excludedPaths: [String] = [],
        preferences: AppPreferences = AppPreferences()
    ) {
        self.schemaVersion = schemaVersion
        self.repositories = repositories
        self.workspaceRoots = workspaceRoots
        self.excludedPaths = excludedPaths
        self.preferences = preferences
    }

    public func matchingRepository(for path: String) -> RepositoryEntry? {
        let norm = PathUtils.normalize(path)
        if excludedPaths.contains(where: { !$0.contains("://") && PathUtils.isPath(norm, insideOrEqualTo: $0) }) {
            return nil
        }
        // Pick deepest matching local repository root (supports nested submodules)
        return repositories
            .filter { !$0.isRemote && PathUtils.isPath(norm, insideOrEqualTo: $0.path) }
            .max(by: { $0.path.count < $1.path.count })
    }

    public func matchingRepository(forStorageKey key: String) -> RepositoryEntry? {
        repositories.first { $0.storageKey == key }
    }
}

public struct RepoStatusSnapshot: Codable, Equatable, Sendable {
    public var repoPath: String
    public var vcsType: VcsType
    public var branchName: String
    public var repoState: VcsRepoState
    public var updatedAt: Date
    /// Keys are repo-relative paths (`""` represents the repo root folder itself). Only non-normal entries are stored.
    public var fileStatuses: [String: VcsFileStatus]
    public var remoteHost: SSHHostConfig?

    enum CodingKeys: String, CodingKey {
        case repoPath
        case vcsType
        case branchName
        case repoState
        case updatedAt
        case fileStatuses
        case remoteHost
    }

    public init(
        repoPath: String,
        vcsType: VcsType = .git,
        branchName: String = "",
        repoState: VcsRepoState = .normal,
        updatedAt: Date = Date(),
        fileStatuses: [String: VcsFileStatus] = [:],
        remoteHost: SSHHostConfig? = nil
    ) {
        self.repoPath = remoteHost != nil ? PathUtils.normalizeRemotePath(repoPath) : PathUtils.normalize(repoPath)
        self.vcsType = vcsType
        self.branchName = branchName
        self.repoState = repoState
        self.updatedAt = updatedAt
        self.fileStatuses = fileStatuses
        self.remoteHost = remoteHost
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedRemoteHost = try c.decodeIfPresent(SSHHostConfig.self, forKey: .remoteHost)
        let rawRepoPath = try c.decode(String.self, forKey: .repoPath)
        let normRepoPath = decodedRemoteHost != nil ? PathUtils.normalizeRemotePath(rawRepoPath) : PathUtils.normalize(rawRepoPath)
        self.repoPath = normRepoPath
        self.vcsType = try c.decodeIfPresent(VcsType.self, forKey: .vcsType) ?? .git
        self.branchName = try c.decodeIfPresent(String.self, forKey: .branchName) ?? ""
        self.repoState = try c.decodeIfPresent(VcsRepoState.self, forKey: .repoState) ?? .normal
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        self.fileStatuses = try c.decodeIfPresent([String: VcsFileStatus].self, forKey: .fileStatuses) ?? [:]
        self.remoteHost = decodedRemoteHost
    }

    public var storageKey: String {
        if let remoteHost {
            return "ssh://\(remoteHost.normalizedKey)\(repoPath)"
        }
        return repoPath
    }

    public func status(forAbsolutePath path: String) -> VcsFileStatus {
        guard let rel = PathUtils.relativePath(of: path, inside: repoPath) else {
            return .normal
        }
        if let exact = fileStatuses[rel] {
            return exact
        }
        // Check if any ancestor directory is marked ignored or external
        var components = rel.split(separator: "/").map(String.init)
        while components.count > 1 {
            components.removeLast()
            let ancestor = components.joined(separator: "/")
            if let st = fileStatuses[ancestor], st == .ignored || st == .external {
                return st
            }
        }
        return .normal
    }
}

public struct ActionPayload: Codable, Equatable, Sendable {
    public var id: UUID
    public var actionRawValue: String
    public var targetDirectoryPath: String
    public var selectedPaths: [String]
    public var repoPath: String?
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        actionRawValue: String,
        targetDirectoryPath: String,
        selectedPaths: [String],
        repoPath: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.actionRawValue = actionRawValue
        self.targetDirectoryPath = PathUtils.normalize(targetDirectoryPath)
        self.selectedPaths = selectedPaths.map { PathUtils.normalize($0) }
        self.repoPath = repoPath.map { PathUtils.normalize($0) }
        self.createdAt = createdAt
    }
}

public struct DiffLaterState: Codable, Equatable, Sendable {
    public var filePath: String
    public var savedAt: Date

    public init(filePath: String, savedAt: Date = Date()) {
        self.filePath = PathUtils.normalize(filePath)
        self.savedAt = savedAt
    }

    public var fileName: String {
        URL(fileURLWithPath: filePath).lastPathComponent
    }
}

public struct DiffToolPreset: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var appBundleIDs: [String]
    public var appPaths: [String]
    public var commandPaths: [String]
    public var argsTemplate: String

    public init(
        id: String,
        name: String,
        appBundleIDs: [String] = [],
        appPaths: [String] = [],
        commandPaths: [String] = [],
        argsTemplate: String
    ) {
        self.id = id
        self.name = name
        self.appBundleIDs = appBundleIDs
        self.appPaths = appPaths
        self.commandPaths = commandPaths
        self.argsTemplate = argsTemplate
    }
}

public struct MergeToolPreset: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var appPaths: [String]
    public var commandPaths: [String]
    public var argsTemplate: String

    public init(
        id: String,
        name: String,
        appPaths: [String] = [],
        commandPaths: [String] = [],
        argsTemplate: String
    ) {
        self.id = id
        self.name = name
        self.appPaths = appPaths
        self.commandPaths = commandPaths
        self.argsTemplate = argsTemplate
    }
}

public struct Changelist: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var files: [String] // repo-relative paths

    public init(id: UUID = UUID(), name: String, files: [String] = []) {
        self.id = id
        self.name = name
        self.files = files
    }
}

public struct RecentHistoryData: Codable, Equatable, Sendable {
    public var commitMessages: [String]
    public var remoteURLs: [String]
    public var svnCommitMessages: [String]
    public var svnRepoURLs: [String]

    enum CodingKeys: String, CodingKey {
        case commitMessages
        case remoteURLs
        case svnCommitMessages
        case svnRepoURLs
    }

    public init(
        commitMessages: [String] = [],
        remoteURLs: [String] = [],
        svnCommitMessages: [String] = [],
        svnRepoURLs: [String] = []
    ) {
        self.commitMessages = commitMessages
        self.remoteURLs = remoteURLs
        self.svnCommitMessages = svnCommitMessages
        self.svnRepoURLs = svnRepoURLs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.commitMessages = try c.decodeIfPresent([String].self, forKey: .commitMessages) ?? []
        self.remoteURLs = try c.decodeIfPresent([String].self, forKey: .remoteURLs) ?? []
        self.svnCommitMessages = try c.decodeIfPresent([String].self, forKey: .svnCommitMessages) ?? []
        self.svnRepoURLs = try c.decodeIfPresent([String].self, forKey: .svnRepoURLs) ?? []
    }
}

public struct AppUpdateState: Codable, Equatable, Sendable {
    public var latestVersion: String
    public var tagName: String
    public var releaseName: String
    public var releaseNotes: String
    public var htmlURL: String
    public var downloadURL: String?
    public var assetName: String?
    public var assetSize: Int64?
    public var pubDate: String?
    public var signature: String?
    public var isSameVersionRebuild: Bool
    public var checkedAt: Date

    enum CodingKeys: String, CodingKey {
        case latestVersion
        case tagName
        case releaseName
        case releaseNotes
        case htmlURL
        case downloadURL
        case assetName
        case assetSize
        case pubDate
        case signature
        case isSameVersionRebuild
        case checkedAt
    }

    public init(
        latestVersion: String,
        tagName: String,
        releaseName: String = "",
        releaseNotes: String = "",
        htmlURL: String,
        downloadURL: String? = nil,
        assetName: String? = nil,
        assetSize: Int64? = nil,
        pubDate: String? = nil,
        signature: String? = nil,
        isSameVersionRebuild: Bool = false,
        checkedAt: Date = Date()
    ) {
        self.latestVersion = latestVersion
        self.tagName = tagName
        self.releaseName = releaseName
        self.releaseNotes = releaseNotes
        self.htmlURL = htmlURL
        self.downloadURL = downloadURL
        self.assetName = assetName
        self.assetSize = assetSize
        self.pubDate = pubDate
        self.signature = signature
        self.isSameVersionRebuild = isSameVersionRebuild
        self.checkedAt = checkedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.latestVersion = try c.decode(String.self, forKey: .latestVersion)
        self.tagName = try c.decodeIfPresent(String.self, forKey: .tagName) ?? self.latestVersion
        self.releaseName = try c.decodeIfPresent(String.self, forKey: .releaseName) ?? ""
        self.releaseNotes = try c.decodeIfPresent(String.self, forKey: .releaseNotes) ?? ""
        self.htmlURL = try c.decodeIfPresent(String.self, forKey: .htmlURL) ?? ""
        self.downloadURL = try c.decodeIfPresent(String.self, forKey: .downloadURL)
        self.assetName = try c.decodeIfPresent(String.self, forKey: .assetName)
        self.assetSize = try c.decodeIfPresent(Int64.self, forKey: .assetSize)
        self.pubDate = try c.decodeIfPresent(String.self, forKey: .pubDate)
        self.signature = try c.decodeIfPresent(String.self, forKey: .signature)
        self.isSameVersionRebuild = try c.decodeIfPresent(Bool.self, forKey: .isSameVersionRebuild) ?? false
        self.checkedAt = try c.decodeIfPresent(Date.self, forKey: .checkedAt) ?? Date()
    }

    public var pubDateTimestampMs: Int64? {
        UpdateTimestampParser.parseISO8601Milliseconds(pubDate)
    }

    public func isSameVersionNewerBuild(
        than currentVersion: String,
        currentBuildTimestampMs: Int64?
    ) -> Bool {
        let localNorm = SemanticVersion(parsing: currentVersion)?.normalizedString
            ?? currentVersion.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
        let remoteNorm = SemanticVersion(parsing: latestVersion)?.normalizedString
            ?? latestVersion.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
        guard !localNorm.isEmpty, !remoteNorm.isEmpty, localNorm == remoteNorm else {
            return false
        }
        guard let remoteMs = pubDateTimestampMs, let localMs = currentBuildTimestampMs else {
            return false
        }
        // Use strict greater-than so equal timestamps, dev builds, or newer local builds never loop.
        return remoteMs > localMs
    }

    public func isNewer(than currentVersion: String, currentBuildTimestampMs: Int64? = nil) -> Bool {
        if SemanticVersion.isUpdateAvailable(latest: latestVersion, current: currentVersion) {
            return true
        }
        return isSameVersionNewerBuild(
            than: currentVersion,
            currentBuildTimestampMs: currentBuildTimestampMs
        )
    }
}
