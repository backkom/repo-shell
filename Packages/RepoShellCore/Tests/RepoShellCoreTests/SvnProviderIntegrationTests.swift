import XCTest
@testable import RepoShellShared
@testable import RepoShellVcs
@testable import RepoShellServices

final class SvnProviderIntegrationTests: XCTestCase {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("reposhell-svn-it-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testFullBasicAndAdvancedSvnWorkflow() async throws {
        guard (try? SvnExecutableResolver.resolve(preferences: AppPreferences())) != nil,
              SvnExecutableResolver.resolveSvnadmin() != nil else {
            throw XCTSkip("svn or svnadmin executable not found")
        }

        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let provider = SvnProvider()
        let repoStorage = root.appendingPathComponent("svn-repo", isDirectory: true)
        _ = try await provider.createRepository(at: repoStorage.path)

        let baseRepoURL = URL(fileURLWithPath: repoStorage.path).absoluteString
        let cleanRepoURL = baseRepoURL.hasSuffix("/") ? String(baseRepoURL.dropLast()) : baseRepoURL

        // 1. Remote mkdir trunk / branches / tags
        _ = try await provider.remoteMakeDirectory(url: "\(cleanRepoURL)/trunk", message: "init trunk")
        _ = try await provider.remoteMakeDirectory(url: "\(cleanRepoURL)/branches", message: "init branches")
        _ = try await provider.remoteMakeDirectory(url: "\(cleanRepoURL)/tags", message: "init tags")

        // 2. Checkout two working copies
        let wc1 = root.appendingPathComponent("wc1", isDirectory: true)
        let wc2 = root.appendingPathComponent("wc2", isDirectory: true)
        let trunkURL = "\(cleanRepoURL)/trunk"
        _ = try await provider.checkout(options: SvnCheckoutOptions(url: trunkURL, destinationPath: wc1.path))
        _ = try await provider.checkout(options: SvnCheckoutOptions(url: trunkURL, destinationPath: wc2.path))

        // 3. Nested detectRepositoryRoot + info formattedBranchName
        let subDir = wc1.appendingPathComponent("Sources/Sub", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        let detected = await provider.detectRepositoryRoot(for: subDir.path)
        XCTAssertEqual(detected, PathUtils.normalize(wc1.path))

        let wcInfo = try await provider.info(target: wc1.path, workingDirectory: wc1.path)
        XCTAssertTrue(wcInfo.formattedBranchName.hasPrefix("trunk (r"))

        // 4. Add & auto-add untracked files (including `@2x.png` & Unicode/spaces) and Commit
        let txtFile = subDir.appendingPathComponent("hello 世界.txt")
        try "line 1\nline 2\nline 3\n".write(to: txtFile, atomically: true, encoding: .utf8)

        let binFile = wc1.appendingPathComponent("icon@2x.png")
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01, 0x02])
        try pngBytes.write(to: binFile)

        _ = try await provider.svnCommit(
            repoPath: wc1.path,
            paths: [subDir.path, binFile.path],
            message: "initial files",
            autoAddPaths: ["Sources", "icon@2x.png"]
        )

        // Verify binary extractFile exact fidelity
        let extractedBin = root.appendingPathComponent("extracted.png")
        try await provider.extractFile(repoPath: wc1.path, path: binFile.path, revision: "HEAD", to: extractedBin.path)
        XCTAssertEqual(try Data(contentsOf: extractedBin), pngBytes)

        // 5. Update wc2 + Blame + Log
        _ = try await provider.update(repoPath: wc2.path)
        let wc2Txt = wc2.appendingPathComponent("Sources/Sub/hello 世界.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: wc2Txt.path))

        let blameLines = try await provider.svnBlame(repoPath: wc1.path, target: txtFile.path, revision: "HEAD")
        XCTAssertEqual(blameLines.count, 3)

        let logs = try await provider.svnLog(target: ".", repoPath: wc1.path, limit: 10)
        XCTAssertTrue(logs.contains(where: { $0.subject == "initial files" }))

        // 6. Detailed Status `-u` (outgoing/incoming check)
        try "line 1\nline 2 modified in wc2\nline 3\n".write(to: wc2Txt, atomically: true, encoding: .utf8)
        _ = try await provider.commit(repoPath: wc2.path, options: VcsCommitOptions(message: "wc2 edit", paths: [wc2Txt.path]))

        let remoteStatus = try await provider.detailedStatus(repoPath: wc1.path, checkRemote: true)
        XCTAssertTrue(remoteStatus.items.contains(where: { $0.item.relativePath.contains("hello") && $0.remoteItemStatus == "modified" }))

        // 7. Create a real text conflict in wc1 and resolveConflict
        try "line 1\nline 2 conflicting in wc1\nline 3\n".write(to: txtFile, atomically: true, encoding: .utf8)
        _ = try await provider.update(repoPath: wc1.path, options: SvnUpdateOptions(accept: .postpone))
        let conflictStatus = try await provider.status(repoPath: wc1.path, options: VcsStatusOptions())
        XCTAssertTrue(conflictStatus.items.contains(where: { $0.status == .unmerged }))

        _ = try await provider.resolveConflict(repoPath: wc1.path, paths: [txtFile.path], accept: .mineFull)
        _ = try await provider.commit(repoPath: wc1.path, options: VcsCommitOptions(message: "resolve with mine", paths: [txtFile.path]))

        // 8. Locking & Unlocking (local `file://` lock without explicit --username works using macOS user)
        _ = try await provider.lock(repoPath: wc1.path, paths: [txtFile.path], message: "locked for test")
        let lockedStatus = try await provider.status(repoPath: wc1.path, options: VcsStatusOptions())
        XCTAssertTrue(lockedStatus.items.contains(where: { $0.status == .locked }))
        _ = try await provider.unlock(repoPath: wc1.path, paths: [txtFile.path], force: true)

        // 9. Properties & appendIgnorePatterns
        _ = try await provider.setProperty(repoPath: wc1.path, target: txtFile.path, name: "svn:eol-style", value: "LF")
        let props = try await provider.listProperties(repoPath: wc1.path, target: txtFile.path)
        XCTAssertEqual(props.first(where: { $0.name == "svn:eol-style" })?.value.trimmingCharacters(in: .whitespacesAndNewlines), "LF")

        try await provider.appendIgnorePatterns(repoPath: wc1.path, directoryPath: wc1.path, patterns: ["*.tmp", "*.log"])
        let ignoredFile = wc1.appendingPathComponent("temp.tmp")
        try "temp".write(to: ignoredFile, atomically: true, encoding: .utf8)
        let afterIgnoreStatus = try await provider.status(repoPath: wc1.path, options: VcsStatusOptions(includeIgnored: true))
        XCTAssertTrue(afterIgnoreStatus.items.contains(where: { $0.relativePath == "temp.tmp" && $0.status == .ignored }))
        _ = try await provider.deleteProperty(repoPath: wc1.path, target: wc1.path, name: "svn:ignore")
        try? FileManager.default.removeItem(at: ignoredFile)
        _ = try await provider.revert(repoPath: wc1.path, paths: [wc1.path])

        // 10. Branch / Tag + Switch + Merge (--dry-run & range)
        let branchURL = "\(cleanRepoURL)/branches/feature-a"
        _ = try await provider.branchOrTag(
            repoPath: wc1.path,
            source: trunkURL,
            destinationURL: branchURL,
            revision: "HEAD",
            message: "create feature-a"
        )
        _ = try await provider.switchBranch(repoPath: wc2.path, url: branchURL)
        let branchFile = wc2.appendingPathComponent("feature.txt")
        try "from branch\n".write(to: branchFile, atomically: true, encoding: .utf8)
        _ = try await provider.add(repoPath: wc2.path, paths: [branchFile.path])
        let branchCommitRes = try await provider.commit(repoPath: wc2.path, options: VcsCommitOptions(message: "branch commit", paths: [branchFile.path]))
        XCTAssertEqual(branchCommitRes.exitCode, 0)

        let branchLogs = try await provider.svnLog(target: ".", repoPath: wc2.path, limit: 2)
        let branchRev = try XCTUnwrap(branchLogs.first?.hash)
        _ = try await provider.update(repoPath: wc1.path)
        _ = try await provider.merge(
            repoPath: wc1.path,
            options: SvnMergeOptions(mode: .range, sourceURL1: branchURL, revisionRange: branchRev, dryRun: true)
        )
        _ = try await provider.merge(
            repoPath: wc1.path,
            options: SvnMergeOptions(mode: .range, sourceURL1: branchURL, revisionRange: branchRev, dryRun: false)
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: wc1.appendingPathComponent("feature.txt").path))
        _ = try await provider.commit(repoPath: wc1.path, options: VcsCommitOptions(message: "merged feature-a", paths: ["."]))

        // 11. Compare Revisions + Create/Apply Patch + Move + Delete Keep Local + Export + Cleanup
        let latestLog = try await provider.svnLog(target: ".", repoPath: wc1.path, limit: 1)
        let headRev = try XCTUnwrap(latestLog.first?.hash)
        let diffPaths = try await provider.diffRevisions(repoPath: wc1.path, rev1: "1", rev2: headRev)
        XCTAssertFalse(diffPaths.isEmpty)

        try "line 1\nline 2 patched\nline 3\n".write(to: txtFile, atomically: true, encoding: .utf8)
        let patchURL = root.appendingPathComponent("changes.patch")
        _ = try await provider.createPatch(repoPath: wc1.path, paths: [txtFile.path], destinationFile: patchURL.path)
        _ = try await provider.revert(repoPath: wc1.path, paths: [txtFile.path])
        _ = try await provider.applyPatch(repoPath: wc1.path, patchFile: patchURL.path)
        XCTAssertTrue((try String(contentsOf: txtFile, encoding: .utf8)).contains("patched"))
        _ = try await provider.revert(repoPath: wc1.path, paths: [txtFile.path])

        _ = try await provider.cleanup(repoPath: wc1.path, options: SvnCleanupOptions(vacuumPristines: true))

        let exportDir = root.appendingPathComponent("exported-dir")
        _ = try await provider.export(repoPath: wc1.path, revision: "HEAD", destinationPath: exportDir.path, asZip: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: exportDir.appendingPathComponent("feature.txt").path))

        let exportZip = root.appendingPathComponent("exported.zip")
        _ = try await provider.export(repoPath: wc1.path, revision: "HEAD", destinationPath: exportZip.path, asZip: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: exportZip.path))

        // 12. StatusEngine refreshes SVN repo locally without network `-u`
        let storageDir = root.appendingPathComponent("storage", isDirectory: true)
        let storage = SharedStorage(baseDirectoryURL: storageDir)
        let repoMgr = RepositoryManager(storage: storage, svnProvider: provider)
        _ = try await repoMgr.addRepository(at: wc1.path, vcsType: .svn)
        let engine = StatusEngine(storage: storage, repositoryManager: repoMgr, svnProvider: provider)
        await engine.refreshRepositoryNow(at: wc1.path)
        let snapshot = try XCTUnwrap(storage.loadStatusSnapshot(for: wc1.path))
        XCTAssertEqual(snapshot.vcsType, .svn)
        XCTAssertTrue(snapshot.branchName.hasPrefix("trunk (r"))
    }

    func testPartialCommitWithCheckedDirectoryAndAutoAddDirDoesNotCommitUncheckedFiles() async throws {
        guard (try? SvnExecutableResolver.resolve(preferences: AppPreferences())) != nil,
              SvnExecutableResolver.resolveSvnadmin() != nil else {
            throw XCTSkip("svn or svnadmin executable not found")
        }

        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let provider = SvnProvider()
        let repoStorage = root.appendingPathComponent("svn-partial-repo", isDirectory: true)
        _ = try await provider.createRepository(at: repoStorage.path)

        let baseRepoURL = URL(fileURLWithPath: repoStorage.path).absoluteString
        let cleanRepoURL = baseRepoURL.hasSuffix("/") ? String(baseRepoURL.dropLast()) : baseRepoURL

        let wc = root.appendingPathComponent("wc", isDirectory: true)
        _ = try await provider.checkout(options: SvnCheckoutOptions(url: cleanRepoURL, destinationPath: wc.path))

        let dir = wc.appendingPathComponent("dir", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileA = wc.appendingPathComponent("a.txt")
        let fileB = dir.appendingPathComponent("b.txt")
        let fileC = dir.appendingPathComponent("c.txt")
        try "1\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "1\n".write(to: fileB, atomically: true, encoding: .utf8)
        try "1\n".write(to: fileC, atomically: true, encoding: .utf8)
        _ = try await provider.add(repoPath: wc.path, paths: [fileA.path, dir.path])
        _ = try await provider.svnCommit(repoPath: wc.path, paths: [wc.path], message: "init")
        _ = try await provider.update(repoPath: wc.path)

        // Modify a.txt (unchecked), dir/b.txt (checked), dir/c.txt (unchecked),
        // props on "." (checked via "") and "dir" (checked), plus untracked dir "newdir" (checked).
        try "2\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "2\n".write(to: fileB, atomically: true, encoding: .utf8)
        try "2\n".write(to: fileC, atomically: true, encoding: .utf8)
        _ = try await provider.setProperty(repoPath: wc.path, target: wc.path, name: "test:root", value: "1")
        _ = try await provider.setProperty(repoPath: wc.path, target: dir.path, name: "test:dir", value: "1")

        let newDir = wc.appendingPathComponent("newdir", isDirectory: true)
        try FileManager.default.createDirectory(at: newDir, withIntermediateDirectories: true)
        try "new\n".write(to: newDir.appendingPathComponent("d.txt"), atomically: true, encoding: .utf8)

        _ = try await provider.svnCommit(
            repoPath: wc.path,
            paths: ["", "dir", "dir/b.txt", "newdir"],
            message: "partial commit",
            depth: .empty,
            autoAddPaths: ["newdir"]
        )

        let remaining = try await provider.detailedStatus(repoPath: wc.path, checkRemote: false, includeIgnored: false, includeUntracked: true)
        let remainingPaths = Set(remaining.items.filter { $0.item.status != .normal }.map { $0.item.relativePath })
        XCTAssertEqual(remainingPaths, ["a.txt", "dir/c.txt"])

        let latestLog = try await provider.svnLog(target: ".", repoPath: wc.path, limit: 1)
        let changed = Set((latestLog.first?.changedPaths ?? []).map(\.path))
        XCTAssertTrue(changed.contains("/dir/b.txt"))
        XCTAssertTrue(changed.contains("/newdir/d.txt"))
        XCTAssertFalse(changed.contains("/a.txt"))
        XCTAssertFalse(changed.contains("/dir/c.txt"))
    }

    func testRemotePropertiesAndUploadWithSvnmuccAndSparseFallback() async throws {
        let resolved = try? SvnExecutableResolver.resolve(preferences: AppPreferences())
        guard let resolved, SvnExecutableResolver.resolveSvnadmin() != nil else {
            throw XCTSkip("svn or svnadmin executable not found")
        }

        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let provider = SvnProvider()
        let repoStorage = root.appendingPathComponent("svn-rprop-repo", isDirectory: true)
        _ = try await provider.createRepository(at: repoStorage.path)
        let repoURL = SvnURLHelper.trimTrailingSlash(URL(fileURLWithPath: repoStorage.path).absoluteString)

        _ = try await provider.remoteMakeDirectory(url: "\(repoURL)/trunk", message: "init trunk")
        _ = try await provider.remoteMakeDirectory(url: "\(repoURL)/libs", message: "init libs")

        // Upload a file via remoteUploadFile (tests both adding and updating, including `@` in filename)
        let localIcon = root.appendingPathComponent("icon@2x.png")
        try Data("PNG_V1".utf8).write(to: localIcon)
        let iconRemoteURL = "\(repoURL)/trunk/icon@2x.png"
        _ = try await provider.remoteUploadFile(localFilePath: localIcon.path, destinationURL: iconRemoteURL, message: "upload icon v1")

        // Test remote property edit via `--depth empty` fallback explicitly (`preferSvnmucc: false`)
        _ = try await provider.setRemoteProperty(
            url: "\(repoURL)/trunk",
            name: "svn:externals",
            value: "^/libs vendor_libs\n",
            message: "set externals via fallback",
            preferSvnmucc: false
        )
        let propsAfterFallback = try await provider.listProperties(repoPath: nil, target: "\(repoURL)/trunk")
        XCTAssertEqual(propsAfterFallback.first(where: { $0.name == "svn:externals" })?.value, "^/libs vendor_libs\n")

        _ = try await provider.setRemoteProperty(
            url: iconRemoteURL,
            name: "svn:mime-type",
            value: "image/png",
            message: "set mime-type via fallback",
            preferSvnmucc: false
        )
        let fileProps = try await provider.listProperties(repoPath: nil, target: iconRemoteURL)
        XCTAssertEqual(fileProps.first(where: { $0.name == "svn:mime-type" })?.value.trimmingCharacters(in: .whitespacesAndNewlines), "image/png")

        _ = try await provider.deleteRemoteProperty(
            url: iconRemoteURL,
            name: "svn:mime-type",
            message: "delete mime-type via fallback",
            preferSvnmucc: false
        )
        let filePropsDeleted = try await provider.listProperties(repoPath: nil, target: iconRemoteURL)
        XCTAssertFalse(filePropsDeleted.contains(where: { $0.name == "svn:mime-type" }))

        // Test remote property edit & upload via svnmucc when installed
        if resolved.svnmuccURL != nil {
            _ = try await provider.setRemoteProperty(
                url: "\(repoURL)/trunk",
                name: "svn:externals",
                value: "-r 2 ^/libs@2 vendor_libs\n",
                message: "set externals via svnmucc",
                preferSvnmucc: true
            )
            let propsAfterMucc = try await provider.listProperties(repoPath: nil, target: "\(repoURL)/trunk")
            XCTAssertEqual(propsAfterMucc.first(where: { $0.name == "svn:externals" })?.value, "-r 2 ^/libs@2 vendor_libs\n")

            _ = try await provider.deleteRemoteProperty(
                url: "\(repoURL)/trunk",
                name: "svn:externals",
                message: "delete externals via svnmucc",
                preferSvnmucc: true
            )
            let propsAfterMuccDel = try await provider.listProperties(repoPath: nil, target: "\(repoURL)/trunk")
            XCTAssertFalse(propsAfterMuccDel.contains(where: { $0.name == "svn:externals" }))

            try Data("PNG_V2".utf8).write(to: localIcon)
            _ = try await provider.remoteUploadFile(
                localFilePath: localIcon.path,
                destinationURL: iconRemoteURL,
                message: "update icon v2 via svnmucc",
                preferSvnmucc: true
            )
            let downloaded = root.appendingPathComponent("downloaded.png")
            try await provider.extractFile(repoPath: "", path: iconRemoteURL, revision: "HEAD", to: downloaded.path)
            XCTAssertEqual(try Data(contentsOf: downloaded), Data("PNG_V2".utf8))
        }
    }

    func testSmartSparseRemoteMergeSameRepoConflictForeignAndSingleFile() async throws {
        guard (try? SvnExecutableResolver.resolve(preferences: AppPreferences())) != nil,
              SvnExecutableResolver.resolveSvnadmin() != nil else {
            throw XCTSkip("svn or svnadmin executable not found")
        }

        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let provider = SvnProvider()
        let mergeTempRoot = root.appendingPathComponent("merge-temp", isDirectory: true)
        let mergeService = SvnRemoteMergeService(svnProvider: provider, tempRoot: mergeTempRoot)

        // Setup primary repository with large untouched assets + special-character files
        let repoA = root.appendingPathComponent("repoA", isDirectory: true)
        _ = try await provider.createRepository(at: repoA.path)
        let urlA = SvnURLHelper.trimTrailingSlash(URL(fileURLWithPath: repoA.path).absoluteString)
        _ = try await provider.remoteMakeDirectory(url: "\(urlA)/trunk", message: "init trunk")
        _ = try await provider.remoteMakeDirectory(url: "\(urlA)/branches", message: "init branches")

        let wcTrunk = root.appendingPathComponent("wc-trunk", isDirectory: true)
        _ = try await provider.checkout(options: SvnCheckoutOptions(url: "\(urlA)/trunk", destinationPath: wcTrunk.path))

        let largeDir = wcTrunk.appendingPathComponent("LargeUntouchedAssets", isDirectory: true)
        let configDir = wcTrunk.appendingPathComponent("Config", isDirectory: true)
        let specialDir = wcTrunk.appendingPathComponent("Special Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: largeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: specialDir, withIntermediateDirectories: true)

        try Data("BIG_UNTOUCHED".utf8).write(to: largeDir.appendingPathComponent("big.bin"))
        try "{\"v\":1}\n".write(to: configDir.appendingPathComponent("app.json"), atomically: true, encoding: .utf8)
        try Data("KEEP_UNTOUCHED".utf8).write(to: configDir.appendingPathComponent("untouched.bin"))
        try Data("ICON_V1".utf8).write(to: specialDir.appendingPathComponent("icon@2x.png"))

        _ = try await provider.add(repoPath: wcTrunk.path, paths: [largeDir.path, configDir.path, specialDir.path])
        _ = try await provider.svnCommit(repoPath: wcTrunk.path, paths: [wcTrunk.path], message: "seed assets")

        let featURL = "\(urlA)/branches/feat"
        let releaseURL = "\(urlA)/branches/release"
        _ = try await provider.branchOrTag(repoPath: nil, source: "\(urlA)/trunk", destinationURL: featURL, message: "create feat")
        _ = try await provider.branchOrTag(repoPath: nil, source: "\(urlA)/trunk", destinationURL: releaseURL, message: "create release")

        // Modify Config/app.json, Special Folder/icon@2x.png, and add NewDir/added.txt on feat
        let wcFeat = root.appendingPathComponent("wc-feat", isDirectory: true)
        _ = try await provider.checkout(options: SvnCheckoutOptions(url: featURL, destinationPath: wcFeat.path))
        try "{\"v\":2,\"feat\":true}\n".write(to: wcFeat.appendingPathComponent("Config/app.json"), atomically: true, encoding: .utf8)
        try Data("ICON_V2".utf8).write(to: wcFeat.appendingPathComponent("Special Folder/icon@2x.png"))
        let newDir = wcFeat.appendingPathComponent("NewDir", isDirectory: true)
        try FileManager.default.createDirectory(at: newDir, withIntermediateDirectories: true)
        try "hello from feat\n".write(to: newDir.appendingPathComponent("added.txt"), atomically: true, encoding: .utf8)
        _ = try await provider.add(repoPath: wcFeat.path, paths: [newDir.path])
        _ = try await provider.svnCommit(repoPath: wcFeat.path, paths: [wcFeat.path], message: "feat changes")
        let featLog = try await provider.svnLog(target: featURL, limit: 1)
        let featCommitRev = try XCTUnwrap(featLog.first?.hash)

        // 1. Smart Sparse Same-Repo Merge (sync eligible automatically) + Commit
        let syncOpts = SvnMergeOptions(mode: .range, sourceURL1: featURL, revisionRange: "")
        let analysis = try await mergeService.analyzeMerge(targetURL: releaseURL, options: syncOpts)
        XCTAssertFalse(analysis.isForeignRepository)
        XCTAssertEqual(analysis.eligibleRevisions, [featCommitRev])
        XCTAssertEqual(
            Set(analysis.affectedItems.map(\.path)),
            ["Config/app.json", "Special Folder/icon@2x.png", "NewDir", "NewDir/added.txt"]
        )

        let session = try await mergeService.prepareAndMerge(targetURL: releaseURL, options: syncOpts, analysis: analysis)
        let tempWCURL = URL(fileURLWithPath: session.tempWorkingCopyPath)
        // Untouched large assets and sibling files must NOT be downloaded
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempWCURL.appendingPathComponent("LargeUntouchedAssets/big.bin").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempWCURL.appendingPathComponent("Config/untouched.bin").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempWCURL.appendingPathComponent("Config/app.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempWCURL.appendingPathComponent("NewDir/added.txt").path))
        XCTAssertTrue(session.conflictedItems.isEmpty)

        // Verify zero child subtree mergeinfo & clean inheritable root mergeinfo without `*`
        let mergeinfoMap = try await provider.getPropertiesMap(repoPath: session.tempWorkingCopyPath, recursive: true, propertyName: "svn:mergeinfo")
        let childKeys = mergeinfoMap.keys.filter { $0 != "." && !$0.isEmpty }
        XCTAssertTrue(childKeys.isEmpty, "Expected zero child subtree mergeinfo, got: \(childKeys)")
        let rootMergeinfo = try XCTUnwrap(mergeinfoMap["."])
        XCTAssertFalse(rootMergeinfo.contains("*"), "Root mergeinfo should be inheritable without '*': \(rootMergeinfo)")
        XCTAssertTrue(rootMergeinfo.contains(featCommitRev))

        _ = try await mergeService.commitSession(session, message: "Merge feat r\(featCommitRev) into release")
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.tempWorkingCopyPath))

        let extractedAppJson = root.appendingPathComponent("rel-app.json")
        try await provider.extractFile(repoPath: "", path: "\(releaseURL)/Config/app.json", revision: "HEAD", to: extractedAppJson.path)
        XCTAssertEqual(try String(contentsOf: extractedAppJson, encoding: .utf8), "{\"v\":2,\"feat\":true}\n")

        // 2. Conflict Detection + Resolution (`theirsFull`) + Commit
        let wcRelease = root.appendingPathComponent("wc-release", isDirectory: true)
        _ = try await provider.checkout(options: SvnCheckoutOptions(url: releaseURL, destinationPath: wcRelease.path))
        try "{\"v\":3,\"on\":\"release\"}\n".write(to: wcRelease.appendingPathComponent("Config/app.json"), atomically: true, encoding: .utf8)
        _ = try await provider.svnCommit(repoPath: wcRelease.path, paths: [wcRelease.path], message: "release edit")

        try "{\"v\":3,\"on\":\"feat\"}\n".write(to: wcFeat.appendingPathComponent("Config/app.json"), atomically: true, encoding: .utf8)
        _ = try await provider.svnCommit(repoPath: wcFeat.path, paths: [wcFeat.path], message: "feat conflicting edit")
        let conflictLog = try await provider.svnLog(target: featURL, limit: 1)
        let conflictRev = try XCTUnwrap(conflictLog.first?.hash)

        let conflictOpts = SvnMergeOptions(mode: .range, sourceURL1: featURL, revisionRange: conflictRev, accept: .postpone)
        let conflictSession = try await mergeService.prepareAndMerge(targetURL: releaseURL, options: conflictOpts)
        XCTAssertEqual(conflictSession.conflictedItems.map(\.item.relativePath), ["Config/app.json"])

        let resolvedSession = try await mergeService.resolveConflict(
            in: conflictSession,
            paths: conflictSession.conflictedItems.map(\.item.absolutePath),
            accept: .theirsFull
        )
        XCTAssertTrue(resolvedSession.conflictedItems.isEmpty)
        _ = try await mergeService.commitSession(resolvedSession, message: "Merge conflicting r\(conflictRev) taking theirs")

        let extractedResolved = root.appendingPathComponent("rel-resolved.json")
        try await provider.extractFile(repoPath: "", path: "\(releaseURL)/Config/app.json", revision: "HEAD", to: extractedResolved.path)
        XCTAssertEqual(try String(contentsOf: extractedResolved, encoding: .utf8), "{\"v\":3,\"on\":\"feat\"}\n")

        // 3. Cross-Repository (Foreign Repo, Different UUID) Sparse Remote Merge + Commit
        let repoB = root.appendingPathComponent("repoB", isDirectory: true)
        _ = try await provider.createRepository(at: repoB.path)
        let urlB = SvnURLHelper.trimTrailingSlash(URL(fileURLWithPath: repoB.path).absoluteString)
        _ = try await provider.remoteMakeDirectory(url: "\(urlB)/trunk", message: "init repoB trunk")
        let wcB = root.appendingPathComponent("wc-repoB", isDirectory: true)
        _ = try await provider.checkout(options: SvnCheckoutOptions(url: "\(urlB)/trunk", destinationPath: wcB.path))
        let cfgB = wcB.appendingPathComponent("Config", isDirectory: true)
        try FileManager.default.createDirectory(at: cfgB, withIntermediateDirectories: true)
        try "{\"v\":1}\n".write(to: cfgB.appendingPathComponent("app.json"), atomically: true, encoding: .utf8)
        _ = try await provider.add(repoPath: wcB.path, paths: [cfgB.path])
        _ = try await provider.svnCommit(repoPath: wcB.path, paths: [wcB.path], message: "seed repoB")

        // Empty range must fail for foreign repo
        do {
            _ = try await mergeService.analyzeMerge(
                targetURL: "\(urlB)/trunk",
                options: SvnMergeOptions(mode: .range, sourceURL1: featURL, revisionRange: "")
            )
            XCTFail("Expected foreign merge without revision range to fail")
        } catch let err as VcsError {
            if case .invalidState = err {} else { XCTFail("Unexpected VcsError: \(err)") }
        }

        let foreignOpts = SvnMergeOptions(mode: .range, sourceURL1: featURL, revisionRange: featCommitRev)
        let foreignAnalysis = try await mergeService.analyzeMerge(targetURL: "\(urlB)/trunk", options: foreignOpts)
        XCTAssertTrue(foreignAnalysis.isForeignRepository)
        let foreignSession = try await mergeService.prepareAndMerge(targetURL: "\(urlB)/trunk", options: foreignOpts, analysis: foreignAnalysis)
        _ = try await mergeService.commitSession(foreignSession, message: "Foreign merge r\(featCommitRev) from repoA")

        let extractedB = root.appendingPathComponent("repoB-added.txt")
        try await provider.extractFile(repoPath: "", path: "\(urlB)/trunk/NewDir/added.txt", revision: "HEAD", to: extractedB.path)
        XCTAssertEqual(try String(contentsOf: extractedB, encoding: .utf8), "hello from feat\n")

        // 4. Single-file Remote Merge + Commit
        try "{\"v\":4,\"single\":true}\n".write(to: wcFeat.appendingPathComponent("Config/app.json"), atomically: true, encoding: .utf8)
        _ = try await provider.svnCommit(repoPath: wcFeat.path, paths: [wcFeat.path], message: "single file change")
        let singleLog = try await provider.svnLog(target: featURL, limit: 1)
        let singleRev = try XCTUnwrap(singleLog.first?.hash)

        let singleFileOpts = SvnMergeOptions(mode: .range, sourceURL1: "\(featURL)/Config/app.json", revisionRange: singleRev)
        let singleSession = try await mergeService.prepareAndMerge(targetURL: "\(releaseURL)/Config/app.json", options: singleFileOpts)
        XCTAssertFalse(singleSession.isSparseWC)
        _ = try await mergeService.commitSession(singleSession, message: "Single file merge r\(singleRev)")

        let extractedSingle = root.appendingPathComponent("rel-single.json")
        try await provider.extractFile(repoPath: "", path: "\(releaseURL)/Config/app.json", revision: "HEAD", to: extractedSingle.path)
        XCTAssertEqual(try String(contentsOf: extractedSingle, encoding: .utf8), "{\"v\":4,\"single\":true}\n")
    }

    func testFetchMergeinfoSummaryForSubdirectoriesAndForeignRepo() async throws {
        guard (try? SvnExecutableResolver.resolve(preferences: AppPreferences())) != nil,
              SvnExecutableResolver.resolveSvnadmin() != nil else {
            throw XCTSkip("svn or svnadmin executable not found")
        }

        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let provider = SvnProvider()
        let mergeService = SvnRemoteMergeService(
            svnProvider: provider,
            tempRoot: root.appendingPathComponent("merge-temp", isDirectory: true)
        )

        let repoA = root.appendingPathComponent("repoA", isDirectory: true)
        _ = try await provider.createRepository(at: repoA.path)
        let urlA = SvnURLHelper.trimTrailingSlash(URL(fileURLWithPath: repoA.path).absoluteString)
        _ = try await provider.remoteMakeDirectory(url: "\(urlA)/trunk", message: "init trunk")
        _ = try await provider.remoteMakeDirectory(url: "\(urlA)/tags", message: "init tags")

        let wcTrunk = root.appendingPathComponent("wc-trunk", isDirectory: true)
        _ = try await provider.checkout(options: SvnCheckoutOptions(url: "\(urlA)/trunk", destinationPath: wcTrunk.path))
        let preDir = wcTrunk.appendingPathComponent("PrestreamingAssets", isDirectory: true)
        try FileManager.default.createDirectory(at: preDir, withIntermediateDirectories: true)
        try "v1\n".write(to: preDir.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        _ = try await provider.add(repoPath: wcTrunk.path, paths: [preDir.path])
        _ = try await provider.svnCommit(repoPath: wcTrunk.path, paths: [wcTrunk.path], message: "seed PrestreamingAssets")

        let tag1URL = "\(urlA)/tags/0.4.28_1"
        let tag2URL = "\(urlA)/tags/0.4.28_2"
        _ = try await provider.branchOrTag(repoPath: nil, source: "\(urlA)/trunk", destinationURL: tag1URL, message: "tag 1")
        _ = try await provider.branchOrTag(repoPath: nil, source: "\(urlA)/trunk", destinationURL: tag2URL, message: "tag 2")

        let wcTag1 = root.appendingPathComponent("wc-tag1", isDirectory: true)
        _ = try await provider.checkout(options: SvnCheckoutOptions(url: tag1URL, destinationPath: wcTag1.path))
        try "v2\n".write(to: wcTag1.appendingPathComponent("PrestreamingAssets/a.txt"), atomically: true, encoding: .utf8)
        _ = try await provider.svnCommit(repoPath: wcTag1.path, paths: [wcTag1.path], message: "change A")
        let revALog = try await provider.svnLog(target: "\(tag1URL)/PrestreamingAssets", limit: 1)
        let revA = try XCTUnwrap(revALog.first?.hash)

        try "b1\n".write(to: wcTag1.appendingPathComponent("PrestreamingAssets/b.txt"), atomically: true, encoding: .utf8)
        _ = try await provider.add(repoPath: wcTag1.path, paths: [wcTag1.appendingPathComponent("PrestreamingAssets/b.txt").path])
        _ = try await provider.svnCommit(repoPath: wcTag1.path, paths: [wcTag1.path], message: "change B")
        let revBLog = try await provider.svnLog(target: "\(tag1URL)/PrestreamingAssets", limit: 1)
        let revB = try XCTUnwrap(revBLog.first?.hash)

        let srcSubURL = "\(tag1URL)/PrestreamingAssets"
        let tgtSubURL = "\(tag2URL)/PrestreamingAssets"

        let initialSummary = try await mergeService.fetchMergeinfoSummary(sourceURL: srcSubURL, targetURL: tgtSubURL)
        XCTAssertFalse(initialSummary.isForeignRepository)
        XCTAssertTrue(initialSummary.mergedRevisions.isEmpty)
        XCTAssertEqual(initialSummary.eligibleRevisions, Set([revA, revB]))

        let mergeOpts = SvnMergeOptions(mode: .range, sourceURL1: srcSubURL, revisionRange: revA)
        let session = try await mergeService.prepareAndMerge(targetURL: tgtSubURL, options: mergeOpts)
        _ = try await mergeService.commitSession(session, message: "Merge r\(revA) into tag2/PrestreamingAssets")

        let updatedSummary = try await mergeService.fetchMergeinfoSummary(sourceURL: srcSubURL, targetURL: tgtSubURL)
        XCTAssertFalse(updatedSummary.isForeignRepository)
        XCTAssertTrue(updatedSummary.mergedRevisions.contains(revA))
        XCTAssertFalse(updatedSummary.eligibleRevisions.contains(revA))
        XCTAssertTrue(updatedSummary.eligibleRevisions.contains(revB))

        // Foreign repository (different UUID)
        let repoB = root.appendingPathComponent("repoB", isDirectory: true)
        _ = try await provider.createRepository(at: repoB.path)
        let urlB = SvnURLHelper.trimTrailingSlash(URL(fileURLWithPath: repoB.path).absoluteString)
        _ = try await provider.remoteMakeDirectory(url: "\(urlB)/trunk", message: "init repoB")

        let foreignSummary = try await mergeService.fetchMergeinfoSummary(sourceURL: "\(urlB)/trunk", targetURL: "\(urlA)/trunk")
        XCTAssertTrue(foreignSummary.isForeignRepository)
        XCTAssertTrue(foreignSummary.mergedRevisions.isEmpty)
        XCTAssertTrue(foreignSummary.eligibleRevisions.isEmpty)
    }
}
