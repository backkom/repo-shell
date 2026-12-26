#!/usr/bin/env node

/**
 * Sync updater manifest URL from scripts/updater.config.json into Info.plist and AppConstants.swift,
 * and validate the configured Ed25519 public key.
 */

const fs = require('fs');
const path = require('path');

const PROJECT_ROOT = path.join(__dirname, '..');
const UPDATER_CONFIG_PATH = path.join(__dirname, 'updater.config.json');
const APP_INFO_PLIST_PATH = path.join(PROJECT_ROOT, 'Targets', 'RepoShellApp', 'Info.plist');
const APP_CONSTANTS_PATH = path.join(
    PROJECT_ROOT,
    'Packages',
    'RepoShellCore',
    'Sources',
    'RepoShellShared',
    'AppConstants.swift'
);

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

function escapeXml(value) {
    return String(value)
        .replace(/&/g, '&amp;')
        .replace(/</g, '&lt;')
        .replace(/>/g, '&gt;');
}

function readUpdaterConfig() {
    if (!fs.existsSync(UPDATER_CONFIG_PATH)) {
        throw new Error(`Missing updater config: ${UPDATER_CONFIG_PATH}`);
    }
    const config = JSON.parse(fs.readFileSync(UPDATER_CONFIG_PATH, 'utf8'));
    const downloadBaseUrl = process.env.DESKTOP_UPDATER_BASE_URL || config.downloadBaseUrl;
    if (!downloadBaseUrl) {
        throw new Error(
            `Missing downloadBaseUrl in ${UPDATER_CONFIG_PATH} (or DESKTOP_UPDATER_BASE_URL env).`
        );
    }
    return {
        ...config,
        downloadBaseUrl,
    };
}

function getPlistStringValue(plistContent, key) {
    const keyRegex = new RegExp(
        `<key>${key.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}</key>\\s*<string>([^<]*)</string>`
    );
    const match = plistContent.match(keyRegex);
    return match ? match[1].trim() : null;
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

function updateAppConstantsManifestUrl(manifestUrl) {
    if (!fs.existsSync(APP_CONSTANTS_PATH)) {
        throw new Error(`Missing AppConstants.swift: ${APP_CONSTANTS_PATH}`);
    }
    const raw = fs.readFileSync(APP_CONSTANTS_PATH, 'utf8');
    const pattern = /(public static let defaultUpdaterManifestURL = ")[^"]*(")/;
    if (!pattern.test(raw)) {
        console.warn(`Warning: defaultUpdaterManifestURL not found in ${APP_CONSTANTS_PATH}`);
        return false;
    }
    const next = raw.replace(pattern, `$1${manifestUrl}$2`);
    if (next !== raw) {
        fs.writeFileSync(APP_CONSTANTS_PATH, next, 'utf8');
        return true;
    }
    return false;
}

function isValidEd25519RawPublicKeyBase64(value) {
    if (!value || typeof value !== 'string') {
        return false;
    }
    const trimmed = value.trim();
    if (!/^[A-Za-z0-9+/]+={0,2}$/.test(trimmed)) {
        return false;
    }
    const buf = Buffer.from(trimmed, 'base64');
    return buf.length === 32 && buf.toString('base64') === trimmed;
}

function main() {
    const updaterConfig = readUpdaterConfig();
    const manifestUrl = normalizeUrlPath(updaterConfig.downloadBaseUrl, 'darwin', 'latest.json');

    if (!fs.existsSync(APP_INFO_PLIST_PATH)) {
        throw new Error(`Missing Info.plist: ${APP_INFO_PLIST_PATH}`);
    }

    const plistUpdated = upsertPlistStringKey(
        APP_INFO_PLIST_PATH,
        'RepoShellUpdaterManifestURL',
        manifestUrl
    );
    const swiftUpdated = updateAppConstantsManifestUrl(manifestUrl);

    if (plistUpdated || swiftUpdated) {
        console.log(`Updated updater manifest URL: ${manifestUrl}`);
    } else {
        console.log(`Updater manifest URL already configured: ${manifestUrl}`);
    }

    const plistRaw = fs.readFileSync(APP_INFO_PLIST_PATH, 'utf8');
    const pubKey = getPlistStringValue(plistRaw, 'RepoShellUpdaterPublicKey');
    if (!isValidEd25519RawPublicKeyBase64(pubKey)) {
        console.warn(
            'Warning: RepoShellUpdaterPublicKey in Targets/RepoShellApp/Info.plist is missing or invalid (expected 32-byte Base64 Ed25519 public key).'
        );
        console.warn('Run: node scripts/generate-updater-key.js --write-config');
    } else {
        console.log('Verified RepoShellUpdaterPublicKey (32-byte Ed25519 raw Base64).');
    }
}

main();
