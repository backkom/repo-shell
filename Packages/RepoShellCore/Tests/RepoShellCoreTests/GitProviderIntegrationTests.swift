import XCTest
@testable import RepoShellShared
@testable import RepoShellVcs

final class GitProviderIntegrationTests: XCTestCase {

    private var tempRoot: URL!
    private var provider: GitProvider!

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("reposhell-git-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        let prefs = AppPreferences(useBundledGit: false, externalGitPath: "/usr/bin/git")
        provider = GitProvider(preferencesProvider: { prefs })
    }

    override func tearDown() async throws {
        if let tempRoot = tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    private func configureUser(at repoPath: String) async throws {
        _ = try await provider.runGit(repoPath: repoPath, arguments: ["config", "user.name", "RepoShell Tester"])
        _ = try await provider.runGit(repoPath: repoPath, arguments: ["config", "user.email", "tester@reposhell.local"])
    }

    func testStatusDoesNotRewriteIndexWhenFileTimestampChanges() async throws {
        let repoPath = tempRoot.path
        _ = try await provider.initRepository(at: repoPath, bare: false)
        try await configureUser(at: repoPath)
        let file = tempRoot.appendingPathComponent("tracked.txt")
        try "unchanged\n".write(to: file, atomically: true, encoding: .utf8)
        _ = try await provider.commit(
            repoPath: repoPath,
            options: VcsCommitOptions(message: "Initial commit", paths: [file.path])
        )

        let index = tempRoot.appendingPathComponent(".git/index")
        let originalIndex = try Data(contentsOf: index)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -60)],
            ofItemAtPath: file.path
        )

        let status = try await provider.status(
            repoPath: repoPath,
            options: VcsStatusOptions(includeLineStats: true)
        )

        XCTAssertTrue(status.items.isEmpty)
        XCTAssertEqual(try Data(contentsOf: index), originalIndex)
    }

    func testFullBasicAndAdvancedGitWorkflow() async throws {
        let remoteURL = tempRoot.appendingPathComponent("remote.git", isDirectory: true)
        let repoA = tempRoot.appendingPathComponent("repoA", isDirectory: true)
        let repoB = tempRoot.appendingPathComponent("repoB", isDirectory: true)

        // 1. Init bare remote & repoA
        _ = try await provider.initRepository(at: remoteURL.path, bare: true)
        _ = try await provider.initRepository(at: repoA.path, bare: false)
        try await configureUser(at: repoA.path)
        _ = try await provider.runGit(repoPath: repoA.path, arguments: ["checkout", "-b", "main"])
        _ = try await provider.addRemote(repoPath: repoA.path, name: "origin", url: remoteURL.path)

        // 2. Create files (including Chinese & space filename) and commit
        let file1 = repoA.appendingPathComponent("hello.txt")
        let fileCN = repoA.appendingPathComponent("中文 文件.txt")
        try "line 1\nline 2\n".write(to: file1, atomically: true, encoding: .utf8)
        try "你好世界\n".write(to: fileCN, atomically: true, encoding: .utf8)

        let status1 = try await provider.status(repoPath: repoA.path)
        XCTAssertTrue(status1.items.contains(where: { $0.relativePath == "中文 文件.txt" && $0.status == .untracked }))

        _ = try await provider.commit(
            repoPath: repoA.path,
            options: VcsCommitOptions(message: "Initial commit", paths: [file1.path, fileCN.path])
        )

        // 3. Push to bare remote & clone repoB
        _ = try await provider.push(
            repoPath: repoA.path,
            options: GitPushOptions(
                remote: "origin",
                branchMappings: [GitPushBranchMapping(localBranch: "main", remoteBranch: "main")],
                setUpstream: true
            )
        )
        _ = try await provider.clone(options: GitCloneOptions(url: remoteURL.path, destinationPath: repoB.path))
        try await configureUser(at: repoB.path)

        // 4. Amend, notes, blame, repo-browser, export zip
        try "line 1\nline 2 modified\n".write(to: file1, atomically: true, encoding: .utf8)
        _ = try await provider.commit(repoPath: repoA.path, options: VcsCommitOptions(message: "Second commit", paths: [file1.path]))
        _ = try await provider.editHeadCommitMessage(repoPath: repoA.path, newMessage: "Second commit (amended)")

        let log1 = try await provider.log(repoPath: repoA.path, query: VcsLogQuery(limit: 10))
        XCTAssertEqual(log1.count, 2)
        XCTAssertEqual(log1[0].subject, "Second commit (amended)")

        _ = try await provider.editNote(repoPath: repoA.path, commitHash: log1[0].hash, note: "QA verified")
        let logWithNote = try await provider.log(repoPath: repoA.path, query: VcsLogQuery(limit: 10))
        XCTAssertEqual(logWithNote.count, 2)
        XCTAssertEqual(logWithNote[0].hash, log1[0].hash)
        XCTAssertEqual(logWithNote[0].note, "QA verified")

        let blameLines = try await provider.blame(repoPath: repoA.path, path: "hello.txt", revision: "HEAD", ignoreWhitespace: false)
        XCTAssertEqual(blameLines.count, 2)

        let tree = try await provider.listDirectory(repoPath: repoA.path, path: "", revision: "HEAD")
        XCTAssertTrue(tree.contains(where: { $0.name == "hello.txt" }))

        let diffEntries = try await provider.diffRevisions(repoPath: repoA.path, rev1: log1[1].hash, rev2: log1[0].hash)
        XCTAssertEqual(diffEntries.count, 1)
        XCTAssertEqual(diffEntries[0].path, "hello.txt")

        let zipExport = tempRoot.appendingPathComponent("archive.zip")
        _ = try await provider.export(repoPath: repoA.path, revision: "HEAD", destinationPath: zipExport.path, asZip: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: zipExport.path))

        // 5. Stash save & apply/drop
        try "line 1\nline 2 stash\n".write(to: file1, atomically: true, encoding: .utf8)
        _ = try await provider.stashSave(repoPath: repoA.path, message: "wip stash")
        let stashes = try await provider.listStashes(repoPath: repoA.path)
        XCTAssertEqual(stashes.count, 1)
        _ = try await provider.stashApply(repoPath: repoA.path, stashRef: "stash@{0}", pop: true)
        XCTAssertTrue((try String(contentsOf: file1, encoding: .utf8)).contains("stash"))
        _ = try await provider.revert(repoPath: repoA.path, paths: [file1.path])

        // 6. Branch, merge conflict & resolve ours
        _ = try await provider.createBranch(repoPath: repoA.path, name: "feature", checkoutAfter: true)
        try "feature content\n".write(to: file1, atomically: true, encoding: .utf8)
        _ = try await provider.commit(repoPath: repoA.path, options: VcsCommitOptions(message: "Feature change", paths: [file1.path]))

        _ = try await provider.checkout(repoPath: repoA.path, target: "main")
        try "main content\n".write(to: file1, atomically: true, encoding: .utf8)
        _ = try await provider.commit(repoPath: repoA.path, options: VcsCommitOptions(message: "Main change", paths: [file1.path]))

        do {
            _ = try await provider.merge(repoPath: repoA.path, options: GitMergeOptions(sourceRef: "feature"))
            XCTFail("Expected merge conflict")
        } catch {
            XCTAssertEqual(provider.detectRepoState(repoPath: repoA.path), .merging)
        }

        _ = try await provider.resolveConflict(repoPath: repoA.path, path: file1.path, strategy: .ours)
        _ = try await provider.commit(repoPath: repoA.path, options: VcsCommitOptions(message: "Merge feature resolved ours", paths: []))
        XCTAssertEqual(provider.detectRepoState(repoPath: repoA.path), .normal)

        // 7. Tag, Cherry-Pick, Interactive Rebase, Reflog
        _ = try await provider.createTag(repoPath: repoA.path, name: "v0.1.0", target: "HEAD", message: "Tag 0.1.0")
        let refs = try await provider.listReferences(repoPath: repoA.path)
        XCTAssertTrue(refs.contains(where: { $0.kind == .tag && $0.shortName == "v0.1.0" }))

        let reflogEntries = try await provider.reflog(repoPath: repoA.path, ref: "HEAD", limit: 20)
        XCTAssertFalse(reflogEntries.isEmpty)

        // Cherry-pick onto a clean branch
        _ = try await provider.createBranch(repoPath: repoA.path, name: "cherry-test", startPoint: log1[1].hash, checkoutAfter: true)
        let extraFile = repoA.appendingPathComponent("extra.txt")
        try "a\n".write(to: extraFile, atomically: true, encoding: .utf8)
        _ = try await provider.commit(repoPath: repoA.path, options: VcsCommitOptions(message: "C1", paths: [extraFile.path]))
        try "b\n".write(to: extraFile, atomically: true, encoding: .utf8)
        _ = try await provider.commit(repoPath: repoA.path, options: VcsCommitOptions(message: "C2", paths: [extraFile.path]))

        let todo = try await provider.loadRebaseTodo(repoPath: repoA.path, upstream: log1[1].hash)
        XCTAssertEqual(todo.count, 2)
        var modifiedTodo = todo
        modifiedTodo[1].action = .fixup
        _ = try await provider.startInteractiveRebase(repoPath: repoA.path, upstream: log1[1].hash, todoItems: modifiedTodo)
        let afterRebase = try await provider.loadRebaseTodo(repoPath: repoA.path, upstream: log1[1].hash)
        XCTAssertEqual(afterRebase.count, 1)

        // Pull from repoA via bare remote into repoB
        _ = try await provider.checkout(repoPath: repoA.path, target: "main")
        _ = try await provider.push(
            repoPath: repoA.path,
            options: GitPushOptions(
                remote: "origin",
                branchMappings: [GitPushBranchMapping(localBranch: "main", remoteBranch: "main")]
            )
        )
        _ = try await provider.fetch(repoPath: repoB.path, options: GitFetchOptions(remote: "origin"))
        _ = try await provider.pull(repoPath: repoB.path, options: GitPullOptions(remote: "origin", remoteBranch: "main"))
        let contentInB = try String(contentsOf: repoB.appendingPathComponent("hello.txt"), encoding: .utf8)
        XCTAssertTrue(contentInB.contains("main content"))
    }

    func testTransientLocalNetworkErrorDetection() {
        let necpErr = """
        fatal: unable to access 'https://leafserver.work:10000/leaf/repo-shell.git/': Failed to connect to leafserver.work port 10000 after 1 ms: Couldn't connect to server
        """
        XCTAssertTrue(GitProvider.isLikelyTransientLocalNetworkError(stderr: necpErr))
        XCTAssertTrue(GitProvider.isLikelyTransientLocalNetworkError(stderr: "No route to host"))
        XCTAssertFalse(GitProvider.isLikelyTransientLocalNetworkError(stderr: "remote: Invalid username or password.\nfatal: Authentication failed"))
        XCTAssertFalse(GitProvider.isLikelyTransientLocalNetworkError(stderr: "! [rejected] master -> master (non-fast-forward)"))
    }

    func testLogExcludesNotesAndStashRefsEvenWithNewerTimestamps() async throws {
        let repo = tempRoot.appendingPathComponent("notes-stash-repo", isDirectory: true)
        _ = try await provider.initRepository(at: repo.path, bare: false)
        try await configureUser(at: repo.path)

        let file = repo.appendingPathComponent("note.txt")
        try "v1\n".write(to: file, atomically: true, encoding: .utf8)
        _ = try await provider.runGit(repoPath: repo.path, arguments: ["add", "note.txt"])
        let commitEnv = [
            "GIT_AUTHOR_DATE": "2026-01-01T00:00:00Z",
            "GIT_COMMITTER_DATE": "2026-01-01T00:00:00Z",
        ]
        _ = try await provider.runGit(
            repoPath: repo.path,
            arguments: ["commit", "-m", "Base commit"],
            extraEnv: commitEnv
        )
        let headHash = try await provider.runGit(repoPath: repo.path, arguments: ["rev-parse", "HEAD"])
            .stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)

        let noteEnv = [
            "GIT_AUTHOR_DATE": "2026-01-01T00:00:10Z",
            "GIT_COMMITTER_DATE": "2026-01-01T00:00:10Z",
        ]
        _ = try await provider.runGit(
            repoPath: repo.path,
            arguments: ["notes", "add", "-f", "-m", "QA verified", headHash],
            extraEnv: noteEnv
        )

        try "v2\n".write(to: file, atomically: true, encoding: .utf8)
        let stashEnv = [
            "GIT_AUTHOR_DATE": "2026-01-01T00:00:20Z",
            "GIT_COMMITTER_DATE": "2026-01-01T00:00:20Z",
        ]
        _ = try await provider.runGit(
            repoPath: repo.path,
            arguments: ["stash", "push", "-m", "wip stash"],
            extraEnv: stashEnv
        )

        let logs = try await provider.log(repoPath: repo.path, query: VcsLogQuery(limit: 10))
        XCTAssertEqual(logs.count, 1)
        XCTAssertEqual(logs[0].hash, headHash)
        XCTAssertEqual(logs[0].subject, "Base commit")
        XCTAssertEqual(logs[0].note, "QA verified")
    }

    func testPartialCommitAndAmendDoNotSweepUnselectedStagedFiles() async throws {
        let repo = tempRoot.appendingPathComponent("partial-commit-repo", isDirectory: true)
        _ = try await provider.initRepository(at: repo.path, bare: false)
        try await configureUser(at: repo.path)

        let fileA = repo.appendingPathComponent("a.txt")
        let fileB = repo.appendingPathComponent("b.txt")
        let fileC = repo.appendingPathComponent("c.txt")
        try "v1\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "v1\n".write(to: fileB, atomically: true, encoding: .utf8)
        try "v1\n".write(to: fileC, atomically: true, encoding: .utf8)
        _ = try await provider.commit(repoPath: repo.path, options: VcsCommitOptions(message: "init", paths: [fileA.path, fileB.path, fileC.path]))

        try "v2\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "v2\n".write(to: fileB, atomically: true, encoding: .utf8)
        try "v2\n".write(to: fileC, atomically: true, encoding: .utf8)
        // Pre-stage b.txt even though user will not select it in partial commits
        _ = try await provider.add(repoPath: repo.path, paths: [fileB.path])

        // 1. Normal partial commit selecting only a.txt
        _ = try await provider.commit(repoPath: repo.path, options: VcsCommitOptions(message: "only a", paths: [fileA.path]))
        let statusAfterFirst = try await provider.status(repoPath: repo.path)
        XCTAssertFalse(statusAfterFirst.items.contains(where: { $0.relativePath == "a.txt" }))
        XCTAssertTrue(statusAfterFirst.items.contains(where: { $0.relativePath == "b.txt" && $0.isStaged }))
        XCTAssertTrue(statusAfterFirst.items.contains(where: { $0.relativePath == "c.txt" }))

        // 2. Amend partial commit selecting only c.txt (must NOT sweep staged b.txt)
        _ = try await provider.commit(repoPath: repo.path, options: VcsCommitOptions(message: "a and c", paths: [fileC.path], amend: true))
        let statusAfterAmend = try await provider.status(repoPath: repo.path)
        XCTAssertFalse(statusAfterAmend.items.contains(where: { $0.relativePath == "c.txt" }))
        XCTAssertTrue(statusAfterAmend.items.contains(where: { $0.relativePath == "b.txt" && $0.isStaged }))

        // 3. Amend message-only with empty paths (must NOT sweep staged b.txt)
        _ = try await provider.commit(repoPath: repo.path, options: VcsCommitOptions(message: "a and c (msg edited)", paths: [], amend: true))
        let statusAfterMsgAmend = try await provider.status(repoPath: repo.path)
        XCTAssertTrue(statusAfterMsgAmend.items.contains(where: { $0.relativePath == "b.txt" && $0.isStaged }))
        let latestLog = try await provider.log(repoPath: repo.path, query: VcsLogQuery(limit: 1))
        XCTAssertEqual(latestLog.first?.subject, "a and c (msg edited)")
    }

    func testCommitAlreadyStagedFileInsideGitignoredDirectory() async throws {
        let repo = tempRoot.appendingPathComponent("staged-ignored-repo", isDirectory: true)
        _ = try await provider.initRepository(at: repo.path, bare: false)
        try await configureUser(at: repo.path)

        let gitignore = repo.appendingPathComponent(".gitignore")
        let tracked = repo.appendingPathComponent("tracked.txt")
        try "dist/\n".write(to: gitignore, atomically: true, encoding: .utf8)
        try "v1\n".write(to: tracked, atomically: true, encoding: .utf8)
        _ = try await provider.commit(repoPath: repo.path, options: VcsCommitOptions(message: "init", paths: [gitignore.path, tracked.path]))

        let distDir = repo.appendingPathComponent("dist", isDirectory: true)
        try FileManager.default.createDirectory(at: distDir, withIntermediateDirectories: true)
        let vsix = distDir.appendingPathComponent("pkg.vsix")
        try "artifact".write(to: vsix, atomically: true, encoding: .utf8)
        _ = try await provider.runGit(repoPath: repo.path, arguments: ["add", "-f", "dist/pkg.vsix"])

        try "v2\n".write(to: tracked, atomically: true, encoding: .utf8)
        let untracked = repo.appendingPathComponent("src.txt")
        try "new source\n".write(to: untracked, atomically: true, encoding: .utf8)

        _ = try await provider.commit(
            repoPath: repo.path,
            options: VcsCommitOptions(message: "with staged ignored artifact", paths: [vsix.path, tracked.path, untracked.path])
        )

        let showOut = try await provider.runGit(repoPath: repo.path, arguments: ["show", "--name-only", "--pretty=format:", "HEAD"])
        let committedFiles = Set(showOut.stdoutString.split(separator: "\n").map(String.init))
        XCTAssertEqual(committedFiles, ["dist/pkg.vsix", "tracked.txt", "src.txt"])

        let finalStatus = try await provider.status(repoPath: repo.path)
        XCTAssertTrue(finalStatus.items.isEmpty)
    }
}
