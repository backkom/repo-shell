---
name: patch-release
description: 为 RepoShell 发布 patch 版本。用户要求递增 patch 版本并提交、打标签、推送到远端时使用。
---

# 发布 RepoShell patch 版本

1. 在 RepoShell 仓库根目录检查 `git status`、当前分支及其 upstream。以用户指定的发布目标为准，默认推送到当前分支跟踪的远端分支。检查暂存区和工作区，保留现有改动，仅将本次版本变更及用户明确要求随版本发布的改动纳入提交。若现有改动与版本文件重叠，先核对差异，避免覆盖。
2. 从 `Targets/RepoShellApp/Info.plist` 的 `CFBundleShortVersionString` 读取当前版本，计算下一个 patch 版本。确认 `refs/tags/v<新版本>` 在本地和目标远端均可用，再运行 `./scripts/bump-version.sh patch`。该脚本同步 App、Finder Sync 扩展及其他版本引用，并重新生成 Xcode 工程。检查生成的差异及新版本是否符合预期，按仓库 `AGENTS.md` 使用 `deploy-local-app` 技能重新构建、替换并启动本地 App，确认运行正常。
3. 审核本次发布的文件，按明确的文件路径提交版本变更，避免混入暂存区中的其他改动，提交信息沿用 `bump version to <新版本>`。在发布提交上创建轻量标签 `v<新版本>`。
4. 将发布提交和本次标签通过同一次原子推送发布。将以下变量设为实际远端名、目标远端分支、发布提交 SHA 和标签名。

   ```bash
   git push --atomic "$remote" "$release_commit:refs/heads/$remote_branch" "refs/tags/$tag:refs/tags/$tag"
   ```

   用 `git ls-remote --refs` 核对远端分支和标签的 SHA。若远端分支已更新到其他 SHA，获取远端分支并检查发布提交是否是其祖先。报告新版本、提交 SHA、标签及推送目标。若推送失败，先核对远端引用和已有的本地提交、标签，再从失败步骤继续，避免再次递增版本。如果远端不支持原子推送，先推送分支，成功后再推送标签。遇到标签冲突时，保留现有标签并报告冲突。
