import { spawn } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { readFileSync, realpathSync } from 'node:fs';
import { mkdir, mkdtemp, realpath, rm, writeFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { join, sep } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';

export function rehCommit(root) {
  const { commit } = JSON.parse(readFileSync(join(root, 'product.json'), 'utf8'));
  if (typeof commit !== 'string' || !/^[0-9a-f]{40}$/.test(commit)) throw new Error('Invalid REH commit');
  return commit;
}

function webSocketFrom(root) {
  const require = createRequire(join(root, 'package.json'));
  // Never fall back to NODE_PATH or an ancestor package when the installation is incomplete.
  const entry = realpathSync(require.resolve('ws'));
  if (!entry.startsWith(join(root, 'node_modules') + sep)) throw new Error('Missing REH WebSocket');
  return require(entry).WebSocket;
}

function signalGroup(pid, signal) {
  try { process.kill(-pid, signal); return true; }
  catch (error) { if (error.code !== 'ESRCH') throw error; return false; }
}

async function terminate(child, exited) {
  if (!child.pid) return;
  // The extension host and its children may still be alive after server-main exits.
  if (signalGroup(child.pid, 'SIGTERM')) {
    const deadline = Date.now() + 1500;
    while (signalGroup(child.pid, 0)) {
      if (Date.now() >= deadline) { signalGroup(child.pid, 'SIGKILL'); break; }
      await delay(30);
    }
  }
  await exited;
}

function boundPort(child, signal) {
  return new Promise((resolve, reject) => {
    let output = '';
    const read = bytes => {
      output = (output + bytes.toString()).slice(-4096);
      const match = /Server bound to 127\.0\.0\.1:(\d+)\s/.exec(output);
      if (match) finish(null, Number(match[1]));
    };
    const fail = () => finish(new Error('REH startup failed'));
    const timer = setTimeout(fail, 20_000);
    function finish(error, port) {
      clearTimeout(timer);
      signal.removeEventListener('abort', fail);
      child.off('error', fail);
      child.off('exit', fail);
      child.stdout.off('data', read);
      child.stdout.resume();
      if (error) reject(error);
      else resolve(port);
    }
    child.stdout.on('data', read);
    child.once('error', fail);
    child.once('exit', fail);
    signal.addEventListener('abort', fail, { once: true });
  });
}

/** REH is a trusted Linux installation, not a sandbox for extensions or terminals. */
export async function launchReh({ rehRoot, commit, folder, extensionsDir, signal }) {
  signal.throwIfAborted();
  if (process.platform !== 'linux' || rehCommit(rehRoot) !== commit) throw new Error('Incompatible REH');
  const WebSocketImpl = webSocketFrom(rehRoot);
  const connectionToken = randomBytes(32).toString('base64url');
  const home = await mkdtemp(join(await realpath(tmpdir()), 'dsh-editor-'));
  let child, exited, cleanup;
  const dispose = () => cleanup ??= (async () => {
    if (child) await terminate(child, exited);
    if (await realpath(home) !== home) throw new Error('REH temporary directory changed');
    await rm(home, { recursive: true, force: true });
  })();
  try {
    const tokenFile = join(home, 'connection-token');
    await writeFile(tokenFile, connectionToken, { mode: 0o600, flag: 'wx' });
    await mkdir(join(home, 'data'));
    if (!extensionsDir) await mkdir(join(home, 'extensions'));
    signal.throwIfAborted();
    child = spawn(join(rehRoot, 'node'), [join(rehRoot, 'out/server-main.js'),
      '--start-server', '--host=127.0.0.1', '--port=0', '--telemetry-level=off',
      `--connection-token-file=${tokenFile}`, `--server-data-dir=${join(home, 'data')}`,
      `--extensions-dir=${extensionsDir ?? join(home, 'extensions')}`], {
      cwd: folder, detached: true, stdio: ['ignore', 'pipe', 'ignore'],
      env: { HOME: home, TMPDIR: home, LANG: 'C.UTF-8', PATH: '/usr/bin:/bin', SHELL: '/bin/bash' },
    });
    exited = new Promise(resolve => { child.once('exit', resolve); child.once('error', resolve); });
    const port = await boundPort(child, signal);
    return { port, WebSocketImpl, connectionToken, exited, dispose };
  } catch (error) {
    await dispose();
    throw error;
  }
}
