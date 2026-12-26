#!/usr/bin/env node

/**
 * Build, generate manifest, and atomically upload RepoShell macOS desktop artifacts
 * (signed .app.tar.gz + .sig + .dmg + latest.json) to the self-hosted Debian server via SSH.
 *
 * Usage:
 *   node scripts/publish-desktop.js build [desktop-build flags]
 *   node scripts/publish-desktop.js manifest
 *   node scripts/publish-desktop.js upload
 *   node scripts/publish-desktop.js all [desktop-build flags]
 */

const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFileSync, execSync, spawnSync } = require('child_process');

const PROJECT_ROOT = path.join(__dirname, '..');
const UPDATER_CONFIG_PATH = path.join(__dirname, 'updater.config.json');
const APP_INFO_PLIST_PATH = path.join(PROJECT_ROOT, 'Targets', 'RepoShellApp', 'Info.plist');
const UPDATER_BUILD_INFO_PATH = path.join(PROJECT_ROOT, 'build', 'updater-build-info.json');
const DEFAULT_BUNDLE_DIR = path.join(PROJECT_ROOT, 'build', 'updater-bundle');

function normalizeUrlPath(...parts) {
    return parts
        .map((part, index) => {
            const value = String(part);
            if (index === 0) return value.replace(/\/+$/, '');
            return value.replace(/^\/+|\/+$/g, '');
        })
        .filter(Boolean)
        .join('/');
}

function shellQuote(value) {
    return `'${String(value).replace(/'/g, `'\\''`)}'`;
}

function remoteLoginShellCommand(command) {
    return `bash -lc ${shellQuote(command)}`;
}

function ensureDir(dir) {
    if (!fs.existsSync(dir)) {
        fs.mkdirSync(dir, { recursive: true });
    }
}

function readPlistKey(plistPath, key) {
    return execFileSync('/usr/libexec/PlistBuddy', ['-c', `Print :${key}`, plistPath], {
        encoding: 'utf8',
    }).trim();
}

function readUpdaterConfig() {
    if (!fs.existsSync(UPDATER_CONFIG_PATH)) {
        throw new Error(`Missing updater config: ${UPDATER_CONFIG_PATH}`);
    }
    const config = JSON.parse(fs.readFileSync(UPDATER_CONFIG_PATH, 'utf8'));
    const appSlug = config.appSlug;
    const downloadBaseUrl = process.env.DESKTOP_UPDATER_BASE_URL || config.downloadBaseUrl;
    const remoteUploadDir = process.env.DESKTOP_UPDATER_REMOTE_DIR || config.remoteUploadDir;

    if (!appSlug) throw new Error(`Missing appSlug in ${UPDATER_CONFIG_PATH}`);
    if (!downloadBaseUrl) throw new Error(`Missing downloadBaseUrl in ${UPDATER_CONFIG_PATH}`);
    if (!remoteUploadDir) throw new Error(`Missing remoteUploadDir in ${UPDATER_CONFIG_PATH}`);

    return {
        appSlug,
        downloadBaseUrl,
        remoteUploadDir,
        ssh: {
            lanSubnetPrefix: config.ssh?.lanSubnetPrefix || '192.168.50.',
            lanAlias: config.ssh?.lanAlias || 'toolkit',
            remoteAlias: config.ssh?.remoteAlias || 'toolkit_remote',
        },
        macos: {
            universal: config.macos?.universal !== false,
        },
    };
}

function readUpdaterBuildInfo() {
    if (!fs.existsSync(UPDATER_BUILD_INFO_PATH)) {
        throw new Error(
            `Missing ${UPDATER_BUILD_INFO_PATH}. Run "node scripts/desktop-build.js" first so pub_date matches the built binary.`
        );
    }
    return JSON.parse(fs.readFileSync(UPDATER_BUILD_INFO_PATH, 'utf8'));
}

function resolveBundleDir(buildInfo) {
    if (buildInfo.bundle_dir && fs.existsSync(buildInfo.bundle_dir)) {
        return buildInfo.bundle_dir;
    }
    return DEFAULT_BUNDLE_DIR;
}

function getUpdaterPublishDir(bundleDir) {
    return path.join(bundleDir, 'updater', 'darwin');
}

function getPlatformKeysForArch(arch) {
    if (arch === 'universal') {
        return ['darwin-aarch64', 'darwin-x86_64'];
    }
    if (arch === 'aarch64' || arch === 'arm64') {
        return ['darwin-aarch64'];
    }
    if (arch === 'x86_64') {
        return ['darwin-x86_64'];
    }
    return [os.arch() === 'arm64' ? 'darwin-aarch64' : 'darwin-x86_64'];
}

function copyFileAs(src, destDir, fileName) {
    const destPath = path.join(destDir, fileName);
    if (path.resolve(src) === path.resolve(destPath)) {
        return;
    }
    const exists = fs.existsSync(destPath);
    console.log(`  Copying: ${path.basename(src)} -> ${fileName}${exists ? ' (overwriting)' : ''}`);
    fs.copyFileSync(src, destPath);
}

function removeStalePublishedArtifacts(publishDir, keepNames) {
    if (!fs.existsSync(publishDir)) {
        return;
    }
    const keepSet = new Set(keepNames.map((name) => path.resolve(path.join(publishDir, name))));
    const removableExtensions = new Set(['.dmg', '.sig', '.gz', '.zip']);

    for (const item of fs.readdirSync(publishDir, { withFileTypes: true })) {
        if (!item.isFile()) continue;
        const fullPath = path.join(publishDir, item.name);
        if (keepSet.has(path.resolve(fullPath))) continue;
        if (!removableExtensions.has(path.extname(item.name).toLowerCase())) continue;
        fs.unlinkSync(fullPath);
        console.log(`  Removed stale file: ${item.name}`);
    }
}

function runBuild(extraArgs) {
    const result = spawnSync(process.execPath, [path.join(__dirname, 'desktop-build.js'), ...extraArgs], {
        cwd: PROJECT_ROOT,
        stdio: 'inherit',
    });
    if (result.error) {
        throw new Error(`Failed to execute desktop-build.js: ${result.error.message}`);
    }
    if (result.status !== 0) {
        process.exit(result.status || 1);
    }
}

function generateManifest() {
    console.log('\nGenerating RepoShell desktop updater manifest...\n');

    const updaterConfig = readUpdaterConfig();
    const buildInfo = readUpdaterBuildInfo();
    const version = buildInfo.version || readPlistKey(APP_INFO_PLIST_PATH, 'CFBundleShortVersionString');
    if (!version) {
        throw new Error('Could not determine RepoShell version.');
    }

    const bundleDir = resolveBundleDir(buildInfo);
    const arch = buildInfo.target || 'universal';
    const artifactPath = buildInfo.artifact_path;
    const sigPath = buildInfo.sig_path;
    const dmgPath = buildInfo.dmg_path;

    if (!artifactPath || !fs.existsSync(artifactPath)) {
        throw new Error(`Missing updater archive at ${artifactPath}. Run desktop-build.js first.`);
    }
    if (!sigPath || !fs.existsSync(sigPath)) {
        throw new Error(`Missing updater signature at ${sigPath}. Run desktop-build.js first.`);
    }
    if (!dmgPath || !fs.existsSync(dmgPath)) {
        throw new Error(`Missing DMG installer at ${dmgPath}. Run desktop-build.js first.`);
    }

    const notes = process.env.DESKTOP_UPDATER_NOTES || `RepoShell ${version}`;
    const pubDate = process.env.DESKTOP_UPDATER_PUB_DATE || buildInfo.pub_date;
    if (!pubDate) {
        throw new Error('Missing pub_date in build/updater-build-info.json.');
    }

    const publishDir = getUpdaterPublishDir(bundleDir);
    ensureDir(publishDir);

    const artifactName = `${updaterConfig.appSlug}_darwin_${arch}.app.tar.gz`;
    const sigName = `${artifactName}.sig`;
    const dmgName = `${updaterConfig.appSlug}_darwin_${arch}.dmg`;
    const keepNames = ['latest.json', artifactName, sigName, dmgName];

    removeStalePublishedArtifacts(publishDir, keepNames);

    copyFileAs(artifactPath, publishDir, artifactName);
    copyFileAs(sigPath, publishDir, sigName);
    copyFileAs(dmgPath, publishDir, dmgName);

    const signature = fs.readFileSync(path.join(publishDir, sigName), 'utf8').trim();
    const artifactUrl = normalizeUrlPath(updaterConfig.downloadBaseUrl, 'darwin', artifactName);
    const dmgUrl = normalizeUrlPath(updaterConfig.downloadBaseUrl, 'darwin', dmgName);

    const platforms = {};
    for (const platformKey of getPlatformKeysForArch(arch)) {
        platforms[platformKey] = {
            signature,
            url: artifactUrl,
        };
    }

    const manifest = {
        version,
        notes,
        pub_date: pubDate,
        dmg_url: dmgUrl,
        platforms,
    };

    const manifestPath = path.join(publishDir, 'latest.json');
    fs.writeFileSync(manifestPath, `${JSON.stringify(manifest, null, 2)}\n`, 'utf8');

    console.log(`\n  Bundle dir: ${bundleDir}`);
    console.log(`  Wrote: ${manifestPath}`);
    console.log(`  pub_date: ${pubDate}`);
    console.log(`  Artifact URL: ${artifactUrl}`);
    console.log(`  DMG URL: ${dmgUrl}`);
    console.log('  Platforms:');
    Object.keys(platforms)
        .sort()
        .forEach((key) => console.log(`   - ${key}`));
    console.log('\nUpdater manifest generated successfully.');
}

function getLocalIPv4() {
    if (os.platform() !== 'darwin') {
        return null;
    }
    for (const iface of ['en0', 'en1']) {
        try {
            const ip = execSync(`ipconfig getifaddr ${iface}`, {
                encoding: 'utf8',
                stdio: ['ignore', 'pipe', 'ignore'],
            }).trim();
            if (ip) return ip;
        } catch (err) {
            // Try next interface.
        }
    }
    return null;
}

function selectSshAlias(sshConfig) {
    if (process.env.DESKTOP_UPDATER_SSH_ALIAS) {
        return { localIp: null, alias: process.env.DESKTOP_UPDATER_SSH_ALIAS, source: 'env' };
    }
    const localIp = getLocalIPv4();
    const isLan = Boolean(localIp && localIp.startsWith(sshConfig.lanSubnetPrefix));
    return {
        localIp,
        alias: isLan ? sshConfig.lanAlias : sshConfig.remoteAlias,
        source: isLan ? `lan(${sshConfig.lanSubnetPrefix}*)` : 'remote-default',
    };
}

function listFilesForUpload(localDir) {
    if (!fs.existsSync(localDir)) {
        return { artifactFiles: [], manifestPath: null, installerFile: null };
    }
    const manifestPath = path.join(localDir, 'latest.json');
    if (!fs.existsSync(manifestPath)) {
        return { artifactFiles: [], manifestPath: null, installerFile: null };
    }

    const artifactFiles = fs
        .readdirSync(localDir, { withFileTypes: true })
        .filter((entry) => entry.isFile() && entry.name !== 'latest.json' && !entry.name.startsWith('.'))
        .map((entry) => entry.name)
        .sort();

    const installerFile = artifactFiles.find((name) => /\.dmg$/i.test(name)) || null;
    return { artifactFiles, manifestPath, installerFile };
}

function createRemoteInstallerCleanupScript(remoteDir) {
    return `
const fs = require('fs');
const path = require('path');
const remoteDir = ${JSON.stringify(remoteDir)};
const keepVersions = 5;
const installerPattern = /\\.(dmg|exe|msi)$/i;
const versionPattern = /(\\d+\\.\\d+\\.\\d+(?:[-+][0-9A-Za-z.-]+)?)/;

function parseVersion(version) {
  const [main, suffix = ''] = version.split(/[-+]/, 2);
  return {
    raw: version,
    parts: main.split('.').map((part) => Number(part)),
    suffix,
  };
}

function compareVersionsDesc(a, b) {
  const va = parseVersion(a);
  const vb = parseVersion(b);
  for (let index = 0; index < 3; index += 1) {
    const diff = (vb.parts[index] || 0) - (va.parts[index] || 0);
    if (diff !== 0) return diff;
  }
  if (!va.suffix && vb.suffix) return -1;
  if (va.suffix && !vb.suffix) return 1;
  return vb.suffix.localeCompare(va.suffix);
}

const files = fs.existsSync(remoteDir)
  ? fs.readdirSync(remoteDir).filter((file) => installerPattern.test(file))
  : [];
const byVersion = new Map();
for (const file of files) {
  const match = file.match(versionPattern);
  if (!match) continue;
  const version = match[1];
  if (!byVersion.has(version)) byVersion.set(version, []);
  byVersion.get(version).push(file);
}

const versionsToDelete = Array.from(byVersion.keys())
  .sort(compareVersionsDesc)
  .slice(keepVersions);
const deleted = [];
for (const version of versionsToDelete) {
  for (const file of byVersion.get(version)) {
    fs.unlinkSync(path.join(remoteDir, file));
    deleted.push(file);
  }
}

if (deleted.length > 0) {
  console.log('Deleted old versioned installer files:');
  deleted.forEach((file) => console.log(' - ' + file));
}
`;
}

function uploadFiles() {
    console.log('\nUploading desktop updater and DMG installer files...\n');

    const updaterConfig = readUpdaterConfig();
    const buildInfo = readUpdaterBuildInfo();
    const bundleDir = resolveBundleDir(buildInfo);
    const localDir = getUpdaterPublishDir(bundleDir);
    const remoteDir = normalizeUrlPath(updaterConfig.remoteUploadDir, 'darwin');
    const { localIp, alias, source } = selectSshAlias(updaterConfig.ssh);
    const { artifactFiles, manifestPath, installerFile } = listFilesForUpload(localDir);

    if (!manifestPath || artifactFiles.length === 0) {
        throw new Error(`Missing latest.json or artifact files in ${localDir}. Run manifest first.`);
    }

    const tmpPrefix = `.upload-tmp-${process.pid}-${Date.now()}-`;
    let uploadStarted = false;
    let uploadCommitted = false;

    console.log(`  Local IP: ${localIp || 'not detected'}`);
    console.log(`  SSH alias: ${alias} (${source})`);
    console.log(`  Local directory: ${localDir}`);
    console.log(`  Remote directory: ${remoteDir}`);
    console.log(`  Files: ${artifactFiles.join(', ')}, latest.json`);

    try {
        execFileSync('ssh', [alias, remoteLoginShellCommand(`mkdir -p -- ${shellQuote(remoteDir)}`)], {
            stdio: 'inherit',
        });

        uploadStarted = true;

        // Upload staged artifact files first so latest.json never references incomplete uploads.
        for (const file of artifactFiles) {
            console.log(`  Uploading ${file}...`);
            execFileSync('scp', [`./${file}`, `${alias}:${remoteDir}/${tmpPrefix}${file}`], {
                cwd: localDir,
                stdio: 'inherit',
            });
        }

        console.log('  Uploading latest.json...');
        execFileSync('scp', ['./latest.json', `${alias}:${remoteDir}/${tmpPrefix}latest.json`], {
            cwd: localDir,
            stdio: 'inherit',
        });

        // Atomically swap staged artifacts first, and latest.json LAST.
        const moveCommands = [
            'set -euo pipefail',
            `remote_dir=${shellQuote(remoteDir)}`,
            `prefix=${shellQuote(tmpPrefix)}`,
            `cleanup_tmp() { rm -f -- "$remote_dir/$prefix"*; }`,
            'trap cleanup_tmp ERR',
            ...artifactFiles.map((file) => {
                const qFile = shellQuote(file);
                return `mv -f -- "$remote_dir/$prefix"${qFile} "$remote_dir/"${qFile}`;
            }),
            `mv -f -- "$remote_dir/$prefix"latest.json "$remote_dir/"latest.json`,
        ].join('; ');

        execFileSync('ssh', [alias, remoteLoginShellCommand(moveCommands)], {
            stdio: 'inherit',
        });
        uploadCommitted = true;

        if (process.env.DESKTOP_UPDATER_SKIP_CLEANUP !== '1') {
            try {
                const cleanupScriptBase64 = Buffer.from(
                    createRemoteInstallerCleanupScript(remoteDir),
                    'utf8'
                ).toString('base64');
                execFileSync(
                    'ssh',
                    [
                        alias,
                        remoteLoginShellCommand(
                            `if command -v node >/dev/null 2>&1; then node -e "$(printf %s ${shellQuote(cleanupScriptBase64)} | base64 -d)"; fi`
                        ),
                    ],
                    { stdio: 'inherit' }
                );
            } catch (cleanupErr) {
                console.warn(`Warning: Optional remote cleanup failed: ${cleanupErr.message}`);
            }
        }
    } finally {
        if (uploadStarted && !uploadCommitted) {
            try {
                execFileSync(
                    'ssh',
                    [alias, remoteLoginShellCommand(`rm -f -- ${shellQuote(remoteDir)}/${shellQuote(tmpPrefix)}*`)],
                    { stdio: 'ignore' }
                );
            } catch (cleanupErr) {
                // Ignore cleanup failure after upload error.
            }
        }
    }

    console.log('\nUpload completed successfully.');
    console.log(`  Manifest URL: ${normalizeUrlPath(updaterConfig.downloadBaseUrl, 'darwin', 'latest.json')}`);
    if (installerFile) {
        console.log(`  Installer URL: ${normalizeUrlPath(updaterConfig.downloadBaseUrl, 'darwin', installerFile)}`);
    }
}

function printUsage() {
    console.log('Usage:');
    console.log('  sh publish-desktop.sh [desktop-build flags]');
    console.log('  node scripts/publish-desktop.js <build|manifest|upload|all> [desktop-build flags]');
}

function main() {
    const argv = process.argv.slice(2);
    if (argv.includes('-h') || argv.includes('--help')) {
        printUsage();
        process.exit(0);
    }

    const command = (argv[0] || '').toLowerCase();
    const extraArgs = argv.slice(1);

    if (command === 'build') {
        runBuild(extraArgs);
        return;
    }
    if (command === 'manifest') {
        generateManifest();
        return;
    }
    if (command === 'upload') {
        uploadFiles();
        return;
    }
    if (command === 'all' || command === '') {
        runBuild(command === 'all' ? extraArgs : []);
        generateManifest();
        uploadFiles();
        return;
    }

    printUsage();
    process.exit(1);
}

main();
