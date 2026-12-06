import XCTest
import Foundation
@testable import RepoShellShared
@testable import RepoShellVcs
@testable import RepoShellServices

final class SSHRemoteWorkspaceTests: XCTestCase {

    private var tempRoot: URL!
    private var storage: SharedStorage!
    private var manager: RepositoryManager!

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("reposhell-ssh-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        storage = SharedStorage(baseDirectoryURL: tempRoot.appendingPathComponent("group", isDirectory: true))
        let prefs = AppPreferences(useBundledGit: false, externalGitPath: "/usr/bin/git")
        let git = GitProvider(preferencesProvider: { prefs })
        let svn = SvnProvider(preferencesProvider: { prefs })
        manager = RepositoryManager(storage: storage, gitProvider: git, svnProvider: svn)
    }

    override func tearDown() async throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testRemotePathNormalizationAndRepoHashing() {
        XCTAssertEqual(PathUtils.normalizeRemotePath("~/work//proj/../repo/"), "~/work/repo")
        XCTAssertEqual(PathUtils.normalizeRemotePath("~"), "~")
        XCTAssertEqual(PathUtils.normalizeRemotePath("~/."), "~")
        XCTAssertEqual(PathUtils.normalizeRemotePath("/Users/alice//code/./app/"), "/Users/alice/code/app")
        XCTAssertEqual(PathUtils.normalizeRemotePath("/"), "/")

        let remoteKeyA = "ssh://alice@mac-mini/~/work"
        let remoteKeyB = "ssh://alice@mac-mini/\(NSHomeDirectory())/work"
        XCTAssertNotEqual(PathUtils.repoHash(for: remoteKeyA), PathUtils.repoHash(for: remoteKeyB))
    }

    func testHostConfigAndCodableIsolation() throws {
        let parsed = SSHHostConfig(host: "alice@mac-mini.local:2222")
        XCTAssertEqual(parsed.user, "alice")
        XCTAssertEqual(parsed.host, "mac-mini.local")
        XCTAssertEqual(parsed.port, 2222)
        XCTAssertEqual(parsed.sshDestination, "alice@mac-mini.local")
        XCTAssertEqual(parsed.displayLabel, "alice@mac-mini.local:2222")
        XCTAssertEqual(parsed.normalizedKey, "alice@mac-mini.local:2222")

        // Legacy JSON missing remoteHost must decode cleanly
        let legacyRepoJSON = """
        {
          "path": "/tmp/legacy-repo",
          "vcsType": "git"
        }
        """.data(using: .utf8)!
        let legacyRepo = try JSONDecoder().decode(RepositoryEntry.self, from: legacyRepoJSON)
        XCTAssertNil(legacyRepo.remoteHost)
        XCTAssertFalse(legacyRepo.isRemote)

        let legacyRootJSON = """
        {
          "path": "/tmp/workspace",
          "maxDepth": 2
        }
        """.data(using: .utf8)!
        let legacyRoot = try JSONDecoder().decode(WorkspaceScanRoot.self, from: legacyRootJSON)
        XCTAssertNil(legacyRoot.remoteHost)
        XCTAssertTrue(legacyRoot.enabled)

        // Same path on local vs remote must stay distinct and never match local paths
        let host = SSHHostConfig(host: "mac-studio", user: "dev")
        let localEntry = RepositoryEntry(path: "/Users/shared/project", vcsType: .git)
        let remoteEntry = RepositoryEntry(path: "/Users/shared/project", vcsType: .git, remoteHost: host)
        XCTAssertNotEqual(localEntry.storageKey, remoteEntry.storageKey)
        XCTAssertEqual(remoteEntry.displayPath, "dev@mac-studio:/Users/shared/project")

        let cfgRemoteOnly = SharedConfig(repositories: [remoteEntry])
        XCTAssertNil(cfgRemoteOnly.matchingRepository(for: "/Users/shared/project/file.swift"))
        XCTAssertEqual(cfgRemoteOnly.matchingRepository(forStorageKey: remoteEntry.storageKey), remoteEntry)

        let snap = RepoStatusSnapshot(
            repoPath: "/Users/shared/project",
            vcsType: .svn,
            branchName: "trunk",
            fileStatuses: ["foo.txt": .modified],
            remoteHost: host
        )
        XCTAssertEqual(snap.storageKey, "ssh://dev@mac-studio/Users/shared/project")
        try storage.saveStatusSnapshot(snap)
        XCTAssertEqual(storage.loadStatusSnapshot(for: snap.storageKey)?.branchName, "trunk")
        XCTAssertNil(storage.loadStatusSnapshot(for: "/Users/shared/project"))
    }

    func testSSHConfigParser() {
        let sample = """
        # Global wildcard ignored
        Host *
          ServerAliveInterval 30

        Host *.internal !bastion.internal
          User ops

        Host mac-mini # inline comment
          HostName 192.168.1.50
          User alice
          Port 2200
          IdentityFile ~/.ssh/id_mini

        Host linux-box staging=box
          HostName=10.0.0.12
          User=bob

        Match host 10.0.0.* exec "true"
          User matchuser

        Host "quoted-host"
          HostName 10.0.0.99
        """

        let entries = SSHConfigParser.parse(content: sample)
        XCTAssertEqual(entries.map(\.alias), ["mac-mini", "linux-box", "staging=box", "quoted-host"])
        XCTAssertEqual(entries[0].hostName, "192.168.1.50")
        XCTAssertEqual(entries[0].user, "alice")
        XCTAssertEqual(entries[0].port, 2200)
        XCTAssertEqual(entries[0].identityFile, "~/.ssh/id_mini")
        XCTAssertEqual(entries[1].hostName, "10.0.0.12")
        XCTAssertEqual(entries[1].user, "bob")
        XCTAssertEqual(entries[3].hostName, "10.0.0.99")
    }

    func testSSHCommandRunnerQuotingAndScriptBuilder() {
        XCTAssertEqual(SSHCommandRunner.shellQuote("it's ok"), "'it'\\''s ok'")
        let script = SSHCommandRunner.buildCommandScript(
            executable: "git",
            arguments: ["commit", "-m", "hello 'world'"],
            workingDirectory: "/Users/alice/my repo",
            environment: [
                "GIT_TERMINAL_PROMPT": "0",
                "BAD;KEY": "ignored"
            ]
        )
        XCTAssertTrue(script.contains("/opt/homebrew/bin:/usr/local/bin"))
        XCTAssertTrue(script.contains("cd -- '/Users/alice/my repo'"))
        XCTAssertTrue(script.contains("LC_ALL=en_US.UTF-8"))
        XCTAssertTrue(script.contains("GIT_TERMINAL_PROMPT='0'"))
        XCTAssertFalse(script.contains("BAD;KEY"))
        XCTAssertTrue(script.contains("'git' 'commit' '-m' 'hello '\\''world'\\'''"))
    }

    func testScannerToolAvailabilityAndWarnings() throws {
        let host = SSHHostConfig(host: "remote-mac", user: "dev")

        // 1. Both git & svn installed
        let bothOut = """
        ROOT\t/Users/dev/代码 目录
        TOOL\tgit\t1
        TOOL\tsvn\t1
        REPO\tgit\t/Users/dev/代码 目录/git app
        REPO\tsvn\t/Users/dev/代码 目录/svn wc
        """
        let both = try SSHWorkspaceScanner.parseScanOutput(bothOut, host: host)
        XCTAssertEqual(both.resolvedRootPath, "/Users/dev/代码 目录")
        XCTAssertTrue(both.warnings.isEmpty)
        XCTAssertEqual(both.discoveredRepositories.count, 2)
        XCTAssertEqual(both.skippedGitCount, 0)
        XCTAssertEqual(both.skippedSvnCount, 0)

        // 2. Git installed, SVN missing
        let gitOnlyOut = """
        ROOT\t/Users/dev/work
        TOOL\tgit\t1
        TOOL\tsvn\t0
        REPO\tgit\t/Users/dev/work/app1
        REPO\tsvn\t/Users/dev/work/svn1
        """
        let gitOnly = try SSHWorkspaceScanner.parseScanOutput(gitOnlyOut, host: host)
        XCTAssertEqual(gitOnly.discoveredRepositories, [SSHRemoteDiscoveredRepo(path: "/Users/dev/work/app1", vcsType: .git)])
        XCTAssertEqual(gitOnly.skippedGitCount, 0)
        XCTAssertEqual(gitOnly.skippedSvnCount, 1)
        XCTAssertEqual(gitOnly.warnings.count, 1)
        XCTAssertTrue(gitOnly.warnings[0].lowercased().contains("svn"))

        // 3. SVN installed, Git missing
        let svnOnlyOut = """
        ROOT\t/Users/dev/work
        TOOL\tgit\t0
        TOOL\tsvn\t1
        REPO\tgit\t/Users/dev/work/app1
        REPO\tgit\t/Users/dev/work/app2
        REPO\tsvn\t/Users/dev/work/svn1
        """
        let svnOnly = try SSHWorkspaceScanner.parseScanOutput(svnOnlyOut, host: host)
        XCTAssertEqual(svnOnly.discoveredRepositories, [SSHRemoteDiscoveredRepo(path: "/Users/dev/work/svn1", vcsType: .svn)])
        XCTAssertEqual(svnOnly.skippedGitCount, 2)
        XCTAssertEqual(svnOnly.skippedSvnCount, 0)
        XCTAssertEqual(svnOnly.warnings.count, 1)
        XCTAssertTrue(svnOnly.warnings[0].lowercased().contains("git"))

        // 4. Neither git nor svn installed
        let neitherOut = """
        ROOT\t/Users/dev/work
        TOOL\tgit\t0
        TOOL\tsvn\t0
        REPO\tgit\t/Users/dev/work/app1
        REPO\tsvn\t/Users/dev/work/svn1
        """
        let neither = try SSHWorkspaceScanner.parseScanOutput(neitherOut, host: host)
        XCTAssertTrue(neither.discoveredRepositories.isEmpty)
        XCTAssertEqual(neither.skippedGitCount, 1)
        XCTAssertEqual(neither.skippedSvnCount, 1)
        XCTAssertEqual(neither.warnings.count, 1)

        // 5. Missing root directory throws
        XCTAssertThrowsError(try SSHWorkspaceScanner.parseScanOutput("ERR_NOT_FOUND\t/missing\n", host: host))

        // 6. Probe single repo when marker exists but git missing
        let probeMissingGit = try SSHWorkspaceScanner.parseProbeOutput("""
        ROOT\t/Users/dev/work/repoA
        TOOL\tgit\t0
        TOOL\tsvn\t1
        MARKER\tgit\t/Users/dev/work/repoA
        """, host: host)
        XCTAssertNil(probeMissingGit.repository)
        XCTAssertNotNil(probeMissingGit.warning)
        XCTAssertTrue(probeMissingGit.warning?.lowercased().contains("git") == true)
    }

    @MainActor
    func testRepositoryManagerRemoteScanLifecycleAndIsolation() throws {
        // Prepare a real local git repo with exact same path concept (isolated via local temp folder)
        let localParent = tempRoot.appendingPathComponent("local-work", isDirectory: true)
        let localRepo = localParent.appendingPathComponent("same-name", isDirectory: true)
        try FileManager.default.createDirectory(at: localRepo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        _ = manager.addWorkspaceRoot(at: localParent.path, maxDepth: 2)
        XCTAssertEqual(manager.config.repositories.count, 1)

        let host = SSHHostConfig(host: "mac-mini.local", user: "dev")
        let scan1 = SSHRemoteScanResult(
            host: host,
            resolvedRootPath: "/Users/dev/work",
            availability: SSHRemoteToolAvailability(hasGit: true, hasSvn: true),
            discoveredRepositories: [
                SSHRemoteDiscoveredRepo(path: localRepo.path, vcsType: .git),
                SSHRemoteDiscoveredRepo(path: "/Users/dev/work/svn-wc", vcsType: .svn)
            ]
        )

        let afterScan1 = manager.applyRemoteScanResult(scan1, maxDepth: 3)
        XCTAssertEqual(afterScan1.count, 3)
        XCTAssertEqual(manager.config.workspaceRoots.count, 2)
        let remoteRoot = manager.config.workspaceRoots.first { $0.isRemote }
        XCTAssertEqual(remoteRoot?.path, "/Users/dev/work")

        // Star remote svn repo with 3 stars and verify local discoverRepositories preserves remote entries + starCount
        let remoteSvn = try XCTUnwrap(afterScan1.first { $0.isRemote && $0.vcsType == .svn })
        manager.setStarCount(id: remoteSvn.id, count: 3)
        _ = manager.rescanWorkspaceRoots()
        XCTAssertEqual(manager.config.repositories.first(where: { $0.id == remoteSvn.id })?.starCount, 3)
        XCTAssertEqual(manager.config.repositories.first(where: { $0.id == remoteSvn.id })?.isStarred, true)

        // Manual rescan of remote root drops stale repo, adds new one, preserves starCount on remoteSvn & keeps highest-star repo first
        let scan2 = SSHRemoteScanResult(
            host: host,
            resolvedRootPath: "/Users/dev/work",
            availability: SSHRemoteToolAvailability(hasGit: true, hasSvn: true),
            discoveredRepositories: [
                SSHRemoteDiscoveredRepo(path: "/Users/dev/work/svn-wc", vcsType: .svn),
                SSHRemoteDiscoveredRepo(path: "/Users/dev/work/new-git", vcsType: .git)
            ]
        )
        let afterScan2 = manager.applyRemoteScanResult(scan2, maxDepth: 4)
        XCTAssertEqual(afterScan2.filter { $0.isRemote }.count, 2)
        XCTAssertEqual(afterScan2.first?.id, remoteSvn.id)
        XCTAssertEqual(afterScan2.first(where: { $0.id == remoteSvn.id })?.starCount, 3)
        XCTAssertEqual(afterScan2.filter { !$0.isRemote }.count, 1)
        XCTAssertEqual(manager.config.workspaceRoots.first(where: { $0.isRemote })?.maxDepth, 4)

        // Removing auto-discovered remote repo adds its storageKey to excludedPaths; subsequent rescan honors exclusion
        manager.removeRepository(id: remoteSvn.id)
        XCTAssertTrue(manager.config.excludedPaths.contains(remoteSvn.storageKey))
        let afterRescanExcluded = manager.applyRemoteScanResult(scan2, maxDepth: 4)
        XCTAssertFalse(afterRescanExcluded.contains(where: { $0.id == remoteSvn.id }))

        // Adding manual remote repo overrides auto-discovered flag
        let manualRemote = manager.addRemoteRepository(host: host, path: "/Users/dev/manual-repo", vcsType: .svn)
        XCTAssertFalse(manualRemote.isAutoDiscovered)
        XCTAssertEqual(manualRemote.remoteHost, host)

        // Removing remote workspace root removes only auto-discovered repos of that root, keeping manual + local repos
        let remoteRootID = try XCTUnwrap(manager.config.workspaceRoots.first(where: { $0.isRemote })?.id)
        manager.removeWorkspaceRoot(id: remoteRootID)
        XCTAssertFalse(manager.config.workspaceRoots.contains { $0.id == remoteRootID })
        XCTAssertEqual(manager.config.repositories.filter { $0.isRemote }.map(\.path), ["/Users/dev/manual-repo"])
        XCTAssertEqual(manager.config.repositories.filter { !$0.isRemote }.count, 1)
    }
}
