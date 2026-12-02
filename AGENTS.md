# RepoShell Project Rules

## Build & Local App Deployment

- Whenever any code or resource in this repository is modified, you MUST rebuild `RepoShell.app`, replace the local `/Applications/RepoShell.app` bundle, and restart the app before finishing.
- Follow the `deploy-local-app` skill ([.agents/skills/deploy-local-app/SKILL.md](.agents/skills/deploy-local-app/SKILL.md)):
  - If Swift source files were added, removed, or renamed, regenerate the Xcode project first with `python3 scripts/generate_xcodeproj.py`.
  - Run `./scripts/deploy-local.sh --open` from the repository root, and verify the build/deployment succeeded and the process is running.
