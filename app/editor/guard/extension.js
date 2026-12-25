const vscode = require('vscode');

// Runs in the local Web worker, not the remote extension host. Never infer a
// clean workspace from the active tab alone, or from a hidden tab strip.
exports.activate = context => {
  context.subscriptions.push(vscode.commands.registerCommand('dshGo.hasUnsavedChanges', () =>
    vscode.workspace.textDocuments.some(document => document.isDirty) ||
    vscode.workspace.notebookDocuments.some(document => document.isDirty) ||
    vscode.window.tabGroups.all.some(group => group.tabs.some(tab => tab.isDirty))));
};
