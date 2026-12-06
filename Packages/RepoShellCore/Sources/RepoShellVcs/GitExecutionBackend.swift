import Foundation
import RepoShellShared

public struct GitFileStat: Equatable, Sendable {
    public var exists: Bool
    public var isDirectory: Bool
    public var fileSize: Int64?
    public var modificationDate: Date?

    public init(
        exists: Bool,
        isDirectory: Bool = false,
        fileSize: Int64? = nil,
        modificationDate: Date? = nil
    ) {
        self.exists = exists
        self.isDirectory = isDirectory
        self.fileSize = fileSize
        self.modificationDate = modificationDate
    }
}

public protocol GitExecutionBackend: Sendable {
    var isRemote: Bool { get }

    func runGit(
        repoPath: String?,
        arguments: [String],
        extraEnv: [String: String],
        standardInput: Data?,
        onOutputLine: (@Sendable (String, Bool) -> Void)?
    ) async throws -> ProcessOutput

    func detectRepoState(repoPath: String) async -> VcsRepoState
    func statFiles(paths: [String]) async -> [String: GitFileStat]
    func fileExists(paths: [String]) async -> [String: Bool]
    func readFile(path: String, maxBytes: Int) async throws -> Data?
    func writeFile(path: String, data: Data) async throws
    func deleteFiles(paths: [String], insideRepo: String, useTrash: Bool) async throws
}

public final class LocalGitExecutionBackend: GitExecutionBackend, @unchecked Sendable {
    public let isRemote: Bool = false

    private let preferencesProvider: @Sendable () -> AppPreferences
    private let bundle: Bundle

    public init(
        preferencesProvider: @escaping @Sendable () -> AppPreferences = { SharedStorage.shared.loadConfig().preferences },
        bundle: Bundle = .main
    ) {
        self.preferencesProvider = preferencesProvider
        self.bundle = bundle
    }

    public func runGit(
        repoPath: String?,
        arguments: [String],
        extraEnv: [String: String] = [:],
        standardInput: Data? = nil,
        onOutputLine: (@Sendable (String, Bool) -> Void)? = nil
    ) async throws -> ProcessOutput {
        let resolved = try GitExecutableResolver.resolve(preferences: preferencesProvider(), bundle: bundle)
        var mergedEnv = resolved.extraEnvironment
        mergedEnv["GIT_TERMINAL_PROMPT"] = "0"
        for (k, v) in extraEnv {
            mergedEnv[k] = v
        }

        let workDir = repoPath.map { URL(fileURLWithPath: PathUtils.normalize($0)) }
        return try await ProcessRunner.run(
            executableURL: resolved.executableURL,
            arguments: arguments,
            workingDirectory: workDir,
            environment: mergedEnv,
            standardInputData: standardInput,
            onOutputLine: onOutputLine
        )
    }

    public func detectRepoState(repoPath: String) async -> VcsRepoState {
        Self.detectLocalRepoState(repoPath: repoPath)
    }

    public static func detectLocalRepoState(repoPath: String) -> VcsRepoState {
        let gitDir = resolveLocalGitDirectory(repoPath: repoPath)
        let fm = FileManager.default
        if fm.fileExists(atPath: gitDir.appendingPathComponent("MERGE_HEAD").path) {
            return .merging
        }
        if fm.fileExists(atPath: gitDir.appendingPathComponent("rebase-merge").path)
            || fm.fileExists(atPath: gitDir.appendingPathComponent("rebase-apply").path) {
            return .rebasing
        }
        if fm.fileExists(atPath: gitDir.appendingPathComponent("CHERRY_PICK_HEAD").path) {
            return .cherryPicking
        }
        if fm.fileExists(atPath: gitDir.appendingPathComponent("REVERT_HEAD").path) {
            return .reverting
        }
        if fm.fileExists(atPath: gitDir.appendingPathComponent("BISECT_LOG").path) {
            return .bisecting
        }
        return .normal
    }

    public static func resolveLocalGitDirectory(repoPath: String) -> URL {
        let norm = PathUtils.normalize(repoPath)
        let dotGit = URL(fileURLWithPath: norm).appendingPathComponent(".git")
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: dotGit.path, isDirectory: &isDir) {
            if isDir.boolValue {
                return dotGit
            }
            // Worktree or submodule: `.git` is a file containing `gitdir: <path>`
            if let text = try? String(contentsOf: dotGit, encoding: .utf8),
               let line = text.components(separatedBy: .newlines).first(where: { $0.hasPrefix("gitdir:") }) {
                let rawTarget = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                if rawTarget.hasPrefix("/") {
                    return URL(fileURLWithPath: rawTarget)
                } else {
                    return URL(fileURLWithPath: norm).appendingPathComponent(rawTarget).standardizedFileURL
                }
            }
        }
        return dotGit
    }

    public func statFiles(paths: [String]) async -> [String: GitFileStat] {
        let fm = FileManager.default
        var result: [String: GitFileStat] = [:]
        result.reserveCapacity(paths.count)
        for path in paths {
            let norm = PathUtils.normalize(path)
            var isDir: ObjCBool = false
            let exists = fm.fileExists(atPath: norm, isDirectory: &isDir)
            if exists, let attrs = try? fm.attributesOfItem(atPath: norm) {
                result[path] = GitFileStat(
                    exists: true,
                    isDirectory: isDir.boolValue,
                    fileSize: attrs[.size] as? Int64,
                    modificationDate: attrs[.modificationDate] as? Date
                )
            } else if let attrs = try? fm.attributesOfItem(atPath: norm) {
                result[path] = GitFileStat(
                    exists: true,
                    isDirectory: false,
                    fileSize: attrs[.size] as? Int64,
                    modificationDate: attrs[.modificationDate] as? Date
                )
            } else {
                result[path] = GitFileStat(exists: false)
            }
        }
        return result
    }

    public func fileExists(paths: [String]) async -> [String: Bool] {
        let fm = FileManager.default
        var result: [String: Bool] = [:]
        result.reserveCapacity(paths.count)
        for path in paths {
            let norm = PathUtils.normalize(path)
            result[path] = fm.fileExists(atPath: norm)
        }
        return result
    }

    public func readFile(path: String, maxBytes: Int) async throws -> Data? {
        let norm = PathUtils.normalize(path)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: norm, isDirectory: &isDir) else {
            return nil
        }
        if isDir.boolValue {
            throw VcsError.invalidState("Path is a directory: \(norm)")
        }
        if let attrs = try? fm.attributesOfItem(atPath: norm),
           let size = attrs[.size] as? NSNumber,
           size.int64Value > Int64(maxBytes) {
            throw VcsError.invalidState("File exceeds maximum transfer size (\(size.int64Value) bytes): \(norm)")
        }
        return try Data(contentsOf: URL(fileURLWithPath: norm))
    }

    public func writeFile(path: String, data: Data) async throws {
        let norm = PathUtils.normalize(path)
        let url = URL(fileURLWithPath: norm)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    public func deleteFiles(paths: [String], insideRepo repoPath: String, useTrash: Bool) async throws {
        let fm = FileManager.default
        let normRepo = PathUtils.normalize(repoPath)

        for rawPath in paths {
            let normPath = PathUtils.normalize(rawPath)
            guard let rel = PathUtils.relativePath(of: normPath, inside: normRepo),
                  !rel.isEmpty else {
                continue
            }
            let exists = fm.fileExists(atPath: normPath) || ((try? fm.attributesOfItem(atPath: normPath)) != nil)
            guard exists else {
                continue
            }
            let url = URL(fileURLWithPath: normPath)
            if useTrash {
                do {
                    try fm.trashItem(at: url, resultingItemURL: nil)
                } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFeatureUnsupportedError {
                    try fm.removeItem(at: url)
                }
            } else {
                try fm.removeItem(at: url)
            }
        }
    }
}
