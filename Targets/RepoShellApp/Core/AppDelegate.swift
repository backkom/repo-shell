import Cocoa
import Combine
import RepoShellShared

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var statusRedDotView: NSView?
    private var configCancellable: AnyCancellable?
    private var updateCancellable: AnyCancellable?
    private var actionObserver: NSObjectProtocol?

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let container = AppContainer.shared
        container.startBackgroundServices()

        applyActivationPolicyAndMenuBar(showInMenuBar: container.repositoryManager.config.preferences.showInMenuBar)

        configCancellable = container.repositoryManager.$config
            .receive(on: DispatchQueue.main)
            .sink { [weak self] cfg in
                self?.applyActivationPolicyAndMenuBar(showInMenuBar: cfg.preferences.showInMenuBar)
                self?.rebuildStatusBarMenu()
                self?.setupMainMenuBar()
            }

        updateCancellable = container.updateController.$availableUpdate
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateStatusItemBadge()
                self?.rebuildStatusBarMenu()
                self?.setupMainMenuBar()
            }

        setupMainMenuBar()
        LocalNetworkAuthorizationHelper.requestPermissionIfNeeded()
        Task {
            await FinderExtensionHelper.repairRegistrationIfNeeded()
            _ = await container.refreshFinderExtensionStatus()
        }

        actionObserver = DistributedNotificationCenter.default().addObserver(
            forName: AppConstants.DistributedNotification.actionTriggered.cfName,
            object: nil,
            queue: .main
        ) { note in
            guard let idStr = note.userInfo?["payloadId"] as? String,
                  let uuid = UUID(uuidString: idStr) else {
                return
            }
            Task { @MainActor in
                AppContainer.shared.windowCoordinator.handleActionPayload(id: uuid)
            }
        }

        let prefs = container.repositoryManager.config.preferences
        if !prefs.hasCompletedSetupWizard {
            container.windowCoordinator.openSetupWizard()
        } else if prefs.showPreferencesOnLaunch {
            container.windowCoordinator.openMainWindow(selectedTab: .repositories)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let obs = actionObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
            actionObserver = nil
        }
        AppContainer.shared.stopBackgroundServices()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            AppContainer.shared.windowCoordinator.openMainWindow(selectedTab: .repositories)
        }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if url.isFileURL {
                Task {
                    _ = try? await AppContainer.shared.repositoryManager.addRepository(at: url.path)
                    AppContainer.shared.windowCoordinator.openMainWindow(selectedTab: .repositories)
                }
            } else {
                AppContainer.shared.windowCoordinator.handleURL(url)
            }
        }
    }

    // MARK: - Menu Bar & Dock Policy

    private func applyActivationPolicyAndMenuBar(showInMenuBar: Bool) {
        let targetPolicy: NSApplication.ActivationPolicy = showInMenuBar ? .accessory : .regular
        if NSApp.activationPolicy() != targetPolicy {
            NSApp.setActivationPolicy(targetPolicy)
        }

        if showInMenuBar && statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            if let button = item.button {
                let img = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: AppConstants.appName)
                img?.isTemplate = true
                button.image = img
                button.toolTip = AppConstants.appName

                let dot = NSView()
                dot.translatesAutoresizingMaskIntoConstraints = false
                dot.wantsLayer = true
                dot.layer?.backgroundColor = NSColor.systemRed.cgColor
                dot.layer?.cornerRadius = 3
                dot.isHidden = true
                button.addSubview(dot)
                NSLayoutConstraint.activate([
                    dot.widthAnchor.constraint(equalToConstant: 6),
                    dot.heightAnchor.constraint(equalToConstant: 6),
                    dot.topAnchor.constraint(equalTo: button.topAnchor, constant: 3),
                    dot.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -3)
                ])
                statusRedDotView = dot
            }
            statusItem = item
            updateStatusItemBadge()
            rebuildStatusBarMenu()
        } else if !showInMenuBar, let existing = statusItem {
            NSStatusBar.system.removeStatusItem(existing)
            statusItem = nil
            statusRedDotView = nil
        }
    }

    private func updateStatusItemBadge() {
        let update = AppContainer.shared.updateController.availableUpdate
        statusRedDotView?.isHidden = (update == nil)
        if let button = statusItem?.button {
            if let update {
                let text = update.isSameVersionRebuild
                    ? String(format: L("Update build for v%@ available", "发现 v%@ 更新构建"), update.latestVersion)
                    : String(format: L("New version v%@ available", "发现新版本 v%@"), update.latestVersion)
                button.toolTip = "\(AppConstants.appName) — \(text)"
            } else {
                button.toolTip = AppConstants.appName
            }
        }
    }

    private func rebuildStatusBarMenu() {
        guard let item = statusItem else { return }
        let menu = NSMenu()
        if let update = AppContainer.shared.updateController.availableUpdate {
            let upgradeTitle = update.isSameVersionRebuild
                ? String(format: L("Update build for v%@…", "发现 v%@ 更新构建（点击覆盖更新）…"), update.latestVersion)
                : String(format: L("Update to v%@…", "发现新版本 v%@（点击升级）…"), update.latestVersion)
            let upgradeItem = NSMenuItem(
                title: upgradeTitle,
                action: #selector(upgradeAppAction),
                keyEquivalent: ""
            )
            upgradeItem.target = self
            upgradeItem.image = MenuActionIconRenderer.redDotBadgeIcon(size: 14)
            menu.addItem(upgradeItem)
            menu.addItem(.separator())
        }
        let showItem = NSMenuItem(title: L("Show RepoShell", "显示 RepoShell"), action: #selector(openMainAction), keyEquivalent: "")
        showItem.target = self
        showItem.image = MenuActionIconRenderer.appBrandMenuIcon(showUpdateDot: AppContainer.shared.updateController.availableUpdate != nil)
        menu.addItem(showItem)
        menu.addItem(.separator())

        let repos = AppContainer.shared.repositoryManager.config.repositories
        if repos.isEmpty {
            let noneItem = NSMenuItem(title: L("No Repositories", "无版本库"), action: nil, keyEquivalent: "")
            noneItem.isEnabled = false
            menu.addItem(noneItem)
        } else {
            for repo in repos {
                let sub = NSMenu(title: repo.name)
                let quickActions: [(MenuAction, String)]
                if repo.vcsType == .svn {
                    quickActions = [
                        (.svnUpdate, L("SVN Update…", "SVN 更新…")),
                        (.svnCommit, L("SVN Commit…", "SVN 提交…")),
                        (.showLog, L("Show Log", "显示日志")),
                        (.checkForModifications, L("Check for Modifications", "检测改动")),
                        (.repoBrowser, L("Repo-browser", "版本库浏览器")),
                        (.svnCleanup, L("Clean up…", "清理 (Clean up)…")),
                        (.svnInfo, L("SVN Info", "SVN 信息"))
                    ]
                } else {
                    quickActions = [
                        (.gitCommit, L("Commit…", "提交…")),
                        (.gitPull, L("Pull…", "拉取…")),
                        (.gitFetch, L("Fetch…", "获取…")),
                        (.gitPush, L("Push…", "推送…")),
                        (.showLog, L("Show Log", "显示日志")),
                        (.checkForModifications, L("Check for Modifications", "检测改动")),
                        (.repoBrowser, L("Repo-browser", "版本库浏览器")),
                        (.browseReferences, L("Browse References", "浏览引用")),
                        (.repoInfo, L("Repo Info", "版本库信息"))
                    ]
                }
                for (act, title) in quickActions {
                    let mi = NSMenuItem(title: title, action: #selector(runRepoStatusAction(_:)), keyEquivalent: "")
                    mi.target = self
                    mi.representedObject = (act, repo.path)
                    mi.image = MenuActionIconRenderer.menuIcon(for: act)
                    sub.addItem(mi)
                }
                let parent = NSMenuItem(title: repo.name, action: nil, keyEquivalent: "")
                parent.image = MenuActionIconRenderer.submenuIcon(
                    symbolName: repo.vcsType == .svn ? "server.rack" : "folder.fill",
                    color: RGBColor(r: 29, g: 124, b: 242)
                )
                parent.submenu = sub
                menu.addItem(parent)
            }
        }

        menu.addItem(.separator())
        let checkUpdateItem = NSMenuItem(title: L("Check for Updates…", "检查更新…"), action: #selector(checkForUpdatesAction), keyEquivalent: "")
        checkUpdateItem.target = self
        menu.addItem(checkUpdateItem)
        let quitItem = NSMenuItem(title: L("Quit RepoShell", "退出 RepoShell"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)
        item.menu = menu
    }

    @objc private func openMainAction() {
        AppContainer.shared.windowCoordinator.openMainWindow(selectedTab: .repositories)
    }

    @objc private func checkForUpdatesAction() {
        Task {
            await AppContainer.shared.updateController.checkForUpdates(userInitiated: true)
        }
    }

    @objc private func upgradeAppAction() {
        AppContainer.shared.updateController.startUpgrade()
    }

    @objc private func showAboutPanel() {
        let credits = NSMutableAttributedString()
        let bodyAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        credits.append(NSAttributedString(string: L("Developer: ", "开发者：") + "\(AppConstants.developerName) (", attributes: bodyAttrs))
        if let mailURL = URL(string: "mailto:\(AppConstants.developerEmail)") {
            credits.append(NSAttributedString(string: AppConstants.developerEmail, attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .link: mailURL
            ]))
        } else {
            credits.append(NSAttributedString(string: AppConstants.developerEmail, attributes: bodyAttrs))
        }
        credits.append(NSAttributedString(string: ")\nGitHub: ", attributes: bodyAttrs))
        credits.append(NSAttributedString(string: AppConstants.githubRepositoryURL.absoluteString, attributes: [
            .font: NSFont.systemFont(ofSize: 11),
            .link: AppConstants.githubRepositoryURL
        ]))

        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: AppConstants.appName,
            .applicationVersion: AppConstants.currentVersion,
            .version: AppConstants.currentBuildNumber,
            .credits: credits,
            NSApplication.AboutPanelOptionKey(rawValue: "Copyright"): AppConstants.copyright
        ])
    }

    @objc private func runRepoStatusAction(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? (MenuAction, String) else { return }
        AppContainer.shared.windowCoordinator.dispatch(action: pair.0, repoPath: pair.1, targetDir: pair.1, selectedPaths: [pair.1])
    }

    // MARK: - Standard Application Menu

    private func setupMainMenuBar() {
        let mainMenu = NSMenu()

        // App Menu
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        let aboutItem = NSMenuItem(title: L("About RepoShell", "关于 RepoShell"), action: #selector(showAboutPanel), keyEquivalent: "")
        aboutItem.target = self
        appMenu.addItem(aboutItem)
        if let update = AppContainer.shared.updateController.availableUpdate {
            let upgradeTitle = update.isSameVersionRebuild
                ? String(format: L("Update build for v%@…", "发现 v%@ 更新构建（点击覆盖更新）…"), update.latestVersion)
                : String(format: L("Update to v%@…", "发现新版本 v%@（点击升级）…"), update.latestVersion)
            let upgradeItem = NSMenuItem(
                title: upgradeTitle,
                action: #selector(upgradeAppAction),
                keyEquivalent: ""
            )
            upgradeItem.target = self
            upgradeItem.image = MenuActionIconRenderer.redDotBadgeIcon(size: 14)
            appMenu.addItem(upgradeItem)
        } else {
            let checkItem = NSMenuItem(title: L("Check for Updates…", "检查更新…"), action: #selector(checkForUpdatesAction), keyEquivalent: "")
            checkItem.target = self
            appMenu.addItem(checkItem)
        }
        appMenu.addItem(.separator())
        let prefItem = NSMenuItem(title: L("Settings…", "偏好设置…"), action: #selector(openMainAction), keyEquivalent: ",")
        prefItem.target = self
        appMenu.addItem(prefItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("Hide RepoShell", "隐藏 RepoShell"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = NSMenuItem(title: L("Hide Others", "隐藏其他"), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(withTitle: L("Show All", "显示全部"), action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("Quit RepoShell", "退出 RepoShell"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu

        // File Menu
        let fileMenuItem = NSMenuItem()
        mainMenu.addItem(fileMenuItem)
        let fileMenu = NSMenu(title: L("File", "文件"))
        let cloneItem = NSMenuItem(title: L("Git Clone…", "Git 克隆…"), action: #selector(menuCloneAction), keyEquivalent: "n")
        cloneItem.target = self
        fileMenu.addItem(cloneItem)
        let initItem = NSMenuItem(title: L("Create Git Repository…", "创建 Git 版本库…"), action: #selector(menuInitAction), keyEquivalent: "")
        initItem.target = self
        fileMenu.addItem(initItem)
        fileMenu.addItem(.separator())
        let svnBrowserItem = NSMenuItem(title: L("SVN Repo-browser…", "SVN 版本库浏览器…"), action: #selector(menuSvnRepoBrowserAction), keyEquivalent: "")
        svnBrowserItem.target = self
        fileMenu.addItem(svnBrowserItem)
        let svnCheckoutItem = NSMenuItem(title: L("SVN Checkout…", "SVN 签出…"), action: #selector(menuSvnCheckoutAction), keyEquivalent: "")
        svnCheckoutItem.target = self
        fileMenu.addItem(svnCheckoutItem)
        let svnCreateItem = NSMenuItem(title: L("Create SVN Repository…", "创建 SVN 版本库…"), action: #selector(menuSvnCreateAction), keyEquivalent: "")
        svnCreateItem.target = self
        fileMenu.addItem(svnCreateItem)
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: L("Close Window", "关闭窗口"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileMenuItem.submenu = fileMenu

        // Edit Menu (essential for Copy/Paste/Undo in text fields)
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: L("Edit", "编辑"))
        editMenu.addItem(withTitle: L("Undo", "撤销"), action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: L("Redo", "重做"), action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: L("Cut", "剪切"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: L("Copy", "拷贝"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: L("Paste", "粘贴"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: L("Select All", "全选"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

        // Window Menu
        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: L("Window", "窗口"))
        windowMenu.addItem(withTitle: L("Minimize", "最小化"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: L("Zoom", "缩放"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        let showMainItem = NSMenuItem(title: L("RepoShell Main Window", "RepoShell 主窗口"), action: #selector(openMainAction), keyEquivalent: "0")
        showMainItem.target = self
        windowMenu.addItem(showMainItem)
        windowMenuItem.submenu = windowMenu

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }

    @objc private func menuCloneAction() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        AppContainer.shared.windowCoordinator.dispatch(action: .gitClone, repoPath: nil, targetDir: home, selectedPaths: [])
    }

    @objc private func menuInitAction() {
        if let folder = AlertHelper.pickFolder(title: L("Choose folder to initialize Git repository", "选择要初始化 Git 版本库的文件夹")) {
            AppContainer.shared.windowCoordinator.dispatch(action: .gitInit, repoPath: nil, targetDir: folder.path, selectedPaths: [folder.path])
        }
    }

    @objc private func menuSvnRepoBrowserAction() {
        AppContainer.shared.windowCoordinator.openSvnRepoBrowser(repoPath: nil, initialURL: "", forceNewWindow: true)
    }

    @objc private func menuSvnCheckoutAction() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        AppContainer.shared.windowCoordinator.dispatch(action: .svnCheckout, repoPath: nil, targetDir: home, selectedPaths: [])
    }

    @objc private func menuSvnCreateAction() {
        if let folder = AlertHelper.pickFolder(title: L("Choose folder to create SVN repository", "选择要创建 SVN 版本库的文件夹")) {
            AppContainer.shared.windowCoordinator.dispatch(action: .svnCreateRepo, repoPath: nil, targetDir: folder.path, selectedPaths: [folder.path])
        }
    }
}
