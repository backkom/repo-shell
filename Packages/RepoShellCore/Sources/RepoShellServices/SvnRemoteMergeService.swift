import Foundation
import RepoShellShared
import RepoShellVcs

public final class SvnRemoteMergeService: @unchecked Sendable {
    private let svnProvider: SvnProvider
    private let tempRoot: URL

    public init(
        svnProvider: SvnProvider,
        tempRoot: URL? = nil
    ) {
        self.svnProvider = svnProvider
        self.tempRoot = tempRoot ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("RepoShellRemoteMerge", isDirectory: true)
    }

    public func cleanupStaleWorkspaces(olderThan age: TimeInterval = 24 * 3600) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: tempRoot.path),
              let children = try? fm.contentsOfDirectory(
                at: tempRoot,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
              ) else {
            return
        }
        let cutoff = Date().addingTimeInterval(-age)
        for url in children {
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
            let modified = values?.contentModificationDate ?? Date.distantPast
            if modified < cutoff {
                try? fm.removeItem(at: url)
            }
        }
    }

    public func fetchMergeinfoSummary(
        sourceURL: String,
        targetURL: String,
        environment: [String: String]? = nil,
        auth: SvnAuthOverrides = SvnAuthOverrides()
    ) async throws -> SvnMergeinfoSummary {
        let cleanSource = SvnURLHelper.trimTrailingSlash(sourceURL)
        let cleanTarget = SvnURLHelper.trimTrailingSlash(targetURL)

        async let srcInfoTask = svnProvider.info(target: cleanSource, environment: environment, auth: auth)
        async let tgtInfoTask = svnProvider.info(target: cleanTarget, environment: environment, auth: auth)
        let sourceInfo = try await srcInfoTask
        let targetInfo = try await tgtInfoTask

        let isForeign = !sourceInfo.repositoryUUID.isEmpty
            && !targetInfo.repositoryUUID.isEmpty
            && sourceInfo.repositoryUUID != targetInfo.repositoryUUID
        if isForeign {
            return SvnMergeinfoSummary(
                isForeignRepository: true,
                sourceInfo: sourceInfo,
                targetInfo: targetInfo,
                mergedRevisions: [],
                eligibleRevisions: []
            )
        }

        async let mergedTask = svnProvider.mergeinfoMergedRevisions(
            sourceURL: cleanSource,
            targetURL: cleanTarget,
            environment: environment,
            auth: auth
        )
        async let eligibleTask = svnProvider.mergeinfoEligibleRevisions(
            sourceURL: cleanSource,
            targetURL: cleanTarget,
            environment: environment,
            auth: auth
        )
        let (merged, eligible) = try await (mergedTask, eligibleTask)

        return SvnMergeinfoSummary(
            isForeignRepository: false,
            sourceInfo: sourceInfo,
            targetInfo: targetInfo,
            mergedRevisions: Set(merged),
            eligibleRevisions: Set(eligible)
        )
    }

    public func analyzeMerge(
        targetURL: String,
        options: SvnMergeOptions,
        environment: [String: String]? = nil,
        auth: SvnAuthOverrides = SvnAuthOverrides()
    ) async throws -> SvnRemoteMergeAnalysis {
        let cleanSource = SvnURLHelper.trimTrailingSlash(options.sourceURL1)
        let cleanTarget = SvnURLHelper.trimTrailingSlash(targetURL)

        async let srcInfoTask = svnProvider.info(target: cleanSource, environment: environment, auth: auth)
        async let tgtInfoTask = svnProvider.info(target: cleanTarget, environment: environment, auth: auth)
        let sourceInfo = try await srcInfoTask
        let targetInfo = try await tgtInfoTask

        let isForeign = !sourceInfo.repositoryUUID.isEmpty
            && !targetInfo.repositoryUUID.isEmpty
            && sourceInfo.repositoryUUID != targetInfo.repositoryUUID

        let trimmedRange = options.revisionRange.trimmingCharacters(in: .whitespacesAndNewlines)
        var eligibleRevs: [String] = []
        var effectiveRange = trimmedRange

        if options.mode == .range && trimmedRange.isEmpty {
            if isForeign {
                throw VcsError.invalidState(
                    "Cross-repository merge requires an explicit revision range or Two Trees mode."
                )
            }
            eligibleRevs = try await svnProvider.mergeinfoEligibleRevisions(
                sourceURL: cleanSource,
                targetURL: cleanTarget,
                environment: environment,
                auth: auth
            )
            effectiveRange = Self.coalesceRevisionsToRangeString(eligibleRevs)
        }

        let affected: [SvnDiffSummarizeItem]
        switch options.mode {
        case .twoTrees:
            affected = try await svnProvider.diffSummarizeURLs(
                url1: cleanSource,
                rev1: options.revision1,
                url2: options.sourceURL2,
                rev2: options.revision2,
                environment: environment,
                auth: auth
            )
        case .range:
            if effectiveRange.isEmpty {
                affected = []
            } else {
                affected = try await svnProvider.diffSummarizeURLs(
                    url1: cleanSource,
                    revisionRange: effectiveRange,
                    reverseMerge: options.reverseMerge,
                    environment: environment,
                    auth: auth
                )
            }
        }

        var warnings: [String] = []
        var requiresFull = false
        if affected.count > 300 {
            requiresFull = true
            warnings.append("This merge touches \(affected.count) items; sparse hydration may take longer or benefit from full branch depth.")
        }
        if options.reintegrate && trimmedRange.isEmpty && isForeign == false && affected.count > 100 {
            requiresFull = true
            warnings.append("Large automatic branch merge detected. Review affected paths carefully or switch to full branch depth if conflicts occur.")
        }
        if isForeign {
            warnings.append("Foreign-repository merge detected (different repository UUIDs): merge tracking (svn:mergeinfo) will not be recorded, and copied items become plain additions.")
        }

        return SvnRemoteMergeAnalysis(
            sourceInfo: sourceInfo,
            targetInfo: targetInfo,
            isForeignRepository: isForeign,
            resolvedRevisionRange: effectiveRange,
            eligibleRevisions: eligibleRevs,
            affectedItems: affected,
            requiresFullCheckoutWarning: requiresFull,
            warningMessage: warnings.isEmpty ? nil : warnings.joined(separator: "\n")
        )
    }

    public func dryRunMerge(
        targetURL: String,
        options: SvnMergeOptions,
        analysis: SvnRemoteMergeAnalysis? = nil,
        useFullDepth: Bool = false,
        environment: [String: String]? = nil,
        auth: SvnAuthOverrides = SvnAuthOverrides(),
        onOutputLine: (@Sendable (String, Bool) -> Void)? = nil
    ) async throws -> String {
        var dryOpts = options
        dryOpts.dryRun = true
        let session = try await prepareAndMerge(
            targetURL: targetURL,
            options: dryOpts,
            analysis: analysis,
            useFullDepth: useFullDepth,
            environment: environment,
            auth: auth,
            onOutputLine: onOutputLine
        )
        return session.rawMergeOutput
    }

    public func prepareAndMerge(
        targetURL: String,
        options: SvnMergeOptions,
        analysis providedAnalysis: SvnRemoteMergeAnalysis? = nil,
        useFullDepth: Bool = false,
        environment: [String: String]? = nil,
        auth: SvnAuthOverrides = SvnAuthOverrides(),
        onOutputLine: (@Sendable (String, Bool) -> Void)? = nil
    ) async throws -> SvnRemoteMergeSession {
        let cleanTarget = SvnURLHelper.trimTrailingSlash(targetURL)
        let cleanSource = SvnURLHelper.trimTrailingSlash(options.sourceURL1)
        let analysis: SvnRemoteMergeAnalysis
        if let providedAnalysis {
            analysis = providedAnalysis
        } else {
            analysis = try await analyzeMerge(
                targetURL: cleanTarget,
                options: options,
                environment: environment,
                auth: auth
            )
        }

        let fm = FileManager.default
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let tempWC = tempRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: tempWC, withIntermediateDirectories: true)

        var keepTempWC = false
        defer {
            if !keepTempWC {
                try? fm.removeItem(at: tempWC)
            }
        }

        let isSingleFile = analysis.targetInfo.nodeKind == "file"
        let isSparseWC: Bool
        let mergeTargetArg: String
        let strategyDescription: String

        if isSingleFile {
            guard let parentURL = SvnURLHelper.parentURL(of: cleanTarget) else {
                throw VcsError.invalidState("Cannot determine parent folder for target file URL: \(cleanTarget)")
            }
            let fileName = SvnURLHelper.displayName(of: cleanTarget)
            onOutputLine?("Checking out parent folder (depth=empty) for single-file merge…", false)
            _ = try await svnProvider.checkout(
                options: SvnCheckoutOptions(url: parentURL, destinationPath: tempWC.path, depth: .empty, ignoreExternals: true),
                environment: environment,
                auth: auth,
                onOutputLine: { line, _ in onOutputLine?(line, false) }
            )
            _ = try await svnProvider.update(
                repoPath: tempWC.path,
                options: SvnUpdateOptions(paths: [fileName], depth: .infinity, setDepthSticky: true, ignoreExternals: true),
                environment: environment,
                auth: auth,
                onOutputLine: { line, _ in onOutputLine?(line, false) }
            )
            isSparseWC = false
            mergeTargetArg = fileName
            strategyDescription = "Single-file sparse checkout"
        } else if useFullDepth {
            onOutputLine?("Checking out full branch working copy (--ignore-externals)…", false)
            _ = try await svnProvider.checkout(
                options: SvnCheckoutOptions(url: cleanTarget, destinationPath: tempWC.path, depth: .infinity, ignoreExternals: true),
                environment: environment,
                auth: auth,
                onOutputLine: { line, _ in onOutputLine?(line, false) }
            )
            isSparseWC = false
            mergeTargetArg = "."
            strategyDescription = "Full branch checkout (externals ignored)"
        } else {
            onOutputLine?("Creating empty sparse working copy (--depth empty --ignore-externals)…", false)
            _ = try await svnProvider.checkout(
                options: SvnCheckoutOptions(url: cleanTarget, destinationPath: tempWC.path, depth: .empty, ignoreExternals: true),
                environment: environment,
                auth: auth,
                onOutputLine: { line, _ in onOutputLine?(line, false) }
            )
            try await hydrateSparsePaths(
                in: tempWC.path,
                items: analysis.affectedItems,
                environment: environment,
                auth: auth,
                onOutputLine: onOutputLine
            )
            isSparseWC = true
            mergeTargetArg = "."
            strategyDescription = "Smart Sparse WC (\(analysis.affectedItems.count) affected path(s))"
        }

        let shouldNormalizeMergeinfo = isSparseWC
            && !analysis.isForeignRepository
            && !options.ignoreAncestry
            && !options.dryRun

        var beforeMergeinfo: [String: String] = [:]
        if shouldNormalizeMergeinfo {
            beforeMergeinfo = (try? await svnProvider.getPropertiesMap(repoPath: tempWC.path, recursive: true, propertyName: "svn:mergeinfo")) ?? [:]
        }

        var effectiveOptions = options
        effectiveOptions.sourceURL1 = cleanSource
        if isSparseWC && options.mode == .range && options.revisionRange.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if !analysis.eligibleRevisions.isEmpty {
                effectiveOptions.reintegrate = false
                effectiveOptions.revisionRange = analysis.eligibleRevisions.joined(separator: ",")
            }
        }

        let outputCollector = MergeOutputCollector()
        let mergeRes = try await svnProvider.merge(
            repoPath: tempWC.path,
            targetPath: mergeTargetArg,
            options: effectiveOptions,
            environment: environment,
            auth: auth,
            onOutputLine: { line, isErr in
                outputCollector.append(line)
                onOutputLine?(line, isErr)
            }
        )
        var combinedOutput = [mergeRes.stdout, mergeRes.stderr, outputCollector.joinedText]
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
        if !mergeRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !mergeRes.stdout.isEmpty {
            combinedOutput = mergeRes.stdout + "\n" + mergeRes.stderr
        }

        var skipped = Self.parseSkippedPaths(from: combinedOutput)

        // Self-healing pass if sparse hydration missed any implicit parent/target path
        if isSparseWC && !skipped.isEmpty && !options.dryRun {
            onOutputLine?("Hydrating \(skipped.count) skipped path(s) and retrying merge…", false)
            _ = try await svnProvider.revert(repoPath: tempWC.path, paths: ["."], depth: .infinity)
            _ = try? await svnProvider.cleanup(repoPath: tempWC.path, options: SvnCleanupOptions(removeUnversioned: true))
            let retryItems = skipped.map { SvnDiffSummarizeItem(action: "M", kind: "file", path: $0) }
            try await hydrateSparsePaths(
                in: tempWC.path,
                items: retryItems,
                hydrateLeavesForMissingParents: true,
                environment: environment,
                auth: auth,
                onOutputLine: onOutputLine
            )
            beforeMergeinfo = (try? await svnProvider.getPropertiesMap(repoPath: tempWC.path, recursive: true, propertyName: "svn:mergeinfo")) ?? [:]

            outputCollector.clear()
            let retryRes = try await svnProvider.merge(
                repoPath: tempWC.path,
                targetPath: mergeTargetArg,
                options: effectiveOptions,
                environment: environment,
                auth: auth,
                onOutputLine: { line, isErr in
                    outputCollector.append(line)
                    onOutputLine?(line, isErr)
                }
            )
            combinedOutput = retryRes.stdout + (retryRes.stderr.isEmpty ? "" : "\n" + retryRes.stderr)
            skipped = Self.parseSkippedPaths(from: combinedOutput)
        }

        if options.dryRun {
            return SvnRemoteMergeSession(
                tempWorkingCopyPath: "",
                sourceURL: cleanSource,
                targetURL: cleanTarget,
                targetRepoRootURL: analysis.targetInfo.repositoryRoot,
                isSparseWC: isSparseWC,
                isForeignRepository: analysis.isForeignRepository,
                strategyDescription: strategyDescription,
                statusItems: [],
                conflictedItems: [],
                skippedPaths: skipped,
                mergeinfoNormalized: false,
                suggestedCommitMessage: "",
                rawMergeOutput: combinedOutput
            )
        }

        var mergeinfoNormalized = false
        var detailed = try await svnProvider.detailedStatus(
            repoPath: tempWC.path,
            checkRemote: false,
            includeIgnored: false,
            includeUntracked: true
        )
        let hasTreeConflicts = detailed.items.contains { $0.treeConflicted }

        if shouldNormalizeMergeinfo && skipped.isEmpty && !hasTreeConflicts {
            let afterMergeinfo = (try? await svnProvider.getPropertiesMap(repoPath: tempWC.path, recursive: true, propertyName: "svn:mergeinfo")) ?? [:]
            let addedPaths = Set(detailed.items.filter { $0.item.status == .added }.map(\.item.relativePath))

            // Remove or restore unintended subtree mergeinfo created solely by sparse hydration
            for (path, afterVal) in afterMergeinfo where path != "." && !path.isEmpty {
                if addedPaths.contains(path) { continue }
                let prevVal = beforeMergeinfo[path]
                if prevVal != afterVal {
                    if let prevVal {
                        _ = try? await svnProvider.setProperty(repoPath: tempWC.path, target: path, name: "svn:mergeinfo", value: prevVal)
                    } else {
                        _ = try? await svnProvider.deleteProperty(repoPath: tempWC.path, target: path, name: "svn:mergeinfo")
                    }
                    mergeinfoNormalized = true
                }
            }

            if let afterRoot = afterMergeinfo["."] {
                let sourceRel = SvnURLHelper.relativePath(of: cleanSource, under: analysis.sourceInfo.repositoryRoot)
                let normalized = SvnMergeinfoHelper.normalizeRootMergeinfo(
                    before: beforeMergeinfo["."],
                    after: afterRoot,
                    sourceRelativePath: sourceRel
                )
                if normalized != afterRoot {
                    _ = try await svnProvider.setProperty(repoPath: tempWC.path, target: ".", name: "svn:mergeinfo", value: normalized)
                    mergeinfoNormalized = true
                }
            }

            if mergeinfoNormalized {
                detailed = try await svnProvider.detailedStatus(
                    repoPath: tempWC.path,
                    checkRemote: false,
                    includeIgnored: false,
                    includeUntracked: true
                )
            }
        }

        let actionable = Self.filterActionableStatusItems(detailed.items)
        let conflicts = actionable.filter { $0.item.status == .unmerged }
        let suggestedMsg = await buildSuggestedCommitMessage(
            sourceURL: cleanSource,
            targetURL: cleanTarget,
            options: effectiveOptions,
            analysis: analysis,
            environment: environment,
            auth: auth
        )

        keepTempWC = true
        return SvnRemoteMergeSession(
            tempWorkingCopyPath: tempWC.path,
            sourceURL: cleanSource,
            targetURL: cleanTarget,
            targetRepoRootURL: analysis.targetInfo.repositoryRoot,
            isSparseWC: isSparseWC,
            isForeignRepository: analysis.isForeignRepository,
            strategyDescription: strategyDescription,
            statusItems: actionable,
            conflictedItems: conflicts,
            skippedPaths: skipped,
            mergeinfoNormalized: mergeinfoNormalized,
            suggestedCommitMessage: suggestedMsg,
            rawMergeOutput: combinedOutput
        )
    }

    public func refreshSessionStatus(_ session: SvnRemoteMergeSession) async throws -> SvnRemoteMergeSession {
        let detailed = try await svnProvider.detailedStatus(
            repoPath: session.tempWorkingCopyPath,
            checkRemote: false,
            includeIgnored: false,
            includeUntracked: true
        )
        let actionable = Self.filterActionableStatusItems(detailed.items)
        var updated = session
        updated.statusItems = actionable
        updated.conflictedItems = actionable.filter { $0.item.status == .unmerged }
        return updated
    }

    public func resolveConflict(
        in session: SvnRemoteMergeSession,
        paths: [String],
        accept: SvnConflictAccept
    ) async throws -> SvnRemoteMergeSession {
        _ = try await svnProvider.resolveConflict(
            repoPath: session.tempWorkingCopyPath,
            paths: paths,
            accept: accept
        )
        return try await refreshSessionStatus(session)
    }

    public func updateSessionForOutOfDate(
        _ session: SvnRemoteMergeSession,
        environment: [String: String]? = nil,
        auth: SvnAuthOverrides = SvnAuthOverrides(),
        onOutputLine: (@Sendable (String, Bool) -> Void)? = nil
    ) async throws -> SvnRemoteMergeSession {
        _ = try await svnProvider.update(
            repoPath: session.tempWorkingCopyPath,
            options: SvnUpdateOptions(ignoreExternals: true, accept: .postpone),
            environment: environment,
            auth: auth,
            onOutputLine: onOutputLine
        )
        return try await refreshSessionStatus(session)
    }

    public func commitSession(
        _ session: SvnRemoteMergeSession,
        message: String,
        environment: [String: String]? = nil,
        auth: SvnAuthOverrides = SvnAuthOverrides(),
        onOutputLine: (@Sendable (String, Bool) -> Void)? = nil
    ) async throws -> VcsCommandResult {
        let result = try await svnProvider.svnCommit(
            repoPath: session.tempWorkingCopyPath,
            paths: [],
            message: message,
            environment: environment,
            auth: auth,
            onOutputLine: onOutputLine
        )
        // Clean up temporary working copy only after successful commit so out-of-date errors can update & retry.
        try? FileManager.default.removeItem(atPath: session.tempWorkingCopyPath)
        return result
    }

    public func discardSession(_ session: SvnRemoteMergeSession) {
        guard !session.tempWorkingCopyPath.isEmpty else { return }
        try? FileManager.default.removeItem(atPath: session.tempWorkingCopyPath)
    }

    // MARK: - Sparse Hydration Helpers

    private func hydrateSparsePaths(
        in wcPath: String,
        items: [SvnDiffSummarizeItem],
        hydrateLeavesForMissingParents: Bool = false,
        environment: [String: String]?,
        auth: SvnAuthOverrides,
        onOutputLine: (@Sendable (String, Bool) -> Void)?
    ) async throws {
        guard !items.isEmpty else { return }
        let fm = FileManager.default

        var dirsByDepth: [Int: Set<String>] = [:]
        var leafTargets = Set<String>()

        for item in items {
            let cleanPath = item.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !cleanPath.isEmpty, cleanPath != "." else { continue }
            let parts = cleanPath.split(separator: "/").map(String.init)
            guard !parts.isEmpty else { continue }

            // Collect all ancestor directory components
            if parts.count > 1 {
                var accum = ""
                for idx in 0..<(parts.count - 1) {
                    accum = accum.isEmpty ? parts[idx] : "\(accum)/\(parts[idx])"
                    dirsByDepth[idx + 1, default: []].insert(accum)
                }
            }

            if item.kind == "dir" {
                if item.action == "D" || item.action == "R" || hydrateLeavesForMissingParents {
                    leafTargets.insert(cleanPath)
                } else if item.action != "A" || item.propsModified {
                    dirsByDepth[parts.count, default: []].insert(cleanPath)
                }
            } else {
                leafTargets.insert(cleanPath)
            }
        }

        // Hydrate directories level-by-level with --set-depth empty (zero file payload)
        let sortedDepths = dirsByDepth.keys.sorted()
        for depth in sortedDepths {
            let candidates = (dirsByDepth[depth] ?? []).sorted().filter { dirPath in
                let parentRel = (dirPath as NSString).deletingLastPathComponent
                let parentAbs = parentRel.isEmpty ? wcPath : PathUtils.normalize("\(wcPath)/\(parentRel)")
                var isDir: ObjCBool = false
                return fm.fileExists(atPath: parentAbs, isDirectory: &isDir) && isDir.boolValue
            }
            for batch in Self.chunked(candidates, size: 40) {
                let escaped = batch.map { svnProvider.escapePegPath($0) }
                _ = try await svnProvider.update(
                    repoPath: wcPath,
                    options: SvnUpdateOptions(paths: escaped, depth: .empty, setDepthSticky: true, ignoreExternals: true),
                    environment: environment,
                    auth: auth,
                    onOutputLine: { line, _ in onOutputLine?(line, false) }
                )
            }
        }

        // Hydrate affected files and deleted/replaced directories whose parent exists on disk
        let existingParentLeaves = leafTargets.sorted().filter { path in
            let parentRel = (path as NSString).deletingLastPathComponent
            let parentAbs = parentRel.isEmpty ? wcPath : PathUtils.normalize("\(wcPath)/\(parentRel)")
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: parentAbs, isDirectory: &isDir) && isDir.boolValue
        }
        for batch in Self.chunked(existingParentLeaves, size: 40) {
            let escaped = batch.map { svnProvider.escapePegPath($0) }
            _ = try await svnProvider.update(
                repoPath: wcPath,
                options: SvnUpdateOptions(paths: escaped, depth: .infinity, setDepthSticky: true, ignoreExternals: true),
                environment: environment,
                auth: auth,
                onOutputLine: { line, _ in onOutputLine?(line, false) }
            )
        }
    }

    private func buildSuggestedCommitMessage(
        sourceURL: String,
        targetURL: String,
        options: SvnMergeOptions,
        analysis: SvnRemoteMergeAnalysis,
        environment: [String: String]?,
        auth: SvnAuthOverrides
    ) async -> String {
        let srcLabel = analysis.sourceInfo.relativeURL.isEmpty
            ? SvnURLHelper.displayName(of: sourceURL)
            : analysis.sourceInfo.relativeURL

        switch options.mode {
        case .twoTrees:
            let r1 = options.revision1 ?? "HEAD"
            let r2 = options.revision2 ?? "HEAD"
            let src2 = options.sourceURL2.flatMap { $0.isEmpty ? nil : $0 } ?? sourceURL
            return "Merge \(srcLabel)@\(r1)..\(SvnURLHelper.displayName(of: src2))@\(r2) into \(SvnURLHelper.displayName(of: targetURL))"

        case .range:
            let rawRange = options.revisionRange.trimmingCharacters(in: .whitespacesAndNewlines)
            let prefix = options.reverseMerge ? "Reverse-merge" : "Merged"
            let rangeDisplay = rawRange.isEmpty ? analysis.resolvedRevisionRange : rawRange
            var header = rangeDisplay.isEmpty
                ? "\(prefix) changes from \(srcLabel):"
                : "\(prefix) revision(s) \(rangeDisplay) from \(srcLabel):"

            let singleRevs = Self.extractExplicitSingleRevisions(from: rangeDisplay, limit: 8)
            var summaries: [String] = []
            for rev in singleRevs {
                if let commits = try? await svnProvider.svnLog(
                    target: sourceURL,
                    repoPath: nil,
                    revisionRange: rev,
                    limit: 1,
                    environment: environment,
                    auth: auth
                ), let first = commits.first {
                    let subj = first.subject.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !subj.isEmpty && subj != "(no message)" {
                        summaries.append("r\(rev): \(subj)")
                    }
                }
            }
            if !summaries.isEmpty {
                header += "\n\n" + summaries.joined(separator: "\n")
            }
            return header
        }
    }

    // MARK: - Static Helpers

    private static func filterActionableStatusItems(_ items: [SvnDetailedStatusItem]) -> [SvnDetailedStatusItem] {
        items.filter { entry in
            let st = entry.item.status
            return st != .normal && st != .ignored && st != .external
        }
    }

    public static func parseSkippedPaths(from output: String) -> [String] {
        var found: [String] = []
        var seen = Set<String>()
        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("Skipped ") else { continue }
            if let firstQuote = trimmed.firstIndex(of: "'"),
               let lastQuote = trimmed.lastIndex(of: "'"),
               firstQuote < lastQuote {
                let rawPath = String(trimmed[trimmed.index(after: firstQuote)..<lastQuote])
                let clean = rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if !clean.isEmpty && clean != "." && seen.insert(clean).inserted {
                    found.append(clean)
                }
            }
        }
        return found
    }

    private static func coalesceRevisionsToRangeString(_ revisions: [String]) -> String {
        let ints = revisions.compactMap { Int($0) }.sorted()
        guard !ints.isEmpty else { return revisions.joined(separator: ",") }
        if ints.count != revisions.count {
            return revisions.joined(separator: ",")
        }
        var parts: [String] = []
        var runStart = ints[0]
        var runEnd = ints[0]
        for rev in ints.dropFirst() {
            if rev == runEnd + 1 {
                runEnd = rev
            } else {
                parts.append(formatContiguousRun(start: runStart, end: runEnd))
                runStart = rev
                runEnd = rev
            }
        }
        parts.append(formatContiguousRun(start: runStart, end: runEnd))
        return parts.joined(separator: ",")
    }

    private static func formatContiguousRun(start: Int, end: Int) -> String {
        if start == end {
            return String(start)
        }
        let left = max(0, start - 1)
        return "\(left):\(end)"
    }

    private static func extractExplicitSingleRevisions(from rangeText: String, limit: Int) -> [String] {
        var revs: [String] = []
        for token in rangeText.split(separator: ",").map({ String($0).trimmingCharacters(in: .whitespaces) }) where !token.isEmpty {
            if !token.contains(":") && Int(token) != nil {
                revs.append(token)
            }
            if revs.count >= limit { break }
        }
        return revs
    }

    private static func chunked<T>(_ array: [T], size: Int) -> [[T]] {
        guard size > 0, !array.isEmpty else { return [] }
        var chunks: [[T]] = []
        var idx = 0
        while idx < array.count {
            let end = min(idx + size, array.count)
            chunks.append(Array(array[idx..<end]))
            idx = end
        }
        return chunks
    }
}

private final class MergeOutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.withLock { lines.append(line) }
    }

    func clear() {
        lock.withLock { lines.removeAll(keepingCapacity: true) }
    }

    var joinedText: String {
        lock.withLock { lines.joined(separator: "\n") }
    }
}
