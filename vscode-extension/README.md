# RepoShell for VS Code

在 macOS 上，从 VS Code 的资源管理器、文件编辑器或文件标签页打开 RepoShell 的 Git 和 SVN 操作窗口。需要安装包含 VS Code 集成功能的 RepoShell.app，以及 VS Code 1.74 或更新版本。

在 VS Code 扩展视图的菜单中选择 **从 VSIX 安装…**，选择 `reposhell-0.1.3.vsix`。然后在资源管理器、文件编辑器或文件标签页中右键点击本地文件或文件夹，直接选择 **RepoShell 更新…**、**RepoShell 提交…** 或 **RepoShell 显示日志**。RepoShell 根据右键选中路径所属的工作副本自动选择 Git 或 SVN 操作。

| 菜单 | Git | SVN |
| --- | --- | --- |
| 更新（Update） | 打开 Git Pull 窗口 | 确认后更新所选文件或目录 |
| 提交（Commit） | 打开提交窗口并预选匹配所选路径的改动 | 打开提交窗口并预选匹配所选路径的改动 |
| 显示日志（Show Log） | 查看右键点击的文件或目录的历史 | 查看右键点击的文件或目录的历史 |

更新和提交支持在同一个工作副本内多选。右键点击工作副本根目录可以查看整个仓库的日志。本扩展适用于 macOS 本地工作副本。

## 从源码打包

在本目录执行以下命令。

```sh
npx @vscode/vsce package
```
