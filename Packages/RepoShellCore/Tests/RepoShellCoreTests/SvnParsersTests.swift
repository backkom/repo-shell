import XCTest
@testable import RepoShellShared
@testable import RepoShellVcs

final class SvnParsersTests: XCTestCase {

    func testParseInfoXmlAndFormattedBranchName() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <info>
          <entry path="." revision="1420" kind="dir">
            <url>https://svn.example.com/repo/branches/v2-release</url>
            <relative-url>^/branches/v2-release</relative-url>
            <repository>
              <root>https://svn.example.com/repo</root>
              <uuid>12345678-1234-1234-1234-1234567890ab</uuid>
            </repository>
            <wc-info>
              <wcroot-abspath>/Users/dev/project</wcroot-abspath>
            </wc-info>
            <commit revision="1418">
              <author>alice</author>
              <date>2026-05-01T08:30:15.123456Z</date>
            </commit>
          </entry>
        </info>
        """
        let entries = try SvnXmlParsers.parseInfoXml(Data(xml.utf8))
        XCTAssertEqual(entries.count, 1)
        let info = entries[0]
        XCTAssertEqual(info.revision, "1420")
        XCTAssertEqual(info.lastChangedRev, "1418")
        XCTAssertEqual(info.lastChangedAuthor, "alice")
        XCTAssertEqual(info.wcRoot, "/Users/dev/project")
        XCTAssertEqual(info.formattedBranchName, "branches/v2-release (r1420)")

        var trunk = info
        trunk.relativeURL = "^/trunk"
        XCTAssertEqual(trunk.formattedBranchName, "trunk (r1420)")

        var root = info
        root.relativeURL = "^/"
        XCTAssertEqual(root.formattedBranchName, "root (r1420)")
    }

    func testParseStatusXmlAllStatusesChangelistsAndRemoteStatus() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <status>
          <target path=".">
            <entry path="mod.swift">
              <wc-status item="modified" props="none" revision="10"><commit revision="9"><author>bob</author></commit></wc-status>
              <repos-status item="modified" props="none"><lock><owner>carol</owner><comment>editing</comment><token>opaquelocktoken:1</token></lock></repos-status>
            </entry>
            <entry path="props-mod"><wc-status item="normal" props="modified" revision="10"/></entry>
            <entry path="added.txt"><wc-status item="added" props="none"/></entry>
            <entry path="deleted.txt"><wc-status item="deleted" props="none" revision="10"/></entry>
            <entry path="replaced.txt"><wc-status item="replaced" props="none" revision="10"/></entry>
            <entry path="conflict.txt"><wc-status item="conflicted" props="none" revision="10"/></entry>
            <entry path="tree-conflict"><wc-status item="normal" props="none" tree-conflicted="true" revision="10"/></entry>
            <entry path="missing.txt"><wc-status item="missing" props="none" revision="10"/></entry>
            <entry path="obstructed.txt"><wc-status item="obstructed" props="none" revision="10"/></entry>
            <entry path="中文 空格/file.txt"><wc-status item="unversioned" props="none"/></entry>
            <entry path="build/out.o"><wc-status item="ignored" props="none"/></entry>
            <entry path="vendor/lib"><wc-status item="external" props="none"/></entry>
            <entry path="locked.bin"><wc-status item="normal" props="none" revision="10"><lock><owner>me</owner><token>t2</token></lock></wc-status></entry>
            <against revision="15"/>
          </target>
          <changelist name="feature-cl">
            <entry path="cl-item.swift"><wc-status item="modified" props="none" revision="10"/></entry>
          </changelist>
        </status>
        """
        let res = try SvnXmlParsers.parseStatusXml(Data(xml.utf8), repoPath: "/tmp/wc")
        XCTAssertEqual(res.againstRevision, "15")

        let byPath = Dictionary(uniqueKeysWithValues: res.items.map { ($0.item.relativePath, $0) })
        XCTAssertEqual(byPath["mod.swift"]?.item.status, .modified)
        XCTAssertEqual(byPath["mod.swift"]?.remoteItemStatus, "modified")
        XCTAssertEqual(byPath["mod.swift"]?.remoteLock?.owner, "carol")
        XCTAssertEqual(byPath["props-mod"]?.item.status, .modified)
        XCTAssertEqual(byPath["added.txt"]?.item.status, .added)
        XCTAssertEqual(byPath["deleted.txt"]?.item.status, .deleted)
        XCTAssertEqual(byPath["replaced.txt"]?.item.status, .replaced)
        XCTAssertEqual(byPath["conflict.txt"]?.item.status, .unmerged)
        XCTAssertEqual(byPath["tree-conflict"]?.item.status, .unmerged)
        XCTAssertEqual(byPath["missing.txt"]?.item.status, .missing)
        XCTAssertEqual(byPath["obstructed.txt"]?.item.status, .obstructed)
        XCTAssertEqual(byPath["中文 空格/file.txt"]?.item.status, .untracked)
        XCTAssertEqual(byPath["build/out.o"]?.item.status, .ignored)
        XCTAssertEqual(byPath["vendor/lib"]?.item.status, .external)
        XCTAssertEqual(byPath["locked.bin"]?.item.status, .locked)
        XCTAssertEqual(byPath["cl-item.swift"]?.changelist, "feature-cl")
    }

    func testParseLogListBlamePropertiesAndDiffSummarizeXml() throws {
        let logXml = """
        <log>
          <logentry revision="42">
            <author>alice</author>
            <date>2026-05-02T12:00:00.000000Z</date>
            <paths>
              <path action="A" copyfrom-path="/trunk/old.swift" copyfrom-rev="40">/branches/v2/new.swift</path>
              <path action="M">/trunk/README.md</path>
            </paths>
            <msg>Implement SVN
        Details line 2</msg>
          </logentry>
        </log>
        """
        let commits = try SvnXmlParsers.parseLogXml(Data(logXml.utf8))
        XCTAssertEqual(commits.count, 1)
        XCTAssertEqual(commits[0].hash, "42")
        XCTAssertEqual(commits[0].shortHash, "r42")
        XCTAssertEqual(commits[0].subject, "Implement SVN")
        XCTAssertEqual(commits[0].body, "Details line 2")
        XCTAssertEqual(commits[0].changedPaths.count, 2)
        XCTAssertEqual(commits[0].changedPaths[0].copyFromPath, "/trunk/old.swift")

        let listXml = """
        <lists><list path="https://svn.example.com/repo/trunk">
          <entry kind="dir"><name>Sources</name><commit revision="11"><author>a</author></commit></entry>
          <entry kind="file"><name>README.md</name><size>256</size><commit revision="12"><author>b</author></commit></entry>
        </list></lists>
        """
        let list = try SvnXmlParsers.parseListXml(Data(listXml.utf8), baseRelativePath: "trunk")
        XCTAssertEqual(list.count, 2)
        XCTAssertEqual(list[0].kind, .tree)
        XCTAssertEqual(list[0].path, "trunk/Sources")
        XCTAssertEqual(list[1].kind, .blob)
        XCTAssertEqual(list[1].size, 256)
        XCTAssertEqual(list[1].objectHash, "r12")

        let blameXml = """
        <blame><target path="a.swift">
          <entry line-number="1"><commit revision="5"><author>alice</author><date>2026-05-01T00:00:00.000000Z</date></commit></entry>
          <entry line-number="2"><commit revision="7"><author>bob</author></commit></entry>
        </target></blame>
        """
        let blame = try SvnXmlParsers.parseBlameXml(Data(blameXml.utf8), contentLines: ["line 1", "line 2"])
        XCTAssertEqual(blame.count, 2)
        XCTAssertEqual(blame[0].shortHash, "r5")
        XCTAssertEqual(blame[1].content, "line 2")

        let b64 = Data("*.tmp\n*.log\n".utf8).base64EncodedString()
        let propsXml = """
        <properties><target path=".">
          <property name="svn:eol-style">native</property>
          <property name="svn:ignore" encoding="base64">\(b64)</property>
        </target></properties>
        """
        let props = try SvnXmlParsers.parsePropertiesXml(Data(propsXml.utf8))
        XCTAssertEqual(props.count, 2)
        XCTAssertEqual(props[0].value, "native")
        XCTAssertEqual(props[1].value, "*.tmp\n*.log\n")

        let diffXml = """
        <diff><paths>
          <path item="added" props="none" kind="file">https://svn.example.com/repo/trunk/new.txt</path>
          <path item="deleted" props="none" kind="file">https://svn.example.com/repo/trunk/old.txt</path>
        </paths></diff>
        """
        let diffs = try SvnXmlParsers.parseDiffSummarizeXml(Data(diffXml.utf8), baseURL: "https://svn.example.com/repo/trunk")
        XCTAssertEqual(diffs.map(\.action), ["A", "D"])
        XCTAssertEqual(diffs.map(\.path), ["new.txt", "old.txt"])
    }

    func testAuthRedactionAndErrorClassifier() {
        let cmd = "svn commit -m hi --username alice --password super_secret --non-interactive"
        let redacted = SvnAuthOverrides.redactPassword(in: cmd)
        XCTAssertFalse(redacted.contains("super_secret"))
        XCTAssertTrue(redacted.contains("--password ******"))

        let authErr = "svn: E170001: Authentication failed for '<https://svn.example.com:443> Repo'"
        if case .authenticationRequired(let realm, _) = SvnErrorClassifier.classify(stderr: authErr) {
            XCTAssertEqual(realm, "https://svn.example.com:443")
        } else {
            XCTFail("Expected authenticationRequired")
        }

        let sslErr = "svn: E230001: Unable to connect: Server certificate verification failed for https://192.168.1.10/svn: issuer is not trusted"
        if case .sslCertificateUntrusted(_, let host) = SvnErrorClassifier.classify(stderr: sslErr) {
            XCTAssertEqual(host, "192.168.1.10")
        } else {
            XCTFail("Expected sslCertificateUntrusted")
        }

        XCTAssertEqual(
            SvnErrorClassifier.classify(stderr: "svn: E155004: Working copy locked; run 'svn cleanup'"),
            .workingCopyLocked(detail: "svn: E155004: Working copy locked; run 'svn cleanup'")
        )
        XCTAssertEqual(
            SvnErrorClassifier.classify(stderr: "svn: E155036: The working copy is too old; please run 'svn upgrade'"),
            .workingCopyUpgradeRequired(detail: "svn: E155036: The working copy is too old; please run 'svn upgrade'")
        )
        if case .transientLocalNetwork = SvnErrorClassifier.classify(stderr: "svn: E170013: Unable to connect\nsvn: E000050: Can't assign requested address") {
        } else {
            XCTFail("Expected transientLocalNetwork")
        }
    }

    func testSvnUrlHelperAndExternalResolution() {
        XCTAssertTrue(SvnURLHelper.isRemoteURL("https://svn.example.com/repo/trunk"))
        XCTAssertTrue(SvnURLHelper.isRemoteURL("^/branches/feat"))
        XCTAssertFalse(SvnURLHelper.isRemoteURL("/Users/dev/project"))

        XCTAssertEqual(SvnURLHelper.trimTrailingSlash("https://svn.example.com/repo/"), "https://svn.example.com/repo")
        XCTAssertEqual(SvnURLHelper.trimTrailingSlash("file:///"), "file:///")

        let appended = SvnURLHelper.appendPathSegment("Special Folder", to: "https://svn.example.com/repo/trunk")
        XCTAssertEqual(appended, "https://svn.example.com/repo/trunk/Special%20Folder")

        let appendedHash = SvnURLHelper.appendPathSegment("a#1%2.txt", to: "https://svn.example.com/repo/trunk")
        XCTAssertEqual(appendedHash, "https://svn.example.com/repo/trunk/a%231%252.txt")

        let rel = SvnURLHelper.relativePath(
            of: "https://svn.example.com/repo/trunk/Special%20Folder/hello%20%E4%B8%96%E7%95%8C.txt",
            under: "https://svn.example.com/repo/trunk"
        )
        XCTAssertEqual(rel, "Special Folder/hello 世界.txt")

        XCTAssertEqual(SvnURLHelper.parentURL(of: "https://svn.example.com/repo/trunk/a"), "https://svn.example.com/repo/trunk")
        XCTAssertEqual(SvnURLHelper.parentURL(of: "file:///tmp/repo"), "file:///tmp")

        let folderURL = "https://svn.example.com/svn/projA/trunk/sub"
        let rootURL = "https://svn.example.com/svn/projA"
        XCTAssertEqual(SvnURLHelper.resolveExternalURL("^/libs/core", folderURL: folderURL, repoRootURL: rootURL), "https://svn.example.com/svn/projA/libs/core")
        XCTAssertEqual(SvnURLHelper.resolveExternalURL("^/../projB/trunk", folderURL: folderURL, repoRootURL: rootURL), "https://svn.example.com/svn/projB/trunk")
        XCTAssertEqual(SvnURLHelper.resolveExternalURL("/svn/shared", folderURL: folderURL, repoRootURL: rootURL), "https://svn.example.com/svn/shared")
        XCTAssertEqual(SvnURLHelper.resolveExternalURL("//mirror.example.com/lib", folderURL: folderURL, repoRootURL: rootURL), "https://mirror.example.com/lib")
        XCTAssertEqual(SvnURLHelper.resolveExternalURL("../sibling", folderURL: folderURL, repoRootURL: rootURL), "https://svn.example.com/svn/projA/trunk/sibling")
    }

    func testSvnExternalsParserAndSerializer() {
        let raw = """
        # Team dependencies
        -r 42 ^/libs/core@45 core
        https://svn.example.com/shared/lib "vendor/my lib"
        legacy/mod -r 10 https://svn.example.com/mod
        """
        let parsed = SvnExternalsParser.parse(raw)
        XCTAssertEqual(parsed.preservedComments, ["# Team dependencies"])
        XCTAssertEqual(parsed.entries.count, 3)

        XCTAssertEqual(parsed.entries[0].operativeRevision, "42")
        XCTAssertEqual(parsed.entries[0].url, "^/libs/core")
        XCTAssertEqual(parsed.entries[0].pegRevision, "45")
        XCTAssertEqual(parsed.entries[0].localPath, "core")

        XCTAssertEqual(parsed.entries[1].url, "https://svn.example.com/shared/lib")
        XCTAssertEqual(parsed.entries[1].localPath, "vendor/my lib")

        XCTAssertEqual(parsed.entries[2].localPath, "legacy/mod")
        XCTAssertEqual(parsed.entries[2].operativeRevision, "10")
        XCTAssertEqual(parsed.entries[2].url, "https://svn.example.com/mod")

        let serialized = SvnExternalsParser.serialize(parsed.entries, preservedComments: parsed.preservedComments)
        let roundTrip = SvnExternalsParser.parse(serialized)
        XCTAssertEqual(roundTrip.entries.map(\.localPath), parsed.entries.map(\.localPath))
        XCTAssertEqual(roundTrip.entries.map(\.url), parsed.entries.map(\.url))
        XCTAssertEqual(roundTrip.entries.map(\.operativeRevision), parsed.entries.map(\.operativeRevision))
        XCTAssertEqual(roundTrip.entries.map(\.pegRevision), parsed.entries.map(\.pegRevision))
    }

    func testSvnMergeinfoHelperAndNormalization() {
        let before = "/branches/feat:8*,10-12"
        let after = "/branches/feat:8*,10-12,13,15*"
        let normalized = SvnMergeinfoHelper.normalizeRootMergeinfo(
            before: before,
            after: after,
            sourceRelativePath: "/branches/feat"
        )
        // 8* must stay non-inheritable; 15* (newly added) must become inheritable; 10-12 + 13 coalesce to 10-13.
        XCTAssertEqual(normalized, "/branches/feat:8*,10-13,15")
    }

    func testParsePropertiesByPathAndDetailedDiffSummarizeXml() throws {
        let propXml = """
        <properties>
          <target path=".">
            <property name="svn:mergeinfo">/branches/a:5</property>
          </target>
          <target path="Config/app.json">
            <property name="svn:eol-style">LF</property>
          </target>
        </properties>
        """
        let propMap = try SvnXmlParsers.parsePropertiesByPathXml(Data(propXml.utf8))
        XCTAssertEqual(propMap["."]?.first?.value, "/branches/a:5")
        XCTAssertEqual(propMap["Config/app.json"]?.first?.value, "LF")

        let diffXml = """
        <diff><paths>
          <path item="modified" props="modified" kind="dir">https://svn.example.com/repo/trunk/Config</path>
          <path item="added" props="none" kind="file">https://svn.example.com/repo/trunk/Special%20Folder/icon%402x.png</path>
        </paths></diff>
        """
        let detailed = try SvnXmlParsers.parseDiffSummarizeDetailedXml(Data(diffXml.utf8), baseURL: "https://svn.example.com/repo/trunk")
        XCTAssertEqual(detailed.count, 2)
        XCTAssertEqual(detailed[0].kind, "dir")
        XCTAssertTrue(detailed[0].propsModified)
        XCTAssertEqual(detailed[0].path, "Config")
        XCTAssertEqual(detailed[1].action, "A")
        XCTAssertEqual(detailed[1].path, "Special Folder/icon@2x.png")
    }

    func testSvnBrowserTreeNodeAndExternals() {
        // 1. canonicalKey normalizes percent-encoding and trailing slashes
        XCTAssertEqual(
            SvnURLHelper.canonicalKey("https://svn.example.com/repo/Special%20Folder/"),
            "https://svn.example.com/repo/Special Folder"
        )
        XCTAssertEqual(
            SvnURLHelper.canonicalKey("https://svn.example.com/repo/%E5%AE%A2%E6%88%B7%E7%AB%AF/"),
            SvnURLHelper.canonicalKey("https://svn.example.com/repo/客户端")
        )

        // 2. SvnExternalEntry.cleanedLocalPath and effectivePinnedRevision
        let bothRevs = SvnExternalEntry(localPath: "./vendor/core/", url: "^/libs/core", operativeRevision: "42", pegRevision: "45")
        XCTAssertEqual(bothRevs.cleanedLocalPath, "vendor/core")
        XCTAssertEqual(bothRevs.effectivePinnedRevision, "42")

        let pegOnly = SvnExternalEntry(localPath: " /Frameworks/ ", url: "^/art/Frameworks", operativeRevision: " ", pegRevision: "99")
        XCTAssertEqual(pegOnly.cleanedLocalPath, "Frameworks")
        XCTAssertEqual(pegOnly.effectivePinnedRevision, "99")

        let unpinned = SvnExternalEntry(localPath: "PrestreamingAssets", url: "^/PrestreamingAssets", operativeRevision: "", pegRevision: "")
        XCTAssertEqual(unpinned.cleanedLocalPath, "PrestreamingAssets")
        XCTAssertNil(unpinned.effectivePinnedRevision)

        // 3. canonicalNode matches step-by-step childFolder IDs (including non-ASCII)
        let repoRoot = "https://svn.example.com/pm"
        let rootNode = SvnBrowserTreeNode.root(url: repoRoot, repoRootURL: repoRoot)
        let stepByStep = rootNode
            .childFolder(named: "pm-arts-online")
            .childFolder(named: "doc")
            .childFolder(named: "客户端文档")
        let canonical = SvnBrowserTreeNode.canonicalNode(
            forURL: "https://svn.example.com/pm/pm-arts-online/doc/%E5%AE%A2%E6%88%B7%E7%AB%AF%E6%96%87%E6%A1%A3/",
            underRoot: repoRoot
        )
        XCTAssertEqual(canonical.id, stepByStep.id)
        XCTAssertEqual(canonical.breadcrumbs.map(\.name), ["pm", "pm-arts-online", "doc", "客户端文档"])

        // 4. childExternal produces distinct tree IDs across mount points and cyclic targets
        let assetsA = rootNode.childFolder(named: "branchA").childFolder(named: "Assets")
        let assetsB = rootNode.childFolder(named: "branchB").childFolder(named: "Assets")
        let sharedExtEntry = SvnExternalEntry(localPath: "Frameworks", url: "^/libs/Frameworks", operativeRevision: "42")
        let sharedResolved = "https://svn.example.com/pm/libs/Frameworks"

        let extUnderA = assetsA.childExternal(entry: sharedExtEntry, resolvedURL: sharedResolved)
        let extUnderB = assetsB.childExternal(entry: sharedExtEntry, resolvedURL: sharedResolved)
        XCTAssertNotEqual(extUnderA.id, extUnderB.id)
        XCTAssertTrue(extUnderA.isExternal)

        let cyclicEntry = SvnExternalEntry(localPath: "SelfRef", url: "^/branchA")
        let cyclicNode = assetsA.childExternal(entry: cyclicEntry, resolvedURL: "https://svn.example.com/pm/branchA")
        XCTAssertNotEqual(cyclicNode.id, rootNode.childFolder(named: "branchA").id)

        // 5. Same-repo external inherits repoRootURL; cross-repo external clears repoRootURL to nil
        XCTAssertEqual(extUnderA.repoRootURL, repoRoot)
        let crossRepoEntry = SvnExternalEntry(localPath: "OtherLib", url: "https://other.example.com/svn/other/trunk/Lib")
        let crossRepoNode = assetsA.childExternal(entry: crossRepoEntry, resolvedURL: "https://other.example.com/svn/other/trunk/Lib")
        XCTAssertNil(crossRepoNode.repoRootURL)

        // 6. Subfolder inside external inherits pinnedRevision, preserves breadcrumbs, and parentNode walks back to mounting folder
        let nestedInExt = extUnderA.childFolder(named: "SubModule")
        XCTAssertFalse(nestedInExt.isExternal)
        XCTAssertEqual(nestedInExt.pinnedRevision, "42")
        XCTAssertEqual(nestedInExt.remoteURL, "https://svn.example.com/pm/libs/Frameworks/SubModule")
        XCTAssertEqual(nestedInExt.cacheKey(defaultRevision: "HEAD"), "https://svn.example.com/pm/libs/Frameworks/SubModule@@42")
        XCTAssertEqual(nestedInExt.breadcrumbs.map(\.name), ["pm", "branchA", "Assets", "Frameworks", "SubModule"])
        XCTAssertEqual(nestedInExt.breadcrumbs.map(\.isExternal), [false, false, false, true, false])
        XCTAssertEqual(nestedInExt.parentNode, extUnderA)
        XCTAssertEqual(nestedInExt.parentNode?.parentNode, assetsA)
    }
}
