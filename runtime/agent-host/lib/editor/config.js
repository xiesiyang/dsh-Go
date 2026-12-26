import { readFileSync, realpathSync, statSync } from 'node:fs';
import { isAbsolute, join } from 'node:path';
import { DEFAULT_DATA_ROOT } from '../instance.js';

const COMMIT_RE = /^[0-9a-f]{40}$/;
const CONFIG_NAME = 'editor.json';

function disabled(configPath, reason, rehRoot = null, commit = null) {
  return { configPath, rehRoot, commit, enabled: false, reason };
}

function regularFile(path) {
  try { return statSync(path).isFile(); } catch { return false; }
}

function validateReh(rehRoot) {
  if (!isAbsolute(rehRoot)) return { reason: 'reh-root-not-absolute' };
  let root;
  try { root = realpathSync(rehRoot); } catch { return { reason: 'reh-root-not-found' }; }
  try {
    if (!statSync(root).isDirectory()) return { reason: 'reh-root-not-directory' };
  } catch { return { reason: 'reh-root-not-found' }; }
  if (!regularFile(join(root, 'node'))) return { reason: 'reh-node-missing' };
  if (!regularFile(join(root, 'out', 'server-main.js'))) return { reason: 'reh-server-missing' };
  const product = join(root, 'product.json');
  if (!regularFile(product)) return { reason: 'reh-product-missing' };
  let value;
  try { value = JSON.parse(readFileSync(product, 'utf8')); } catch { return { reason: 'reh-product-invalid' }; }
  if (typeof value?.commit !== 'string' || !COMMIT_RE.test(value.commit)) {
    return { reason: 'reh-commit-invalid' };
  }
  return { root, commit: value.commit };
}

/** Read and validate the optional REH configuration without throwing. */
export function loadEditorConfig(dataRoot = DEFAULT_DATA_ROOT) {
  const configPath = join(dataRoot, CONFIG_NAME);
  let raw;
  try { raw = readFileSync(configPath, 'utf8'); }
  catch (error) {
    if (error.code === 'ENOENT') return disabled(configPath, 'not-configured');
    return disabled(configPath, 'config-unreadable');
  }
  let config;
  try { config = JSON.parse(raw); } catch { return disabled(configPath, 'config-invalid-json'); }
  if (!config || typeof config !== 'object' || Array.isArray(config)
    || typeof config.rehRoot !== 'string' || Object.keys(config).some(key => key !== 'rehRoot')) {
    return disabled(configPath, 'config-invalid-format');
  }
  const checked = validateReh(config.rehRoot);
  if (checked.reason) return disabled(configPath, checked.reason, config.rehRoot);
  return {
    configPath,
    rehRoot: checked.root,
    commit: checked.commit,
    enabled: true,
    reason: null,
  };
}

export const readEditorConfig = loadEditorConfig;
export const editorConfigPath = (dataRoot = DEFAULT_DATA_ROOT) => join(dataRoot, CONFIG_NAME);

