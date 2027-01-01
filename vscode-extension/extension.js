const { execFile } = require('node:child_process');
const { promisify } = require('node:util');
const vscode = require('vscode');

const open = promisify(execFile);

function activate(context) {
    for (const action of ['update', 'commit', 'log']) {
        context.subscriptions.push(vscode.commands.registerCommand(
            `reposhell.${action}`,
            (resource, selection) => run(action, resource, selection)
        ));
    }
}

function isUri(value) {
    return Boolean(value && typeof value.scheme === 'string' && typeof value.fsPath === 'string');
}

function getActiveTabUri() {
    const input = vscode.window.tabGroups?.activeTabGroup?.activeTab?.input;
    if (!input) return undefined;
    if (isUri(input.uri)) return input.uri;
    if (isUri(input.modified)) return input.modified;
    return undefined;
}

async function run(action, resource, selection) {
    if (process.platform !== 'darwin') {
        await vscode.window.showErrorMessage('RepoShell requires macOS.');
        return;
    }

    const folders = vscode.workspace.workspaceFolders;
    const selectedUris = Array.isArray(selection) ? selection.filter(isUri) : [];
    const target = (isUri(resource) ? resource : undefined)
        ?? selectedUris[0]
        ?? vscode.window.activeTextEditor?.document.uri
        ?? getActiveTabUri()
        ?? (folders?.length === 1 ? folders[0].uri : undefined);
    const targets = action !== 'log' && selectedUris.length > 0 ? [target, ...selectedUris] : [target];
    if (targets.some(uri => uri?.scheme !== 'file' || uri.authority)) {
        await vscode.window.showErrorMessage('RepoShell: Open or select a local file or folder.');
        return;
    }

    try {
        const paths = new Set(targets.map(uri => uri.fsPath));
        const query = [...paths].map(path => `path=${encodeURIComponent(path)}`).join('&');
        const url = `reposhell://vscode?action=${action}&${query}`;
        await open('/usr/bin/open', ['-b', 'com.leaf.reposhell', url]);
    } catch (error) {
        await vscode.window.showErrorMessage(
            `Could not open RepoShell. Install the current RepoShell.app and try again. ${error.stderr?.trim() || error.message}`
        );
    }
}

module.exports = { activate };
