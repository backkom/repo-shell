---
name: deploy-local-app
description: >-
  Build RepoShell.app, replace the local /Applications/RepoShell.app bundle, restart the app,
  and package a DMG copied to ~/SyncShare/RepoShell/RepoShell.dmg.
  Use whenever the user asks to compile/build and replace or restart the local app
  (for example: "编译替换本地app", "部署到本地", "重新编译并重启 RepoShell").
---

# Deploy Local RepoShell App

Build `RepoShell.app` from the current workspace, replace `/Applications/RepoShell.app`, re-register its Finder Sync extension, package a `.dmg` to `~/SyncShare/RepoShell/RepoShell.dmg`, and relaunch the app.

## Prerequisites

- Working directory: repository root (`/Users/deqiang.li/Documents/repo-shell`).
- If Swift source files were added, removed, or renamed, regenerate the Xcode project first:
  ```bash
  python3 scripts/generate_xcodeproj.py
  ```

## Steps

1. **Build, replace, package DMG, and restart** using [deploy-local.sh](../../../scripts/deploy-local.sh):
   ```bash
   ./scripts/deploy-local.sh --open --dmg ~/SyncShare/RepoShell/RepoShell.dmg
   ```

   Optional flags based on user request:
   - `--config Debug`: build Debug configuration instead of the default `Release`.
   - `--universal`: build a universal binary (`arm64` + `x86_64`).
   - `--dest <dir>`: deploy to a directory other than `/Applications`.
   - `--dmg <path>`: override the DMG output path (default for this skill: `~/SyncShare/RepoShell/RepoShell.dmg`).
   - `--team <id>` / `--identity <name>`: override the default ad-hoc (`-`) signing.
   - `--skip-build`: redeploy the existing build artifact without rebuilding.

2. **What the script performs automatically**:
   - Generates `RepoShell.xcodeproj` if absent.
   - Compiles the `RepoShell` scheme via `xcodebuild`.
   - Stops any running `RepoShell` and `RepoShellFinderSync` processes.
   - Copies the built bundle into `/Applications/RepoShell.app`, strips extended attributes (`xattr -cr`), and verifies signing (`codesign --verify --deep --strict`).
   - Unregisters the `DerivedData` copy and registers `/Applications/RepoShell.app` and `RepoShellFinderSync.appex` with `lsregister` and `pluginkit`.
   - Packages `/Applications/RepoShell.app` (with an `/Applications` symlink) into a `UDZO` `.dmg` via `hdiutil create` and copies it to `~/SyncShare/RepoShell/RepoShell.dmg` (creating parent directories if needed).
   - Launches `/Applications/RepoShell.app` when `--open` is passed.

3. **Verify deployment, DMG, and restart**:
   - Confirm command output ends with `** BUILD SUCCEEDED **`, `Deployed RepoShell ... to /Applications/RepoShell.app`, `Copied DMG to .../SyncShare/RepoShell/RepoShell.dmg`, and `Launching /Applications/RepoShell.app...`.
   - Verify the DMG exists and the restarted process is running:
     ```bash
     ls -lh ~/SyncShare/RepoShell/RepoShell.dmg
     pgrep -fl "/Applications/RepoShell.app/Contents/MacOS/RepoShell"
     ```
