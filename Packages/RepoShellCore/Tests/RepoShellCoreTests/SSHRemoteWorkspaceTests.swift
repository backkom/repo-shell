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

    func testGitCredentialExchange() async throws {
        let accepted = expectation(description: "Git approved the credential")
        let handler = RemoteCredentialHandler { target, previous in
            XCTAssertEqual(target.authority, "example.invalid:10000")
            XCTAssertNil(previous)
            return AskpassIPCResponse(approved: true, username: "leaf", secret: "test $'\\ token")
        } accepted: { _, response in
            XCTAssertEqual(response.username, "leaf")
            accepted.fulfill()
        }
        let exchange = GitCredentialExchange(handler: handler, skipNative: false)
        let helper = SSHCommandRunner.shellQuote(exchange.helper)
        let script = """
        exec 3<&0 </dev/null
        export GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
        credential() { git -c credential.helper= -c credential.helper=\(helper) credential "$1"; }
        reply=$(printf 'protocol=https\\nhost=example.invalid:10000\\n\\n' | credential fill) || exit 1
        printf '%s\\n' "$reply" | credential approve
        """
        let directory = try XCTUnwrap(tempRoot)
        let runResult = try await exchange.run(previousFailures: [:], onOutputLine: nil) { input, callback in
            try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
                workingDirectory: directory, interactiveInput: input, onOutputLine: callback
            )
        }
        XCTAssertEqual(runResult.output.exitCode, 0, runResult.output.stderrString)
        XCTAssertFalse(runResult.hasRejections)
        XCTAssertFalse(runResult.output.stderrString.contains(exchange.marker))
        XCTAssertFalse(runResult.output.stderrString.contains("token"))
        await fulfillment(of: [accepted], timeout: 2)
    }

    func testRemoteCredentialTargetNormalization() throws {
        XCTAssertEqual(RemoteCredentialTarget(url: "https://Example.COM:443/a.git")?.authority, "example.com")
        XCTAssertEqual(RemoteCredentialTarget(url: "http://Example.COM:80/a.git")?.authority, "example.com")
        XCTAssertEqual(RemoteCredentialTarget(url: "svn://Example.COM:3690/trunk")?.authority, "example.com")
        XCTAssertEqual(RemoteCredentialTarget(url: "https://Example.COM:10000/a.git")?.authority, "example.com:10000")
        XCTAssertEqual(RemoteCredentialTarget(url: "https://[::1]:10000/a.git")?.authority, "[::1]:10000")
        XCTAssertEqual(RemoteCredentialTarget(url: "https://[::1]:443/a.git")?.authority, "[::1]")
        XCTAssertNil(RemoteCredentialTarget(url: "https://user:pass@example.com/a.git"))
    }

    func testRemoteCredentialScopeStoreIsolationAndOverrides() throws {
        final class MemoryStore: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [String: String] = [:]

            var store: RemoteSecretStore {
                RemoteSecretStore(
                    read: { service, account in
                        self.lock.withLock { self.values["\(service)|\(account)"] }
                    },
                    save: { secret, service, account in
                        self.lock.withLock { self.values["\(service)|\(account)"] = secret }
                        return true
                    },
                    delete: { service, account in
                        self.lock.withLock { _ = self.values.removeValue(forKey: "\(service)|\(account)") }
                    }
                )
            }
        }

        let memory = MemoryStore()
        let host = SSHHostConfig(host: "111", user: "dev")
        let sharedTarget = try XCTUnwrap(RemoteCredentialTarget(url: "https://leafserver.work:10000/team/repo-a.git"))
        let explicitAliceTarget = try XCTUnwrap(RemoteCredentialTarget(url: "https://alice@leafserver.work:10000/team/repo-a.git"))

        let repoA = RemoteCredentialScope(host: host, vcs: .git, path: "/work/repo-a/", target: sharedTarget, store: memory.store)
        let repoB = RemoteCredentialScope(host: host, vcs: .git, path: "/work/repo-b", target: sharedTarget, store: memory.store)
        let repoAAlice = RemoteCredentialScope(host: host, vcs: .git, path: "/work/repo-a", target: explicitAliceTarget, store: memory.store)

        XCTAssertTrue(repoAAlice.save(AskpassIPCResponse(approved: true, username: "alice", secret: "alice-tok", saveToKeychain: true, shareAcrossRepositories: true)))
        XCTAssertTrue(repoA.save(AskpassIPCResponse(approved: true, username: "bob", secret: "bob-tok", saveToKeychain: true, shareAcrossRepositories: true)))

        // Shared default is bob across both repos, while explicit alice@ URL still resolves alice's token
        XCTAssertEqual(repoB.saved()?.username, "bob")
        XCTAssertEqual(repoB.saved()?.secret, "bob-tok")
        XCTAssertEqual(repoAAlice.saved()?.username, "alice")
        XCTAssertEqual(repoAAlice.saved()?.secret, "alice-tok")

        // Repo-specific override on repoA does not affect repoB
        XCTAssertTrue(repoA.save(AskpassIPCResponse(approved: true, username: "repo-user", secret: "repo-tok", saveToKeychain: true, shareAcrossRepositories: false)))
        XCTAssertEqual(repoA.saved()?.username, "repo-user")
        XCTAssertEqual(repoA.saved()?.secret, "repo-tok")
        XCTAssertEqual(repoB.saved()?.username, "bob")

        // Re-saving a shared credential on repoA clears its stale repo-specific override
        XCTAssertTrue(repoA.save(AskpassIPCResponse(approved: true, username: "carol", secret: "carol-tok", saveToKeychain: true, shareAcrossRepositories: true)))
        XCTAssertEqual(repoA.saved()?.username, "carol")
        XCTAssertEqual(repoA.saved()?.secret, "carol-tok")
        XCTAssertEqual(repoB.saved()?.username, "carol")
    }

    func testGitCredentialExchangeRejectRetryAndCancel() async throws {
        let directory = try XCTUnwrap(tempRoot)

        // 1. Helper-supplied credential rejected -> rejectedHelperCredentials populated
        let helperRejectHandler = RemoteCredentialHandler { _, _ in
            AskpassIPCResponse(approved: true, username: "leaf", secret: "wrong-secret")
        } accepted: { _, _ in
            XCTFail("Rejected credential must not call accepted")
        }
        let helperRejectExchange = GitCredentialExchange(handler: helperRejectHandler, skipNative: true)
        let helperRejectQuoted = SSHCommandRunner.shellQuote(helperRejectExchange.helper)
        let helperRejectScript = """
        exec 3<&0 </dev/null
        export GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
        credential() { git -c credential.helper= -c credential.helper=\(helperRejectQuoted) credential "$1"; }
        reply=$(printf 'protocol=https\\nhost=example.invalid:443\\n\\n' | credential fill) || exit 1
        printf '%s\\n' "$reply" | credential reject
        exit 128
        """
        let helperRejectResult = try await helperRejectExchange.run(previousFailures: [:], onOutputLine: nil) { input, callback in
            try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", helperRejectScript],
                workingDirectory: directory, interactiveInput: input, onOutputLine: callback
            )
        }
        XCTAssertEqual(helperRejectResult.output.exitCode, 128)
        XCTAssertEqual(helperRejectResult.rejectedHelperCredentials, ["https://example.invalid": "leaf"])
        XCTAssertTrue(helperRejectResult.rejectedNativeTargets.isEmpty)

        // 2. Native-only rejection (no prior helper fill) -> rejectedNativeTargets populated
        let nativeRejectExchange = GitCredentialExchange(handler: helperRejectHandler, skipNative: false)
        let nativeRejectQuoted = SSHCommandRunner.shellQuote(nativeRejectExchange.helper)
        let nativeRejectScript = """
        exec 3<&0 </dev/null
        export GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
        credential() { git -c credential.helper= -c credential.helper=\(nativeRejectQuoted) credential "$1"; }
        printf 'protocol=https\\nhost=example.invalid:10000\\nusername=stale\\npassword=old\\n\\n' | credential reject
        exit 128
        """
        let nativeRejectResult = try await nativeRejectExchange.run(previousFailures: [:], onOutputLine: nil) { input, callback in
            try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", nativeRejectScript],
                workingDirectory: directory, interactiveInput: input, onOutputLine: callback
            )
        }
        XCTAssertTrue(nativeRejectResult.rejectedHelperCredentials.isEmpty)
        XCTAssertEqual(nativeRejectResult.rejectedNativeTargets, ["https://example.invalid:10000"])

        // 3. User cancellation throws VcsError.cancelled promptly
        let cancelHandler = RemoteCredentialHandler { _, _ in
            AskpassIPCResponse(approved: false)
        } accepted: { _, _ in }
        let cancelExchange = GitCredentialExchange(handler: cancelHandler, skipNative: true)
        let cancelQuoted = SSHCommandRunner.shellQuote(cancelExchange.helper)
        let cancelScript = """
        exec 3<&0 </dev/null
        export GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
        credential() { git -c credential.helper= -c credential.helper=\(cancelQuoted) credential "$1"; }
        printf 'protocol=https\\nhost=example.invalid:10000\\n\\n' | credential fill >/dev/null
        """
        do {
            _ = try await cancelExchange.run(previousFailures: [:], onOutputLine: nil) { input, callback in
                try await ProcessRunner.run(
                    executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", cancelScript],
                    workingDirectory: directory, interactiveInput: input, onOutputLine: callback
                )
            }
            XCTFail("Expected VcsError.cancelled")
        } catch VcsError.cancelled {
            // Expected
        }

        // 4. gitCommandNeedsRemoteCredentials parsing
        XCTAssertTrue(SSHGitExecutionBackend.gitCommandNeedsRemoteCredentials(["-c", "core.quotepath=false", "push", "origin", "main"]))
        XCTAssertTrue(SSHGitExecutionBackend.gitCommandNeedsRemoteCredentials(["-C", "/tmp/repo", "--no-optional-locks", "fetch"]))
        XCTAssertTrue(SSHGitExecutionBackend.gitCommandNeedsRemoteCredentials(["pull"]))
        XCTAssertTrue(SSHGitExecutionBackend.gitCommandNeedsRemoteCredentials(["clone", "https://example.com/a.git"]))
        XCTAssertTrue(SSHGitExecutionBackend.gitCommandNeedsRemoteCredentials(["ls-remote", "origin"]))
        XCTAssertTrue(SSHGitExecutionBackend.gitCommandNeedsRemoteCredentials(["submodule", "add", "https://example.com/sub.git"]))
        XCTAssertTrue(SSHGitExecutionBackend.gitCommandNeedsRemoteCredentials(["submodule", "update", "--init"]))
        XCTAssertFalse(SSHGitExecutionBackend.gitCommandNeedsRemoteCredentials(["-c", "core.quotepath=false", "status"]))
        XCTAssertFalse(SSHGitExecutionBackend.gitCommandNeedsRemoteCredentials(["commit", "-m", "msg"]))
        XCTAssertFalse(SSHGitExecutionBackend.gitCommandNeedsRemoteCredentials(["diff", "--cached"]))
        XCTAssertFalse(SSHGitExecutionBackend.gitCommandNeedsRemoteCredentials(["submodule", "status"]))
    }

    func testSSHSvnTempFilePasswordSeparationAndRedaction() async throws {
        let redacted = SvnAuthOverrides.commandDisplay(["svn", "commit", "--username", "leaf", "--password", "pass with space '$", "--non-interactive"])
        XCTAssertEqual(redacted, "svn commit --username leaf --password ****** --non-interactive")

        XCTAssertEqual(SSHSvnExecutionBackend.tempFileReadCommand(messageByteCount: 0, hasPassword: true), ": > \"$TMPFILE\"")
        XCTAssertEqual(SSHSvnExecutionBackend.tempFileReadCommand(messageByteCount: 12, hasPassword: true), "dd bs=1 count=12 2>/dev/null > \"$TMPFILE\"")
        XCTAssertEqual(SSHSvnExecutionBackend.tempFileReadCommand(messageByteCount: 12, hasPassword: false), "cat > \"$TMPFILE\"")

        let message = "第一行\nsecond line '$quote'\n"
        let password = "pass with space '$secret\n"
        let msgData = Data(message.utf8)
        let pwdData = Data(password.utf8)
        let msgOut = tempRoot.appendingPathComponent("msg-out.txt")
        let pwdOut = tempRoot.appendingPathComponent("pwd-out.txt")
        let readCmd = SSHSvnExecutionBackend.tempFileReadCommand(messageByteCount: msgData.count, hasPassword: true)
        let script = """
        TMPFILE=\(SSHCommandRunner.shellQuote(msgOut.path))
        \(readCmd) && cat > \(SSHCommandRunner.shellQuote(pwdOut.path))
        """
        let result = try await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", script],
            workingDirectory: tempRoot,
            standardInputData: msgData + pwdData
        )
        XCTAssertEqual(result.exitCode, 0, result.stderrString)
        XCTAssertEqual(try String(contentsOf: msgOut, encoding: .utf8), message)
        XCTAssertEqual(try String(contentsOf: pwdOut, encoding: .utf8), password)
    }

    func testRemoteCredentialScopes() throws {
        let target = try XCTUnwrap(RemoteCredentialTarget(url: "https://leaf@Example.invalid:10000/team/a.git"))
        func scope(_ host: String, _ path: String, _ vcs: VcsType, _ server: RemoteCredentialTarget) -> RemoteCredentialScope {
            RemoteCredentialScope(host: SSHHostConfig(host: host), vcs: vcs, path: path, target: server)
        }
        let first = scope("a", "/one", .git, target)
        let other = scope("a", "/two", .git, target)
        XCTAssertEqual(first.server, other.server)
        XCTAssertNotEqual(first.repository, other.repository)
        XCTAssertNotEqual(first.server, scope("b", "/one", .git, target).server)
        XCTAssertNotEqual(first.server, scope("a", "/one", .svn, target).server)
        let port = try XCTUnwrap(RemoteCredentialTarget(url: "https://example.invalid:10001"))
        XCTAssertNotEqual(first.server, scope("a", "/one", .git, port).server)
        XCTAssertEqual(first.username, "leaf")
    }

    func testSSHPasswordInput() throws {
        var args = ["update", "--password", "first second '$", "--non-interactive"]
        let input = try SSHSvnExecutionBackend.takePassword(from: &args)
        XCTAssertEqual(input, Data("first second '$\n".utf8))
        XCTAssertEqual(args, ["update", "--password-from-stdin", "--non-interactive", "--no-auth-cache"])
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
