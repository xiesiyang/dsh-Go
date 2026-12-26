import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { loadEditorConfig } from '../agent-host/lib/editor/config.js';

function fixture(t) {
  const dataRoot = mkdtempSync(join(tmpdir(), 'dsh-go-editor-config-'));
  t.after(() => rmSync(dataRoot, { recursive: true, force: true }));
  return dataRoot;
}

function validReh(dataRoot, commit = 'a'.repeat(40)) {
  const rehRoot = join(dataRoot, 'reh');
  mkdirSync(join(rehRoot, 'out'), { recursive: true });
  writeFileSync(join(rehRoot, 'node'), '');
  writeFileSync(join(rehRoot, 'out', 'server-main.js'), '');
  writeFileSync(join(rehRoot, 'product.json'), JSON.stringify({ nameShort: 'Code - OSS', commit }));
  return rehRoot;
}

test('editor config is disabled when the file is absent', t => {
  const dataRoot = fixture(t);
  const state = loadEditorConfig(dataRoot);
  assert.equal(state.enabled, false);
  assert.equal(state.reason, 'not-configured');
  assert.equal(state.configPath, join(dataRoot, 'editor.json'));
});

test('editor config enables a complete REH and follows the data root', t => {
  const dataRoot = fixture(t), rehRoot = validReh(dataRoot);
  writeFileSync(join(dataRoot, 'editor.json'), JSON.stringify({ rehRoot }));
  assert.deepEqual(loadEditorConfig(dataRoot), {
    configPath: join(dataRoot, 'editor.json'), rehRoot, commit: 'a'.repeat(40), enabled: true, reason: null,
  });
});

test('editor config rejects malformed JSON, paths, files and commits', t => {
  const dataRoot = fixture(t);
  writeFileSync(join(dataRoot, 'editor.json'), '{');
  assert.equal(loadEditorConfig(dataRoot).reason, 'config-invalid-json');
  writeFileSync(join(dataRoot, 'editor.json'), JSON.stringify({ rehRoot: 'relative' }));
  assert.equal(loadEditorConfig(dataRoot).reason, 'reh-root-not-absolute');
  const rehRoot = validReh(dataRoot, 'invalid');
  writeFileSync(join(dataRoot, 'editor.json'), JSON.stringify({ rehRoot }));
  assert.equal(loadEditorConfig(dataRoot).reason, 'reh-commit-invalid');
  writeFileSync(join(dataRoot, 'editor.json'), JSON.stringify({ rehRoot, extra: true }));
  assert.equal(loadEditorConfig(dataRoot).reason, 'config-invalid-format');
});
