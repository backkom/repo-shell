import Foundation

// MARK: - SVN URL Helpers

public enum SvnURLHelper {
    private static let pathSegmentAllowed: CharacterSet = {
        var set = CharacterSet.urlPathAllowed
        set.remove(charactersIn: "/@")
        return set
    }()

    public static func isRemoteURL(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.contains("://") || trimmed.hasPrefix("^/")
    }

    public static func trimTrailingSlash(_ url: String) -> String {
        var res = url.trimmingCharacters(in: .whitespacesAndNewlines)
        while res.hasSuffix("/") && res != "file:///" && !res.hasSuffix("://") {
            res.removeLast()
        }
        return res
    }

    public static func appendPathSegment(_ segment: String, to baseURL: String) -> String {
        let cleanBase = trimTrailingSlash(baseURL)
        let cleanSeg = segment.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleanSeg.isEmpty else { return cleanBase }
        let encoded = cleanSeg.addingPercentEncoding(withAllowedCharacters: pathSegmentAllowed) ?? cleanSeg
        if cleanBase.isEmpty { return encoded }
        if cleanBase == "file:///" { return "file:///\(encoded)" }
        return "\(cleanBase)/\(encoded)"
    }

    public static func appendRelativePath(_ relativePath: String, to baseURL: String) -> String {
        var current = trimTrailingSlash(baseURL)
        let segments = relativePath.split(separator: "/").map(String.init)
        for seg in segments where !seg.isEmpty {
            current = appendPathSegment(seg, to: current)
        }
        return current
    }

    public static func parentURL(of urlString: String) -> String? {
        let clean = trimTrailingSlash(urlString)
        guard !clean.isEmpty, clean != "file:///" else { return nil }
        guard let schemeRange = clean.range(of: "://") else {
            guard let lastSlash = clean.lastIndex(of: "/"), lastSlash != clean.startIndex else { return nil }
            return String(clean[..<lastSlash])
        }
        let afterScheme = schemeRange.upperBound
        let pathStart: String.Index
        if clean.lowercased().hasPrefix("file://") {
            pathStart = afterScheme
        } else {
            guard let firstPathSlash = clean[afterScheme...].firstIndex(of: "/") else {
                return nil
            }
            pathStart = firstPathSlash
        }
        guard let lastSlash = clean[pathStart...].lastIndex(of: "/") else {
            return nil
        }
        if clean.lowercased().hasPrefix("file://") && lastSlash == afterScheme {
            return "file:///"
        }
        if lastSlash <= pathStart {
            return String(clean[..<pathStart])
        }
        return String(clean[..<lastSlash])
    }

    public static func displayName(of urlString: String) -> String {
        let clean = trimTrailingSlash(urlString)
        if clean == "file:///" { return "/" }
        if let lastSlash = clean.lastIndex(of: "/") {
            let tail = String(clean[clean.index(after: lastSlash)...])
            return decodePath(tail)
        }
        return decodePath(clean)
    }

    public static func decodePath(_ raw: String) -> String {
        raw.removingPercentEncoding ?? raw
    }

    public static func canonicalKey(_ url: String) -> String {
        trimTrailingSlash(decodePath(url))
    }

    public static func relativePath(of fullURL: String, under baseURL: String) -> String? {
        let cleanBase = trimTrailingSlash(baseURL)
        let cleanFull = trimTrailingSlash(fullURL)
        if cleanFull == cleanBase { return "" }
        if !cleanBase.isEmpty {
            let prefix = cleanBase == "file:///" ? cleanBase : "\(cleanBase)/"
            if cleanFull.hasPrefix(prefix) {
                return decodePath(String(cleanFull.dropFirst(prefix.count)))
            }
        }

        let decBase = trimTrailingSlash(decodePath(cleanBase))
        let decFull = trimTrailingSlash(decodePath(cleanFull))
        if decFull == decBase { return "" }
        if !decBase.isEmpty {
            let prefix = decBase == "file:///" ? decBase : "\(decBase)/"
            if decFull.hasPrefix(prefix) {
                return String(decFull.dropFirst(prefix.count))
            }
        }
        return nil
    }

    public static func resolveExternalURL(_ externalURL: String, folderURL: String, repoRootURL: String?) -> String? {
        let trimmed = externalURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("://") {
            return trimTrailingSlash(trimmed)
        }

        if trimmed.hasPrefix("^/") {
            guard let rawRoot = repoRootURL.map(trimTrailingSlash), !rawRoot.isEmpty else { return nil }
            let suffix = String(trimmed.dropFirst(2))
            return resolveRelativeSegments(suffix, from: rawRoot)
        }

        let cleanFolder = trimTrailingSlash(folderURL)
        if trimmed.hasPrefix("//") {
            guard let schemeIdx = cleanFolder.range(of: "://")?.lowerBound else { return nil }
            let scheme = String(cleanFolder[..<schemeIdx])
            return trimTrailingSlash("\(scheme):\(trimmed)")
        }

        if trimmed.hasPrefix("/") {
            if cleanFolder.lowercased().hasPrefix("file://") {
                return trimTrailingSlash("file://\(trimmed)")
            }
            if let schemeRange = cleanFolder.range(of: "://") {
                let afterScheme = schemeRange.upperBound
                let authorityEnd = cleanFolder[afterScheme...].firstIndex(of: "/") ?? cleanFolder.endIndex
                let origin = String(cleanFolder[..<authorityEnd])
                return trimTrailingSlash("\(origin)\(trimmed)")
            }
            return nil
        }

        return resolveRelativeSegments(trimmed, from: cleanFolder)
    }

    private static func resolveRelativeSegments(_ relative: String, from base: String) -> String? {
        let cleanBase = trimTrailingSlash(base)
        guard let schemeRange = cleanBase.range(of: "://") else { return nil }
        let afterScheme = schemeRange.upperBound
        let isFile = cleanBase.lowercased().hasPrefix("file://")
        let rootPrefix: String
        let basePath: String
        if isFile {
            rootPrefix = "file://"
            basePath = String(cleanBase[afterScheme...])
        } else {
            let slashIdx = cleanBase[afterScheme...].firstIndex(of: "/") ?? cleanBase.endIndex
            rootPrefix = String(cleanBase[..<slashIdx])
            basePath = slashIdx < cleanBase.endIndex ? String(cleanBase[slashIdx...]) : ""
        }

        var stack = basePath.split(separator: "/").map(String.init)
        for part in relative.split(separator: "/").map(String.init) {
            if part == "." || part.isEmpty {
                continue
            } else if part == ".." {
                if !stack.isEmpty {
                    stack.removeLast()
                }
            } else {
                stack.append(part)
            }
        }
        let joined = stack.joined(separator: "/")
        return trimTrailingSlash(joined.isEmpty ? "\(rootPrefix)/" : "\(rootPrefix)/\(joined)")
    }
}

// MARK: - svn:externals Parser & Serializer

public struct SvnExternalEntry: Identifiable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var localPath: String
    public var url: String
    public var operativeRevision: String
    public var pegRevision: String

    public init(
        id: UUID = UUID(),
        localPath: String = "",
        url: String = "",
        operativeRevision: String = "",
        pegRevision: String = ""
    ) {
        self.id = id
        self.localPath = localPath
        self.url = url
        self.operativeRevision = operativeRevision
        self.pegRevision = pegRevision
    }

    public var cleanedLocalPath: String {
        var value = localPath.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasPrefix("./") {
            value = String(value.dropFirst(2))
        }
        return value.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    public var effectivePinnedRevision: String? {
        let op = operativeRevision.trimmingCharacters(in: .whitespacesAndNewlines)
        if !op.isEmpty { return op }
        let peg = pegRevision.trimmingCharacters(in: .whitespacesAndNewlines)
        if !peg.isEmpty { return peg }
        return nil
    }
}

public enum SvnExternalsParser {
    public static func parse(_ raw: String) -> (entries: [SvnExternalEntry], preservedComments: [String]) {
        var entries: [SvnExternalEntry] = []
        var comments: [String] = []

        for rawLine in raw.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if trimmed.hasPrefix("#") {
                comments.append(rawLine)
                continue
            }

            let tokens = tokenize(trimmed)
            guard tokens.count >= 2 else { continue }

            var idx = 0
            var operativeRev = ""

            if tokens[0] == "-r", tokens.count >= 4 {
                operativeRev = tokens[1]
                idx = 2
            } else if tokens[0].hasPrefix("-r"), tokens[0].count > 2, tokens.count >= 3 {
                operativeRev = String(tokens[0].dropFirst(2))
                idx = 1
            }

            let remaining = Array(tokens[idx...])
            guard remaining.count >= 2 else { continue }

            // SVN 1.5+ format: [-r REV] URL[@PEG] LOCAL_PATH
            // Legacy 1.4 format: LOCAL_PATH [-r REV] URL
            if operativeRev.isEmpty && !looksLikeExternalURL(remaining[0]) && looksLikeExternalURL(remaining.last ?? "") {
                var legacyRev = ""
                let urlToken: String
                if remaining.count >= 4 && remaining[1] == "-r" {
                    legacyRev = remaining[2]
                    urlToken = remaining[3]
                } else if remaining.count >= 3 && remaining[1].hasPrefix("-r") && remaining[1].count > 2 {
                    legacyRev = String(remaining[1].dropFirst(2))
                    urlToken = remaining[2]
                } else {
                    urlToken = remaining[1]
                }
                let (url, peg) = splitPegRevision(urlToken)
                entries.append(SvnExternalEntry(
                    localPath: remaining[0],
                    url: url,
                    operativeRevision: legacyRev,
                    pegRevision: peg
                ))
            } else {
                let (url, peg) = splitPegRevision(remaining[0])
                let localPath = remaining[1]
                entries.append(SvnExternalEntry(
                    localPath: localPath,
                    url: url,
                    operativeRevision: operativeRev,
                    pegRevision: peg
                ))
            }
        }

        return (entries, comments)
    }

    public static func serialize(_ entries: [SvnExternalEntry], preservedComments: [String] = []) -> String {
        var lines: [String] = preservedComments
        for entry in entries {
            let url = entry.url.trimmingCharacters(in: .whitespacesAndNewlines)
            let local = entry.localPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !url.isEmpty, !local.isEmpty else { continue }

            var parts: [String] = []
            let opRev = entry.operativeRevision.trimmingCharacters(in: .whitespacesAndNewlines)
            if !opRev.isEmpty {
                parts.append("-r")
                parts.append(opRev)
            }
            let peg = entry.pegRevision.trimmingCharacters(in: .whitespacesAndNewlines)
            let urlWithPeg = peg.isEmpty ? url : "\(url)@\(peg)"
            parts.append(quoteIfNeeded(urlWithPeg))
            parts.append(quoteIfNeeded(local))
            lines.append(parts.joined(separator: " "))
        }
        return lines.joined(separator: "\n")
    }

    private static func looksLikeExternalURL(_ token: String) -> Bool {
        token.contains("://")
            || token.hasPrefix("^/")
            || token.hasPrefix("//")
            || token.hasPrefix("/")
            || token.hasPrefix("../")
            || token.hasPrefix("./")
    }

    private static func splitPegRevision(_ urlToken: String) -> (url: String, peg: String) {
        let searchStart: String.Index
        if let lastSlash = urlToken.lastIndex(of: "/") {
            searchStart = urlToken.index(after: lastSlash)
        } else {
            searchStart = urlToken.startIndex
        }
        guard searchStart < urlToken.endIndex,
              let atIdx = urlToken[searchStart...].lastIndex(of: "@") else {
            return (urlToken, "")
        }
        let peg = String(urlToken[urlToken.index(after: atIdx)...])
        if peg.isEmpty {
            return (String(urlToken[..<atIdx]), "")
        }
        return (String(urlToken[..<atIdx]), peg)
    }

    private static func quoteIfNeeded(_ token: String) -> String {
        if token.contains(where: { $0.isWhitespace }) {
            let escaped = token.replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(escaped)\""
        }
        return token
    }

    private static func tokenize(_ line: String) -> [String] {
        var result: [String] = []
        var current = ""
        var quoteChar: Character?
        var escaping = false

        for ch in line {
            if escaping {
                current.append(ch)
                escaping = false
                continue
            }
            if ch == "\\" && quoteChar != "'" {
                escaping = true
                continue
            }
            if let q = quoteChar {
                if ch == q {
                    quoteChar = nil
                } else {
                    current.append(ch)
                }
            } else if ch == "\"" || ch == "'" {
                quoteChar = ch
            } else if ch.isWhitespace {
                if !current.isEmpty {
                    result.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }
}

// MARK: - svn:mergeinfo Helpers

public struct SvnMergeinfoRange: Equatable, Hashable, Sendable {
    public var start: Int
    public var end: Int
    public var inheritable: Bool

    public init(start: Int, end: Int, inheritable: Bool = true) {
        self.start = min(start, end)
        self.end = max(start, end)
        self.inheritable = inheritable
    }

    public var formatted: String {
        let core = start == end ? "\(start)" : "\(start)-\(end)"
        return inheritable ? core : "\(core)*"
    }
}

public enum SvnMergeinfoHelper {
    public static func parse(_ raw: String) -> [String: [SvnMergeinfoRange]] {
        var result: [String: [SvnMergeinfoRange]] = [:]
        for rawLine in raw.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, let colonIdx = line.lastIndex(of: ":") else { continue }
            let path = String(line[..<colonIdx])
            let rangesStr = String(line[line.index(after: colonIdx)...])
            var parsed: [SvnMergeinfoRange] = []
            for token in rangesStr.split(separator: ",").map(String.init) {
                var clean = token.trimmingCharacters(in: .whitespaces)
                guard !clean.isEmpty else { continue }
                var inheritable = true
                if clean.hasSuffix("*") {
                    inheritable = false
                    clean.removeLast()
                }
                if let dash = clean.firstIndex(of: "-") {
                    if let s = Int(clean[..<dash]), let e = Int(clean[clean.index(after: dash)...]) {
                        parsed.append(SvnMergeinfoRange(start: s, end: e, inheritable: inheritable))
                    }
                } else if let s = Int(clean) {
                    parsed.append(SvnMergeinfoRange(start: s, end: s, inheritable: inheritable))
                }
            }
            if !parsed.isEmpty {
                result[path] = coalesce(parsed)
            }
        }
        return result
    }

    public static func format(_ map: [String: [SvnMergeinfoRange]]) -> String {
        let sortedPaths = map.keys.sorted()
        var lines: [String] = []
        for path in sortedPaths {
            guard let ranges = map[path], !ranges.isEmpty else { continue }
            let coalesced = coalesce(ranges)
            let formattedRanges = coalesced.map(\.formatted).joined(separator: ",")
            lines.append("\(path):\(formattedRanges)")
        }
        return lines.joined(separator: "\n")
    }

    /// Promotes newly introduced non-inheritable (`*`) ranges in `after` to inheritable,
    /// while preserving any `*` revisions that were already non-inheritable in `before`.
    public static func normalizeRootMergeinfo(
        before: String?,
        after: String,
        sourceRelativePath: String? = nil
    ) -> String {
        let beforeMap = parse(before ?? "")
        var afterMap = parse(after)
        let normSource = sourceRelativePath.map { path -> String in
            path.hasPrefix("/") ? path : "/\(path)"
        }

        for (path, afterRanges) in afterMap {
            if let normSource, path != normSource {
                continue
            }
            let preExistingNonInheritable = (beforeMap[path] ?? []).filter { !$0.inheritable }
            var nextRanges: [SvnMergeinfoRange] = []

            for r in afterRanges {
                if r.inheritable {
                    nextRanges.append(r)
                    continue
                }
                let (keptNonInheritable, newlyAdded) = subtractRanges(r, subtracting: preExistingNonInheritable)
                nextRanges.append(contentsOf: keptNonInheritable.map {
                    SvnMergeinfoRange(start: $0.start, end: $0.end, inheritable: false)
                })
                nextRanges.append(contentsOf: newlyAdded.map {
                    SvnMergeinfoRange(start: $0.start, end: $0.end, inheritable: true)
                })
            }
            afterMap[path] = coalesce(nextRanges)
        }

        return format(afterMap)
    }

    private static func subtractRanges(
        _ target: SvnMergeinfoRange,
        subtracting blockers: [SvnMergeinfoRange]
    ) -> (kept: [SvnMergeinfoRange], remainder: [SvnMergeinfoRange]) {
        if blockers.isEmpty {
            return ([], [target])
        }
        let sortedBlockers = blockers.sorted { $0.start < $1.start }
        var kept: [SvnMergeinfoRange] = []
        var remainder: [SvnMergeinfoRange] = []
        var cursor = target.start

        for b in sortedBlockers {
            if b.end < cursor { continue }
            if b.start > target.end { break }
            if b.start > cursor {
                remainder.append(SvnMergeinfoRange(start: cursor, end: min(target.end, b.start - 1), inheritable: true))
            }
            let overlapStart = max(cursor, b.start)
            let overlapEnd = min(target.end, b.end)
            if overlapStart <= overlapEnd {
                kept.append(SvnMergeinfoRange(start: overlapStart, end: overlapEnd, inheritable: false))
                cursor = overlapEnd + 1
            }
            if cursor > target.end { break }
        }
        if cursor <= target.end {
            remainder.append(SvnMergeinfoRange(start: cursor, end: target.end, inheritable: true))
        }
        return (kept, remainder)
    }

    private static func coalesce(_ ranges: [SvnMergeinfoRange]) -> [SvnMergeinfoRange] {
        guard !ranges.isEmpty else { return [] }
        let sorted = ranges.sorted {
            if $0.start != $1.start { return $0.start < $1.start }
            if $0.end != $1.end { return $0.end < $1.end }
            return $0.inheritable && !$1.inheritable
        }
        var out: [SvnMergeinfoRange] = []
        for item in sorted {
            if let last = out.last,
               last.inheritable == item.inheritable,
               item.start <= last.end + 1 {
                out[out.count - 1] = SvnMergeinfoRange(
                    start: last.start,
                    end: max(last.end, item.end),
                    inheritable: last.inheritable
                )
            } else {
                out.append(item)
            }
        }
        return out
    }
}

// MARK: - SVN Repo-browser Tree Nodes

public struct SvnBrowserTreeCrumb: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let remoteURL: String
    public let isExternal: Bool
    public let pinnedRevision: String?
    public let externalEntry: SvnExternalEntry?
    public let repoRootURL: String?

    public init(
        id: String,
        name: String,
        remoteURL: String,
        isExternal: Bool = false,
        pinnedRevision: String? = nil,
        externalEntry: SvnExternalEntry? = nil,
        repoRootURL: String? = nil
    ) {
        self.id = id
        self.name = name
        self.remoteURL = remoteURL
        self.isExternal = isExternal
        self.pinnedRevision = pinnedRevision
        self.externalEntry = externalEntry
        self.repoRootURL = repoRootURL
    }
}

public struct SvnBrowserTreeNode: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let remoteURL: String
    public let isExternal: Bool
    public let pinnedRevision: String?
    public let externalEntry: SvnExternalEntry?
    public let repoRootURL: String?
    public let breadcrumbs: [SvnBrowserTreeCrumb]

    public init(
        id: String,
        name: String,
        remoteURL: String,
        isExternal: Bool = false,
        pinnedRevision: String? = nil,
        externalEntry: SvnExternalEntry? = nil,
        repoRootURL: String? = nil,
        breadcrumbs: [SvnBrowserTreeCrumb]
    ) {
        self.id = id
        self.name = name
        self.remoteURL = remoteURL
        self.isExternal = isExternal
        self.pinnedRevision = pinnedRevision
        self.externalEntry = externalEntry
        self.repoRootURL = repoRootURL
        self.breadcrumbs = breadcrumbs
    }

    public var parentNode: SvnBrowserTreeNode? {
        guard breadcrumbs.count >= 2 else { return nil }
        return Self.fromBreadcrumbs(Array(breadcrumbs.dropLast()))
    }

    public static func root(url: String, repoRootURL: String? = nil) -> SvnBrowserTreeNode {
        let clean = SvnURLHelper.trimTrailingSlash(url)
        let id = SvnURLHelper.canonicalKey(clean)
        let name = SvnURLHelper.displayName(of: clean)
        let trimmedRoot = repoRootURL.map(SvnURLHelper.trimTrailingSlash)
        let rootForResolve = (trimmedRoot?.isEmpty == false ? trimmedRoot : nil) ?? (clean.isEmpty ? nil : clean)
        let crumb = SvnBrowserTreeCrumb(
            id: id,
            name: name,
            remoteURL: clean,
            isExternal: false,
            pinnedRevision: nil,
            externalEntry: nil,
            repoRootURL: rootForResolve
        )
        return SvnBrowserTreeNode(
            id: id,
            name: name,
            remoteURL: clean,
            isExternal: false,
            pinnedRevision: nil,
            externalEntry: nil,
            repoRootURL: rootForResolve,
            breadcrumbs: [crumb]
        )
    }

    public static func fromBreadcrumbs(_ crumbs: [SvnBrowserTreeCrumb]) -> SvnBrowserTreeNode? {
        guard let last = crumbs.last else { return nil }
        return SvnBrowserTreeNode(
            id: last.id,
            name: last.name,
            remoteURL: last.remoteURL,
            isExternal: last.isExternal,
            pinnedRevision: last.pinnedRevision,
            externalEntry: last.externalEntry,
            repoRootURL: last.repoRootURL,
            breadcrumbs: crumbs
        )
    }

    public func childFolder(named childName: String) -> SvnBrowserTreeNode {
        let cleanChild = childName.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let childID = "\(id)/\(cleanChild)"
        let childURL = SvnURLHelper.appendPathSegment(cleanChild, to: remoteURL)
        let crumb = SvnBrowserTreeCrumb(
            id: childID,
            name: cleanChild,
            remoteURL: childURL,
            isExternal: false,
            pinnedRevision: pinnedRevision,
            externalEntry: nil,
            repoRootURL: repoRootURL
        )
        return SvnBrowserTreeNode(
            id: childID,
            name: cleanChild,
            remoteURL: childURL,
            isExternal: false,
            pinnedRevision: pinnedRevision,
            externalEntry: nil,
            repoRootURL: repoRootURL,
            breadcrumbs: breadcrumbs + [crumb]
        )
    }

    public func childExternal(entry: SvnExternalEntry, resolvedURL: String, duplicateIndex: Int = 0) -> SvnBrowserTreeNode {
        let cleanLocal = entry.cleanedLocalPath.isEmpty ? SvnURLHelper.displayName(of: resolvedURL) : entry.cleanedLocalPath
        let cleanResolved = SvnURLHelper.trimTrailingSlash(resolvedURL)
        let suffix = duplicateIndex > 0 ? "#\(duplicateIndex)" : ""
        let childID = "\(id)/@ext/\(cleanLocal)::\(SvnURLHelper.canonicalKey(cleanResolved))\(suffix)"
        let childPinned = entry.effectivePinnedRevision ?? pinnedRevision
        let childRepoRoot: String?
        if let root = repoRootURL, !root.isEmpty,
           SvnURLHelper.relativePath(of: cleanResolved, under: root) != nil {
            childRepoRoot = root
        } else {
            childRepoRoot = nil
        }
        let crumb = SvnBrowserTreeCrumb(
            id: childID,
            name: cleanLocal,
            remoteURL: cleanResolved,
            isExternal: true,
            pinnedRevision: childPinned,
            externalEntry: entry,
            repoRootURL: childRepoRoot
        )
        return SvnBrowserTreeNode(
            id: childID,
            name: cleanLocal,
            remoteURL: cleanResolved,
            isExternal: true,
            pinnedRevision: childPinned,
            externalEntry: entry,
            repoRootURL: childRepoRoot,
            breadcrumbs: breadcrumbs + [crumb]
        )
    }

    public static func canonicalNode(forURL targetURL: String, underRoot rootURL: String) -> SvnBrowserTreeNode {
        var node = root(url: rootURL, repoRootURL: rootURL)
        if let rel = SvnURLHelper.relativePath(of: targetURL, under: rootURL), !rel.isEmpty {
            for seg in rel.split(separator: "/").map(String.init) where !seg.isEmpty {
                node = node.childFolder(named: seg)
            }
        }
        return node
    }

    public func cacheKey(defaultRevision: String) -> String {
        let rev = (pinnedRevision ?? defaultRevision).trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = rev.isEmpty ? "HEAD" : rev
        return "\(SvnURLHelper.canonicalKey(remoteURL))@@\(effective)"
    }
}
