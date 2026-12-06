import Foundation
import Combine
import RepoShellShared
import RepoShellVcs

public final class RepositoryManager: ObservableObject, @unchecked Sendable {
    @Published public private(set) var config: SharedConfig

    private let storage: SharedStorage
    private let gitProvider: GitProvider
    private let svnProvider: SvnProvider
    private let lock = NSLock()

    public init(
        storage: SharedStorage = .shared,
        gitProvider: GitProvider? = nil,
        svnProvider: SvnProvider? = nil
    ) {
        self.storage = storage
        let loaded = storage.loadConfig()
        self.config = loaded
        self.gitProvider = gitProvider ?? GitProvider(preferencesProvider: { storage.loadConfig().preferences })
        self.svnProvider = svnProvider ?? SvnProvider(preferencesProvider: { storage.loadConfig().preferences })
    }

    public func reload() {
        let loaded = storage.loadConfig()
        DispatchQueue.main.async {
            self.config = loaded
        }
    }

    public func updatePreferences(_ mutate: (inout AppPreferences) -> Void) {
        var next = currentConfigSnapshot()
        mutate(&next.preferences)
        persistAndNotify(next)
    }

    public func addRepository(at path: String, vcsType: VcsType? = nil, authConfig: RepoAuthConfig = RepoAuthConfig()) async throws -> RepositoryEntry {
        let norm = PathUtils.normalize(path)
        var detectedType = vcsType
        var rootPath = norm

        if detectedType == nil {
            if let gitRoot = await gitProvider.detectRepositoryRoot(for: norm) {
                detectedType = .git
                rootPath = gitRoot
            } else if let svnRoot = await svnProvider.detectRepositoryRoot(for: norm) {
                detectedType = .svn
                rootPath = svnRoot
            }
        } else if detectedType == .git {
            if let gitRoot = await gitProvider.detectRepositoryRoot(for: norm) {
                rootPath = gitRoot
            }
        } else if detectedType == .svn {
            if let svnRoot = await svnProvider.detectRepositoryRoot(for: norm) {
                rootPath = svnRoot
            }
        }

        guard let finalType = detectedType else {
            throw VcsError.invalidRepository(norm)
        }

        var next = currentConfigSnapshot()
        next.excludedPaths.removeAll { !$0.contains("://") && PathUtils.normalize($0) == rootPath }

        if let idx = next.repositories.firstIndex(where: { !$0.isRemote && $0.path == rootPath }) {
            next.repositories[idx].isAutoDiscovered = false
            next.repositories[idx].parentRootPath = nil
            persistAndNotify(next)
            return next.repositories[idx]
        }

        let entry = RepositoryEntry(
            path: rootPath,
            vcsType: finalType,
            isAutoDiscovered: false,
            authConfig: authConfig
        )
        next.repositories.append(entry)
        next.repositories = RepositoryEntry.sortedForDisplay(next.repositories)
        persistAndNotify(next)
        return entry
    }

    @discardableResult
    public func addRemoteRepository(
        host: SSHHostConfig,
        path: String,
        vcsType: VcsType,
        name: String? = nil,
        authConfig: RepoAuthConfig = RepoAuthConfig()
    ) -> RepositoryEntry {
        let entry = RepositoryEntry(
            path: path,
            name: name,
            vcsType: vcsType,
            isAutoDiscovered: false,
            parentRootPath: nil,
            authConfig: authConfig,
            starCount: 0,
            remoteHost: host
        )
        var next = currentConfigSnapshot()
        next.excludedPaths.removeAll { $0 == entry.storageKey }

        if let idx = next.repositories.firstIndex(where: { $0.storageKey == entry.storageKey }) {
            next.repositories[idx].isAutoDiscovered = false
            next.repositories[idx].parentRootPath = nil
            next.repositories[idx].vcsType = vcsType
            persistAndNotify(next)
            return next.repositories[idx]
        }

        next.repositories.append(entry)
        next.repositories = RepositoryEntry.sortedForDisplay(next.repositories)
        persistAndNotify(next)
        return entry
    }

    public func setStarCount(id: UUID, count: Int) {
        var next = currentConfigSnapshot()
        guard let idx = next.repositories.firstIndex(where: { $0.id == id }) else { return }
        next.repositories[idx].starCount = RepositoryEntry.clampStarCount(count)
        next.repositories = RepositoryEntry.sortedForDisplay(next.repositories)
        persistAndNotify(next)
    }

    public func toggleStar(id: UUID) {
        var next = currentConfigSnapshot()
        guard let idx = next.repositories.firstIndex(where: { $0.id == id }) else { return }
        next.repositories[idx].starCount = next.repositories[idx].starCount > 0 ? 0 : 1
        next.repositories = RepositoryEntry.sortedForDisplay(next.repositories)
        persistAndNotify(next)
    }

    public func removeRepository(id: UUID) {
        var next = currentConfigSnapshot()
        if let removed = next.repositories.first(where: { $0.id == id }) {
            storage.removeStatusSnapshot(for: removed.storageKey)
            if removed.isAutoDiscovered && !next.excludedPaths.contains(removed.storageKey) {
                next.excludedPaths.append(removed.storageKey)
            }
        }
        next.repositories.removeAll { $0.id == id }
        persistAndNotify(next)
    }

    public func excludeRepository(at path: String) {
        let norm = PathUtils.normalize(path)
        var next = currentConfigSnapshot()
        if !next.excludedPaths.contains(norm) {
            next.excludedPaths.append(norm)
        }
        next.repositories.removeAll { !$0.isRemote && $0.path == norm }
        storage.removeStatusSnapshot(for: norm)
        persistAndNotify(next)
    }

    public func removeExclusion(path: String) {
        let norm = path.contains("://") ? path : PathUtils.normalize(path)
        var next = currentConfigSnapshot()
        next.excludedPaths.removeAll { $0 == norm }
        persistAndNotify(next)
    }

    public func updateAuthConfig(for repoPath: String, authConfig: RepoAuthConfig) {
        let norm = PathUtils.normalize(repoPath)
        var next = currentConfigSnapshot()
        if let idx = next.repositories.firstIndex(where: { !$0.isRemote && $0.path == norm }) {
            next.repositories[idx].authConfig = authConfig
            persistAndNotify(next)
        }
    }

    public func addWorkspaceRoot(at path: String, maxDepth: Int = 3) -> [RepositoryEntry] {
        let norm = PathUtils.normalize(path)
        var next = currentConfigSnapshot()
        if !next.workspaceRoots.contains(where: { !$0.isRemote && $0.path == norm }) {
            next.workspaceRoots.append(WorkspaceScanRoot(path: norm, maxDepth: maxDepth, enabled: true))
        }
        let discovered = discoverRepositories(in: next.workspaceRoots, excludedPaths: next.excludedPaths, existing: next.repositories)
        next.repositories = discovered
        persistAndNotify(next)
        return discovered
    }

    public func removeWorkspaceRoot(id: UUID) {
        var next = currentConfigSnapshot()
        guard let root = next.workspaceRoots.first(where: { $0.id == id }) else { return }
        next.workspaceRoots.removeAll { $0.id == id }
        let removedAuto = next.repositories.filter {
            $0.isAutoDiscovered && $0.parentRootPath == root.path && $0.remoteHost == root.remoteHost
        }
        for repo in removedAuto {
            storage.removeStatusSnapshot(for: repo.storageKey)
        }
        next.repositories.removeAll {
            $0.isAutoDiscovered && $0.parentRootPath == root.path && $0.remoteHost == root.remoteHost
        }
        persistAndNotify(next)
    }

    @discardableResult
    public func applyRemoteScanResult(_ result: SSHRemoteScanResult, maxDepth: Int = 3) -> [RepositoryEntry] {
        var next = currentConfigSnapshot()
        let rootCandidate = WorkspaceScanRoot(
            path: result.resolvedRootPath,
            maxDepth: maxDepth,
            enabled: true,
            remoteHost: result.host
        )
        if let rootIdx = next.workspaceRoots.firstIndex(where: { $0.storageKey == rootCandidate.storageKey }) {
            next.workspaceRoots[rootIdx].maxDepth = rootCandidate.maxDepth
            next.workspaceRoots[rootIdx].enabled = true
        } else {
            next.workspaceRoots.append(rootCandidate)
        }

        let normalizedExcluded = Set(next.excludedPaths.map { $0.contains("://") ? $0 : PathUtils.normalize($0) })
        let previousByKey = Dictionary(next.repositories.map { ($0.storageKey, $0) }, uniquingKeysWith: { first, _ in first })

        var keptRepos: [RepositoryEntry] = []
        var staleKeys: [String] = []
        for repo in next.repositories {
            if repo.isAutoDiscovered
                && repo.remoteHost == result.host
                && repo.parentRootPath == result.resolvedRootPath {
                staleKeys.append(repo.storageKey)
            } else {
                keptRepos.append(repo)
            }
        }

        var byKey = Dictionary(keptRepos.map { ($0.storageKey, $0) }, uniquingKeysWith: { first, _ in first })
        for disc in result.discoveredRepositories {
            let candidate = RepositoryEntry(
                path: disc.path,
                vcsType: disc.vcsType,
                isAutoDiscovered: true,
                parentRootPath: result.resolvedRootPath,
                remoteHost: result.host
            )
            if normalizedExcluded.contains(candidate.storageKey) { continue }
            if byKey[candidate.storageKey] != nil { continue }

            let prev = previousByKey[candidate.storageKey]
            byKey[candidate.storageKey] = RepositoryEntry(
                id: prev?.id ?? UUID(),
                path: disc.path,
                vcsType: disc.vcsType,
                isAutoDiscovered: true,
                parentRootPath: result.resolvedRootPath,
                authConfig: prev?.authConfig ?? RepoAuthConfig(),
                starCount: prev?.starCount ?? 0,
                remoteHost: result.host
            )
        }

        for oldKey in staleKeys where byKey[oldKey] == nil {
            storage.removeStatusSnapshot(for: oldKey)
        }

        let updated = RepositoryEntry.sortedForDisplay(Array(byKey.values))
        next.repositories = updated
        persistAndNotify(next)
        return updated
    }

    @discardableResult
    public func rescanRemoteWorkspaceRoot(_ root: WorkspaceScanRoot) async throws -> SSHRemoteScanResult {
        guard let host = root.remoteHost else {
            throw VcsError.invalidState("Workspace root is local, not an SSH remote root.")
        }
        let result = try await SSHWorkspaceScanner.scan(
            host: host,
            rootPath: root.path,
            maxDepth: root.maxDepth
        )
        _ = applyRemoteScanResult(result, maxDepth: root.maxDepth)
        return result
    }

    public func rescanAllRemoteWorkspaceRoots() async -> (results: [SSHRemoteScanResult], failures: [(WorkspaceScanRoot, String)]) {
        let cfg = currentConfigSnapshot()
        let remoteRoots = cfg.workspaceRoots.filter { $0.enabled && $0.isRemote }
        guard !remoteRoots.isEmpty else { return ([], []) }

        var results: [SSHRemoteScanResult] = []
        var failures: [(WorkspaceScanRoot, String)] = []

        for root in remoteRoots {
            do {
                let scanResult = try await rescanRemoteWorkspaceRoot(root)
                results.append(scanResult)
            } catch {
                failures.append((root, error.localizedDescription))
            }
        }
        return (results, failures)
    }

    @discardableResult
    public func rescanWorkspaceRoots() -> [RepositoryEntry] {
        var next = currentConfigSnapshot()
        let discovered = discoverRepositories(in: next.workspaceRoots, excludedPaths: next.excludedPaths, existing: next.repositories)
        next.repositories = discovered
        persistAndNotify(next)
        return discovered
    }

    /// Pure local discovery scan used by both production and unit tests. (Remote SSH roots are preserved as-is.)
    public func discoverRepositories(
        in roots: [WorkspaceScanRoot],
        excludedPaths: [String],
        existing: [RepositoryEntry]
    ) -> [RepositoryEntry] {
        let normalizedExcluded = Set(excludedPaths.map { $0.contains("://") ? $0 : PathUtils.normalize($0) })
        let preserved = existing.filter { entry in
            if entry.isRemote {
                return !normalizedExcluded.contains(entry.storageKey)
            }
            return !entry.isAutoDiscovered && !normalizedExcluded.contains(entry.path)
        }
        var byKey: [String: RepositoryEntry] = Dictionary(uniqueKeysWithValues: preserved.map { ($0.storageKey, $0) })

        // Preserve auth configs, starred flags, and UUIDs for previously discovered local repos
        let previousByKey = Dictionary(existing.map { ($0.storageKey, $0) }, uniquingKeysWith: { first, _ in first })

        let fm = FileManager.default
        let skippedNames: Set<String> = [
            ".git", ".svn", "node_modules", "build", "DerivedData", ".build", ".swiftpm", "Pods", "target"
        ]

        func scan(dir: URL, rootPath: String, currentDepth: Int, maxDepth: Int) {
            let norm = PathUtils.normalize(dir.path)
            if normalizedExcluded.contains(norm) { return }

            let gitMarker = dir.appendingPathComponent(".git")
            if fm.fileExists(atPath: gitMarker.path) {
                if byKey[norm] == nil {
                    let prev = previousByKey[norm]
                    byKey[norm] = RepositoryEntry(
                        id: prev?.id ?? UUID(),
                        path: norm,
                        vcsType: .git,
                        isAutoDiscovered: true,
                        parentRootPath: rootPath,
                        authConfig: prev?.authConfig ?? RepoAuthConfig(),
                        starCount: prev?.starCount ?? 0
                    )
                }
                return // Do not recurse inside a git repo unless configured manually as submodule
            }

            let svnMarker = dir.appendingPathComponent(".svn")
            if fm.fileExists(atPath: svnMarker.path) {
                if byKey[norm] == nil {
                    let prev = previousByKey[norm]
                    byKey[norm] = RepositoryEntry(
                        id: prev?.id ?? UUID(),
                        path: norm,
                        vcsType: .svn,
                        isAutoDiscovered: true,
                        parentRootPath: rootPath,
                        authConfig: prev?.authConfig ?? RepoAuthConfig(),
                        starCount: prev?.starCount ?? 0
                    )
                }
                return
            }

            guard currentDepth < maxDepth else { return }
            guard let children = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) else { return }

            for child in children {
                let name = child.lastPathComponent
                if skippedNames.contains(name) { continue }
                let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if values?.isSymbolicLink == true { continue }
                if values?.isDirectory == true {
                    scan(dir: child, rootPath: rootPath, currentDepth: currentDepth + 1, maxDepth: maxDepth)
                }
            }
        }

        for root in roots where root.enabled && !root.isRemote {
            let rootURL = URL(fileURLWithPath: root.path)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue {
                scan(dir: rootURL, rootPath: root.path, currentDepth: 0, maxDepth: root.maxDepth)
            }
        }

        return RepositoryEntry.sortedForDisplay(Array(byKey.values))
    }

    public func currentConfigSnapshot() -> SharedConfig {
        lock.lock()
        defer { lock.unlock() }
        return storage.loadConfig()
    }

    private func persistAndNotify(_ next: SharedConfig) {
        lock.lock()
        try? storage.saveConfig(next)
        lock.unlock()

        if Thread.isMainThread {
            self.config = next
        } else {
            DispatchQueue.main.async {
                self.config = next
            }
        }
        AppConstants.postDistributed(.configDidUpdate)
    }
}
