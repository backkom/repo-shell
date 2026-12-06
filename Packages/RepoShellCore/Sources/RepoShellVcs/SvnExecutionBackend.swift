import Foundation
import RepoShellShared

public protocol SvnExecutionBackend: Sendable {
    var isRemote: Bool { get }

    func resolvedBinaryDisplay(toolName: String) -> String

    func runTool(
        toolName: String,
        arguments: [String],
        workingDirectory: String?,
        environment: [String: String],
        standardInput: Data?,
        onOutputLine: (@Sendable (String, Bool) -> Void)?
    ) async throws -> ProcessOutput

    func runToolWithTempFileArgument(
        toolName: String,
        argumentsBeforeFile: [String],
        argumentsAfterFile: [String],
        fileContent: String,
        workingDirectory: String?,
        environment: [String: String],
        onOutputLine: (@Sendable (String, Bool) -> Void)?
    ) async throws -> ProcessOutput

    func runSvnRawToFile(
        arguments: [String],
        workingDirectory: String?,
        environment: [String: String],
        outputFileURL: URL
    ) async throws -> ProcessOutput

    func hasSvnmucc() async -> Bool
    func pathExists(_ path: String) async -> Bool
    func pathIsDirectory(_ path: String) async -> Bool
    func readFile(path: String, maxBytes: Int) async throws -> Data?
    func deleteFiles(paths: [String], insideRepo: String, useTrash: Bool) async throws
}

public final class LocalSvnExecutionBackend: SvnExecutionBackend, @unchecked Sendable {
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

    public func resolvedExecutable() throws -> ResolvedSvnExecutable {
        try SvnExecutableResolver.resolve(preferences: preferencesProvider(), bundle: bundle)
    }

    public func resolvedBinaryDisplay(toolName: String) -> String {
        toolName
    }

    public func hasSvnmucc() async -> Bool {
        (try? resolvedExecutable())?.svnmuccURL != nil
    }

    public func runTool(
        toolName: String,
        arguments: [String],
        workingDirectory: String?,
        environment: [String: String],
        standardInput: Data? = nil,
        onOutputLine: (@Sendable (String, Bool) -> Void)? = nil
    ) async throws -> ProcessOutput {
        let resolved = try resolvedExecutable()
        let executableURL: URL
        if toolName == "svnmucc" {
            guard let url = resolved.svnmuccURL else {
                throw VcsError.executableNotFound("svnmucc binary not found near \(resolved.executableURL.path)")
            }
            executableURL = url
        } else {
            executableURL = resolved.executableURL
        }

        var mergedEnv = resolved.extraEnvironment
        mergedEnv["LC_ALL"] = "en_US.UTF-8"
        for (k, v) in environment {
            mergedEnv[k] = v
        }

        let workURL = Self.normalizedWorkingDirectoryURL(workingDirectory)
        return try await ProcessRunner.run(
            executableURL: executableURL,
            arguments: arguments,
            workingDirectory: workURL,
            environment: mergedEnv,
            standardInputData: standardInput,
            onOutputLine: onOutputLine
        )
    }

    public func runToolWithTempFileArgument(
        toolName: String,
        argumentsBeforeFile: [String],
        argumentsAfterFile: [String],
        fileContent: String,
        workingDirectory: String?,
        environment: [String: String],
        onOutputLine: (@Sendable (String, Bool) -> Void)? = nil
    ) async throws -> ProcessOutput {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("reposhell-svn-arg-\(UUID().uuidString).txt")
        try fileContent.write(to: tempURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let allArgs = argumentsBeforeFile + [tempURL.path] + argumentsAfterFile
        return try await runTool(
            toolName: toolName,
            arguments: allArgs,
            workingDirectory: workingDirectory,
            environment: environment,
            standardInput: nil,
            onOutputLine: onOutputLine
        )
    }

    public func runSvnRawToFile(
        arguments: [String],
        workingDirectory: String?,
        environment: [String: String],
        outputFileURL: URL
    ) async throws -> ProcessOutput {
        let resolved = try resolvedExecutable()
        var mergedEnv = ProcessInfo.processInfo.environment
        for (k, v) in resolved.extraEnvironment { mergedEnv[k] = v }
        mergedEnv["LC_ALL"] = "en_US.UTF-8"
        for (k, v) in environment { mergedEnv[k] = v }

        let fm = FileManager.default
        let parent = outputFileURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        fm.createFile(atPath: outputFileURL.path, contents: nil)

        let outHandle = try FileHandle(forWritingTo: outputFileURL)
        defer { try? outHandle.close() }

        let errPipe = Pipe()
        let process = Process()
        process.executableURL = resolved.executableURL
        process.arguments = arguments
        process.environment = mergedEnv
        if let workURL = Self.normalizedWorkingDirectoryURL(workingDirectory) {
            process.currentDirectoryURL = workURL
        }
        process.standardOutput = outHandle
        process.standardError = errPipe

        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try process.run()
                    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    cont.resume(returning: ProcessOutput(
                        exitCode: process.terminationStatus,
                        stdoutData: Data(),
                        stderrData: errData
                    ))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    public func pathExists(_ path: String) async -> Bool {
        FileManager.default.fileExists(atPath: PathUtils.normalize(path))
    }

    public func pathIsDirectory(_ path: String) async -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: PathUtils.normalize(path), isDirectory: &isDir) && isDir.boolValue
    }

    public func readFile(path: String, maxBytes: Int) async throws -> Data? {
        let norm = PathUtils.normalize(path)
        guard FileManager.default.fileExists(atPath: norm),
              let handle = FileHandle(forReadingAtPath: norm) else {
            return nil
        }
        defer { try? handle.close() }
        return try handle.read(upToCount: max(0, maxBytes)) ?? Data()
    }

    public func deleteFiles(paths: [String], insideRepo: String, useTrash: Bool) async throws {
        let normRepo = PathUtils.normalize(insideRepo)
        let fm = FileManager.default
        for rawPath in paths {
            let norm = PathUtils.normalize(rawPath)
            guard PathUtils.isPath(norm, insideOrEqualTo: normRepo) else {
                throw VcsError.invalidState("Refusing to delete path outside repository root: \(norm)")
            }
            guard fm.fileExists(atPath: norm) else { continue }
            let url = URL(fileURLWithPath: norm)
            if useTrash {
                try fm.trashItem(at: url, resultingItemURL: nil)
            } else {
                try fm.removeItem(at: url)
            }
        }
    }

    private static func normalizedWorkingDirectoryURL(_ workingDirectory: String?) -> URL? {
        guard let workingDirectory else { return nil }
        let trimmed = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !SvnURLHelper.isRemoteURL(trimmed) else { return nil }
        return URL(fileURLWithPath: PathUtils.normalize(trimmed))
    }
}
