#!/usr/bin/env node

/**
 * Build RepoShell.app with a single canonical build timestamp baked into Info.plists,
 * package signed .app.tar.gz + .sig (Ed25519 over SHA-256) and .dmg, and emit
 * build/updater-build-info.json for publish-desktop.js.
 *
 * Options:
 *   --universal            Build arm64 + x86_64 universal binary
 *   --no-universal         Build active architecture only
 *   --config <Release|Debug>
 *   --identity <name>      Code sign identity (defaults to env APPLE_SIGN_IDENTITY or ad-hoc "-")
 *   --team <id>            Apple Development Team ID (defaults to env APPLE_TEAM_ID)
 *   --skip-build           Skip xcodebuild and package the existing build product
 */

const crypto = require('crypto');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFileSync, spawnSync } = require('child_process');

const PROJECT_ROOT = path.join(__dirname, '..');
const UPDATER_CONFIG_PATH = path.join(__dirname, 'updater.config.json');
const PRIVATE_KEY_PATH = path.join(__dirname, 'updater-private.key');
const PRIVATE_KEY_PASSWORD_PATH = path.join(__dirname, 'updater-private.key.password');
const APP_INFO_PLIST_PATH = path.join(PROJECT_ROOT, 'Targets', 'RepoShellApp', 'Info.plist');
const XCODEPROJ_PATH = path.join(PROJECT_ROOT, 'RepoShell.xcodeproj');
const DERIVED_DATA_PATH = path.join(PROJECT_ROOT, 'build', 'DerivedData');
const UPDATER_BUNDLE_DIR = path.join(PROJECT_ROOT, 'build', 'updater-bundle');
const UPDATER_BUILD_INFO_PATH = path.join(PROJECT_ROOT, 'build', 'updater-build-info.json');
const SIGNING_DOMAIN_PREFIX = 'reposhell-ed25519-sha256-v1:';

function readUpdaterConfig() {
    if (!fs.existsSync(UPDATER_CONFIG_PATH)) {
        return {};
    }
    return JSON.parse(fs.readFileSync(UPDATER_CONFIG_PATH, 'utf8'));
}

function parseArgs(argv, updaterConfig) {
    const opts = {
        universal: updaterConfig.macos?.universal !== false,
        config: 'Release',
        identity: process.env.APPLE_SIGN_IDENTITY || '',
        team: process.env.APPLE_TEAM_ID || '',
        skipBuild: false,
    };

    for (let i = 0; i < argv.length; i += 1) {
        const arg = argv[i];
        switch (arg) {
            case '--universal':
                opts.universal = true;
                break;
            case '--no-universal':
                opts.universal = false;
                break;
            case '--config':
                i += 1;
                if (i >= argv.length) throw new Error('Missing value for --config');
                opts.config = argv[i];
                break;
            case '--identity':
                i += 1;
                if (i >= argv.length) throw new Error('Missing value for --identity');
                opts.identity = argv[i];
                break;
            case '--team':
                i += 1;
                if (i >= argv.length) throw new Error('Missing value for --team');
                opts.team = argv[i];
                break;
            case '--skip-build':
                opts.skipBuild = true;
                break;
            case '-h':
            case '--help':
                console.log(
                    'Usage: node scripts/desktop-build.js [--universal|--no-universal] [--config <Release|Debug>] [--identity <name>] [--team <id>] [--skip-build]'
                );
                process.exit(0);
                break;
            default:
                throw new Error(`Unknown option: ${arg}`);
        }
    }

    if (opts.config !== 'Release' && opts.config !== 'Debug') {
        throw new Error(`Invalid --config "${opts.config}". Expected Release or Debug.`);
    }

    return opts;
}

function run(command, args, options = {}) {
    const result = spawnSync(command, args, {
        cwd: PROJECT_ROOT,
        stdio: 'inherit',
        ...options,
    });
    if (result.error) {
        throw new Error(`Failed to execute "${command}": ${result.error.message}`);
    }
    if (result.status !== 0) {
        process.exit(result.status || 1);
    }
}

function readPlistKey(plistPath, key) {
    return execFileSync('/usr/libexec/PlistBuddy', ['-c', `Print :${key}`, plistPath], {
        encoding: 'utf8',
    }).trim();
}

function decodePrivateKeyText(rawText) {
    const trimmed = rawText.trim();
    if (trimmed.includes('-----BEGIN')) {
        return trimmed;
    }
    const decoded = Buffer.from(trimmed, 'base64').toString('utf8').trim();
    if (decoded.includes('-----BEGIN')) {
        return decoded;
    }
    throw new Error('Private key must be a PKCS#8 PEM or Base64-encoded PEM.');
}

function loadSigningKey() {
    let rawKey = process.env.DESKTOP_SIGNING_PRIVATE_KEY || process.env.TAURI_SIGNING_PRIVATE_KEY || '';
    if (!rawKey && fs.existsSync(PRIVATE_KEY_PATH)) {
        rawKey = fs.readFileSync(PRIVATE_KEY_PATH, 'utf8');
        console.log('Loaded updater signing key from scripts/updater-private.key');
    }

    if (!rawKey) {
        console.error('\nMissing desktop updater signing private key.');
        console.error('Provide DESKTOP_SIGNING_PRIVATE_KEY (or TAURI_SIGNING_PRIVATE_KEY), or generate a local keypair:');
        console.error('  node scripts/generate-updater-key.js --write-config\n');
        process.exit(1);
    }

    let passphrase =
        process.env.DESKTOP_SIGNING_PRIVATE_KEY_PASSWORD ||
        process.env.TAURI_SIGNING_PRIVATE_KEY_PASSWORD ||
        '';
    if (!passphrase && fs.existsSync(PRIVATE_KEY_PASSWORD_PATH)) {
        passphrase = fs.readFileSync(PRIVATE_KEY_PASSWORD_PATH, 'utf8').trim();
    }

    const pem = decodePrivateKeyText(rawKey);
    const keyInput = passphrase ? { key: pem, format: 'pem', passphrase } : { key: pem, format: 'pem' };
    const privateKey = crypto.createPrivateKey(keyInput);
    const publicKey = crypto.createPublicKey(privateKey);
    if (privateKey.asymmetricKeyType !== 'ed25519') {
        throw new Error(`Expected Ed25519 private key, got "${privateKey.asymmetricKeyType}".`);
    }
    const spkiDer = publicKey.export({ type: 'spki', format: 'der' });
    const rawPublicKeyBase64 = spkiDer.subarray(spkiDer.length - 32).toString('base64');

    return { privateKey, publicKey, rawPublicKeyBase64 };
}

function computeFileSha256Hex(filePath) {
    const hash = crypto.createHash('sha256');
    const fd = fs.openSync(filePath, 'r');
    const buf = Buffer.allocUnsafe(64 * 1024);
    try {
        while (true) {
            const bytesRead = fs.readSync(fd, buf, 0, buf.length, null);
            if (bytesRead === 0) break;
            hash.update(buf.subarray(0, bytesRead));
        }
    } finally {
        fs.closeSync(fd);
    }
    return hash.digest('hex').toLowerCase();
}

function detectAppArch(executablePath) {
    const output = execFileSync('/usr/bin/lipo', ['-archs', executablePath], {
        encoding: 'utf8',
    }).trim();
    const archs = new Set(output.split(/\s+/).filter(Boolean));
    if (archs.has('arm64') && archs.has('x86_64')) {
        return 'universal';
    }
    if (archs.has('arm64')) {
        return 'aarch64';
    }
    if (archs.has('x86_64')) {
        return 'x86_64';
    }
    return os.arch() === 'arm64' ? 'aarch64' : 'x86_64';
}

function verifyBundledTimestamp(plistPath, expectedUnix, expectedPubDate, label) {
    const actualUnix = readPlistKey(plistPath, 'RepoShellBuildTimeUnix');
    const actualPubDate = readPlistKey(plistPath, 'RepoShellBuildPubDate');
    if (actualUnix !== expectedUnix || actualPubDate !== expectedPubDate) {
        throw new Error(
            `${label} build timestamp mismatch! Expected (${expectedUnix}, ${expectedPubDate}), ` +
            `got (${actualUnix}, ${actualPubDate}).`
        );
    }
}

function main() {
    run(process.execPath, [path.join(__dirname, 'configure-updater.js')]);

    const updaterConfig = readUpdaterConfig();
    const opts = parseArgs(process.argv.slice(2), updaterConfig);

    const buildTimeUnix =
        process.env.DESKTOP_BUILD_TIME_UNIX || Math.floor(Date.now() / 1000).toString();
    const pubDate =
        process.env.DESKTOP_PUB_DATE || new Date(Number(buildTimeUnix) * 1000).toISOString();

    const { privateKey, publicKey, rawPublicKeyBase64 } = loadSigningKey();

    let configuredPublicKey = '';
    try {
        configuredPublicKey = readPlistKey(APP_INFO_PLIST_PATH, 'RepoShellUpdaterPublicKey');
    } catch (err) {
        configuredPublicKey = '';
    }
    if (!configuredPublicKey) {
        throw new Error(
            'Missing RepoShellUpdaterPublicKey in Targets/RepoShellApp/Info.plist. ' +
            'Run: node scripts/generate-updater-key.js --write-config'
        );
    }
    if (configuredPublicKey !== rawPublicKeyBase64) {
        throw new Error(
            'Signing private key does NOT match RepoShellUpdaterPublicKey in Targets/RepoShellApp/Info.plist!'
        );
    }

    if (!fs.existsSync(XCODEPROJ_PATH)) {
        console.log('Generating RepoShell.xcodeproj...');
        run('python3', [path.join(__dirname, 'generate_xcodeproj.py')]);
    }

    const builtAppPath = path.join(
        DERIVED_DATA_PATH,
        'Build',
        'Products',
        opts.config,
        'RepoShell.app'
    );
    const builtAppPlistPath = path.join(builtAppPath, 'Contents', 'Info.plist');
    const builtAppexPlistPath = path.join(
        builtAppPath,
        'Contents',
        'PlugIns',
        'RepoShellFinderSync.appex',
        'Contents',
        'Info.plist'
    );

    if (!opts.skipBuild) {
        // Remove cached product plists so ProcessInfoPlistFile always refreshes build timestamps.
        for (const cachedPlist of [builtAppPlistPath, builtAppexPlistPath]) {
            if (fs.existsSync(cachedPlist)) {
                fs.unlinkSync(cachedPlist);
            }
        }

        const xcodeArgs = [
            '-project',
            XCODEPROJ_PATH,
            '-scheme',
            'RepoShell',
            '-configuration',
            opts.config,
            '-derivedDataPath',
            DERIVED_DATA_PATH,
            `REPOSHELL_BUILD_TIME_UNIX=${buildTimeUnix}`,
            `REPOSHELL_BUILD_PUB_DATE=${pubDate}`,
        ];

        if (opts.universal) {
            xcodeArgs.push('ARCHS=arm64 x86_64', 'ONLY_ACTIVE_ARCH=NO');
        } else {
            xcodeArgs.push('ONLY_ACTIVE_ARCH=YES');
        }

        if (opts.identity) {
            xcodeArgs.push(
                `CODE_SIGN_IDENTITY=${opts.identity}`,
                'CODE_SIGN_STYLE=Manual',
                `DEVELOPMENT_TEAM=${opts.team}`
            );
        } else if (opts.team) {
            xcodeArgs.push(
                'CODE_SIGN_IDENTITY=Apple Development',
                'CODE_SIGN_STYLE=Automatic',
                `DEVELOPMENT_TEAM=${opts.team}`
            );
        } else {
            xcodeArgs.push(
                'CODE_SIGN_IDENTITY=-',
                'CODE_SIGN_STYLE=Manual',
                'DEVELOPMENT_TEAM='
            );
        }

        console.log(
            `\nBuilding RepoShell (${opts.config}, universal=${opts.universal}, pub_date=${pubDate})...\n`
        );
        run('xcodebuild', xcodeArgs);
    }

    if (!fs.existsSync(builtAppPath)) {
        throw new Error(`Built app not found at ${builtAppPath}`);
    }

    if (!opts.skipBuild) {
        verifyBundledTimestamp(builtAppPlistPath, buildTimeUnix, pubDate, 'RepoShell.app');
        if (fs.existsSync(builtAppexPlistPath)) {
            verifyBundledTimestamp(
                builtAppexPlistPath,
                buildTimeUnix,
                pubDate,
                'RepoShellFinderSync.appex'
            );
        }
        console.log(`Verified embedded build timestamps: ${buildTimeUnix} / ${pubDate}`);
    }

    console.log('Verifying code signature...');
    run('/usr/bin/codesign', ['--verify', '--deep', '--strict', builtAppPath]);

    const version = readPlistKey(builtAppPlistPath, 'CFBundleShortVersionString');
    const finalBuildUnix = opts.skipBuild
        ? readPlistKey(builtAppPlistPath, 'RepoShellBuildTimeUnix')
        : buildTimeUnix;
    const finalPubDate = opts.skipBuild
        ? readPlistKey(builtAppPlistPath, 'RepoShellBuildPubDate')
        : pubDate;
    const arch = detectAppArch(path.join(builtAppPath, 'Contents', 'MacOS', 'RepoShell'));

    const macosBundleDir = path.join(UPDATER_BUNDLE_DIR, 'macos');
    const dmgBundleDir = path.join(UPDATER_BUNDLE_DIR, 'dmg');
    fs.rmSync(macosBundleDir, { recursive: true, force: true });
    fs.rmSync(dmgBundleDir, { recursive: true, force: true });
    fs.mkdirSync(macosBundleDir, { recursive: true });
    fs.mkdirSync(dmgBundleDir, { recursive: true });

    const tarName = `RepoShell_${version}_${arch}.app.tar.gz`;
    const sigName = `${tarName}.sig`;
    const dmgName = `RepoShell_${version}_${arch}.dmg`;
    const artifactPath = path.join(macosBundleDir, tarName);
    const sigPath = path.join(macosBundleDir, sigName);
    const dmgPath = path.join(dmgBundleDir, dmgName);

    const workDir = fs.mkdtempSync(path.join(os.tmpdir(), 'reposhell-pkg-'));
    try {
        const appStageParent = path.join(workDir, 'app-stage');
        const stagedApp = path.join(appStageParent, 'RepoShell.app');
        fs.mkdirSync(appStageParent, { recursive: true });

        run('/usr/bin/ditto', [builtAppPath, stagedApp]);
        spawnSync('/usr/bin/xattr', ['-cr', stagedApp], { stdio: 'ignore' });

        console.log(`Packaging updater archive: ${tarName}...`);
        run('/usr/bin/tar', ['-czf', artifactPath, '-C', appStageParent, 'RepoShell.app'], {
            env: { ...process.env, COPYFILE_DISABLE: '1' },
        });

        const sha256Hex = computeFileSha256Hex(artifactPath);
        const signingPayload = Buffer.from(`${SIGNING_DOMAIN_PREFIX}${sha256Hex}`, 'utf8');
        const sigBuf = crypto.sign(null, signingPayload, privateKey);
        if (!crypto.verify(null, signingPayload, publicKey, sigBuf)) {
            throw new Error('Ed25519 signature self-verification failed!');
        }
        const sigBase64 = sigBuf.toString('base64');
        fs.writeFileSync(sigPath, `${sigBase64}\n`, 'utf8');
        console.log(`Signed archive (SHA-256=${sha256Hex}) -> ${sigName}`);

        const dmgStage = path.join(workDir, 'dmg-stage');
        fs.mkdirSync(dmgStage, { recursive: true });
        run('/usr/bin/ditto', [stagedApp, path.join(dmgStage, 'RepoShell.app')]);
        fs.symlinkSync('/Applications', path.join(dmgStage, 'Applications'));

        console.log(`Packaging DMG: ${dmgName}...`);
        run('/usr/bin/hdiutil', [
            'create',
            '-volname',
            `RepoShell ${version}`,
            '-srcfolder',
            dmgStage,
            '-ov',
            '-format',
            'UDZO',
            dmgPath,
        ]);
    } finally {
        fs.rmSync(workDir, { recursive: true, force: true });
    }

    const buildInfo = {
        version,
        build_time_unix: finalBuildUnix,
        pub_date: finalPubDate,
        target: arch,
        bundle_dir: UPDATER_BUNDLE_DIR,
        artifact_path: artifactPath,
        sig_path: sigPath,
        dmg_path: dmgPath,
    };
    fs.mkdirSync(path.dirname(UPDATER_BUILD_INFO_PATH), { recursive: true });
    fs.writeFileSync(UPDATER_BUILD_INFO_PATH, `${JSON.stringify(buildInfo, null, 2)}\n`, 'utf8');
    console.log(`\nWrote updater build info: ${UPDATER_BUILD_INFO_PATH}`);
    console.log(`  version: ${version}`);
    console.log(`  arch: ${arch}`);
    console.log(`  pub_date: ${finalPubDate}`);
    console.log(`  artifact: ${artifactPath}`);
    console.log(`  dmg: ${dmgPath}`);
}

main();
