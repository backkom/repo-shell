#!/usr/bin/env node

/**
 * Generate an Ed25519 signing keypair for RepoShell desktop auto-updates.
 *
 * Usage:
 *   node scripts/generate-updater-key.js [--write-config] [--force] [--password <pw> | --password-file <path>]
 */

const crypto = require('crypto');
const fs = require('fs');
const path = require('path');

const PROJECT_ROOT = path.join(__dirname, '..');
const PRIVATE_KEY_PATH = path.join(__dirname, 'updater-private.key');
const PRIVATE_KEY_PASSWORD_PATH = path.join(__dirname, 'updater-private.key.password');
const APP_INFO_PLIST_PATH = path.join(PROJECT_ROOT, 'Targets', 'RepoShellApp', 'Info.plist');
const APP_CONSTANTS_PATH = path.join(
    PROJECT_ROOT,
    'Packages',
    'RepoShellCore',
    'Sources',
    'RepoShellShared',
    'AppConstants.swift'
);

function parseArgs(argv) {
    const opts = {
        writeConfig: false,
        force: false,
        password: '',
        passwordFile: '',
    };

    for (let i = 0; i < argv.length; i += 1) {
        const arg = argv[i];
        switch (arg) {
            case '--write-config':
                opts.writeConfig = true;
                break;
            case '--force':
                opts.force = true;
                break;
            case '--password':
                i += 1;
                if (i >= argv.length) throw new Error('Missing value for --password');
                opts.password = argv[i];
                break;
            case '--password-file':
                i += 1;
                if (i >= argv.length) throw new Error('Missing value for --password-file');
                opts.passwordFile = argv[i];
                break;
            case '-h':
            case '--help':
                console.log(
                    'Usage: node scripts/generate-updater-key.js [--write-config] [--force] [--password <pw> | --password-file <path>]'
                );
                process.exit(0);
                break;
            default:
                throw new Error(`Unknown option: ${arg}`);
        }
    }

    if (opts.password && opts.passwordFile) {
        throw new Error('Specify only one of --password or --password-file.');
    }

    return opts;
}

function escapeXml(value) {
    return String(value)
        .replace(/&/g, '&amp;')
        .replace(/</g, '&lt;')
        .replace(/>/g, '&gt;');
}

function upsertPlistStringKey(plistPath, key, value) {
    const raw = fs.readFileSync(plistPath, 'utf8');
    const escapedValue = escapeXml(value);
    const keyRegex = new RegExp(
        `(<key>${key.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}</key>\\s*<string>)([^<]*)(</string>)`
    );

    let next;
    if (keyRegex.test(raw)) {
        next = raw.replace(keyRegex, `$1${escapedValue}$3`);
    } else {
        const closeIndex = raw.lastIndexOf('</dict>');
        if (closeIndex === -1) {
            throw new Error(`Could not find closing </dict> in ${plistPath}`);
        }
        const entry = `\t<key>${key}</key>\n\t<string>${escapedValue}</string>\n`;
        next = `${raw.slice(0, closeIndex)}${entry}${raw.slice(closeIndex)}`;
    }

    if (next !== raw) {
        fs.writeFileSync(plistPath, next, 'utf8');
        return true;
    }
    return false;
}

function updateAppConstantsPublicKey(pubKeyBase64) {
    if (!fs.existsSync(APP_CONSTANTS_PATH)) {
        throw new Error(`Missing AppConstants.swift at ${APP_CONSTANTS_PATH}`);
    }
    const raw = fs.readFileSync(APP_CONSTANTS_PATH, 'utf8');
    const pattern = /(public static let defaultUpdaterPublicKey = ")[^"]*(")/;
    if (!pattern.test(raw)) {
        throw new Error(`Could not find defaultUpdaterPublicKey in ${APP_CONSTANTS_PATH}`);
    }
    const next = raw.replace(pattern, `$1${pubKeyBase64}$2`);
    if (next !== raw) {
        fs.writeFileSync(APP_CONSTANTS_PATH, next, 'utf8');
        return true;
    }
    return false;
}

function main() {
    const opts = parseArgs(process.argv.slice(2));

    if (fs.existsSync(PRIVATE_KEY_PATH) && !opts.force) {
        console.error(`Private key already exists at ${PRIVATE_KEY_PATH}.`);
        console.error('Refusing to overwrite existing key (pass --force to replace).');
        process.exit(1);
    }

    let passphrase = opts.password;
    if (opts.passwordFile) {
        passphrase = fs.readFileSync(path.resolve(opts.passwordFile), 'utf8').trim();
    }

    const privateKeyEncoding = passphrase
        ? { type: 'pkcs8', format: 'pem', cipher: 'aes-256-cbc', passphrase }
        : { type: 'pkcs8', format: 'pem' };

    const { privateKey, publicKey } = crypto.generateKeyPairSync('ed25519', {
        privateKeyEncoding,
        publicKeyEncoding: { type: 'spki', format: 'der' },
    });

    if (publicKey.length < 32) {
        throw new Error(`Unexpected Ed25519 SPKI length: ${publicKey.length}`);
    }
    const rawPublicKeyBase64 = publicKey.subarray(publicKey.length - 32).toString('base64');

    fs.mkdirSync(path.dirname(PRIVATE_KEY_PATH), { recursive: true });
    fs.writeFileSync(PRIVATE_KEY_PATH, privateKey, { encoding: 'utf8', mode: 0o600 });
    fs.chmodSync(PRIVATE_KEY_PATH, 0o600);

    if (passphrase) {
        fs.writeFileSync(PRIVATE_KEY_PASSWORD_PATH, `${passphrase}\n`, {
            encoding: 'utf8',
            mode: 0o600,
        });
        fs.chmodSync(PRIVATE_KEY_PASSWORD_PATH, 0o600);
    }

    console.log(`Generated Ed25519 private key: ${PRIVATE_KEY_PATH} (mode 0600)`);
    if (passphrase) {
        console.log(`Stored key passphrase: ${PRIVATE_KEY_PASSWORD_PATH} (mode 0600)`);
    }
    console.log(`Public key (raw 32-byte Base64): ${rawPublicKeyBase64}`);

    if (opts.writeConfig) {
        const plistUpdated = upsertPlistStringKey(
            APP_INFO_PLIST_PATH,
            'RepoShellUpdaterPublicKey',
            rawPublicKeyBase64
        );
        const swiftUpdated = updateAppConstantsPublicKey(rawPublicKeyBase64);
        console.log(
            `Updated Targets/RepoShellApp/Info.plist: ${plistUpdated ? 'yes' : 'unchanged'}`
        );
        console.log(
            `Updated AppConstants.swift: ${swiftUpdated ? 'yes' : 'unchanged'}`
        );
    }

    console.log('\nSecurity reminder: NEVER commit scripts/updater-private.key or its password file.');
}

main();
