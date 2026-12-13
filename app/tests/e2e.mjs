// End-to-end test of the real app: drives the window through WebDriver
// (tauri-driver), backs up a made-up home folder, checks the backup through
// the window, restores it into an empty home, and checks the files on disk.
//
//   cd app && npx tauri build --debug --no-bundle
//   Linux:   xvfb-run -a node tests/e2e.mjs     (needs tauri-driver and WebKitWebDriver)
//   Windows: node tests/e2e.mjs                 (needs tauri-driver and msedgedriver)
//
// macOS has no WebDriver for its web view; CI checks the macOS app with
// MMA_SMOKE=1 instead (see .github/workflows/app.yml).
//
// MMA_E2E_SSH="user@host|/path/to/migration_backup|password" also pulls a
// backup over SSH, answering the host-key and password questions in the window.
// MMA_E2E_APP points at another build, such as an installed one.

import { spawn, execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const WIN = process.platform === 'win32';
const here = path.dirname(fileURLToPath(import.meta.url));
const app = process.env.MMA_E2E_APP || path.resolve(here, '../src-tauri/target/debug', WIN ? 'migration-assistant.exe' : 'migration-assistant');
const work = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'mma-e2e-')));
let pass = 0; let fail = 0;
const check = (what, ok, detail) => { if (ok) { pass++; console.log(`  ok   ${what}`); } else { fail++; console.log(`  FAIL ${what}${detail ? ` (${detail})` : ""}`); } };
const sleep = ms => new Promise(r => setTimeout(r, ms));

function put(p, text, mode) {
  fs.mkdirSync(path.dirname(p), { recursive: true });
  fs.writeFileSync(p, text);
  if (mode && !WIN) fs.chmodSync(p, mode);
}
function findFile(dir, name) {
  if (!fs.existsSync(dir)) return null;
  for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
    const p = path.join(dir, e.name);
    if (e.isFile() && e.name === name) return p;
    if (e.isDirectory()) { const f = findFile(p, name); if (f) return f; }
  }
  return null;
}

// Every file under DIR except the backup itself and the web view's own data.
function listTree(dir, rel = '') {
  const out = [];
  for (const e of fs.readdirSync(path.join(dir, rel), { withFileTypes: true })) {
    const r = path.join(rel, e.name);
    if (r === 'migration_backup' || /^(\.local|\.cache|AppData)$/.test(r)) continue;
    out.push(r);
    if (e.isDirectory()) out.push(...listTree(dir, r));
  }
  return out.sort();
}

// Where nvim keeps its config on each OS.
const nvim = home => (WIN ? path.join(home, 'AppData', 'Local', 'nvim', 'init.lua') : path.join(home, '.config', 'nvim', 'init.lua'));

// A home with keys, config, a git project and a document.
const src = path.join(work, 'old');
put(path.join(src, '.ssh', 'id_ed25519'), 'fake key\n', 0o600);
put(path.join(src, '.ssh', 'config'), 'Host gh\n  User git\n');
put(path.join(src, '.gitconfig'), '[user]\n\tname = Sam\n');
put(nvim(src), 'vim.o.number = true\n');
put(path.join(src, 'Documents', 'plan.txt'), 'the plan\n');
const repo = path.join(src, 'Projects', 'tool');
put(path.join(repo, 'run.sh'), '#!/bin/sh\necho hi\n', 0o755);
execFileSync('git', ['-C', repo, 'init', '-q']);
execFileSync('git', ['-C', repo, 'add', '.']);
execFileSync('git', ['-C', repo, '-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-qm', 'i']);

const PORT = 4444;
let driver = null;

async function wd(method, url, body) {
  const r = await fetch(`http://127.0.0.1:${PORT}${url}`, { method, headers: { 'content-type': 'application/json' }, body: body ? JSON.stringify(body) : undefined });
  const j = await r.json();
  if (j.value && j.value.error) throw new Error(`${url}: ${j.value.message}`);
  return j.value;
}

// The environment the app (and so the scripts) sees: an isolated home.
function homeEnv(home) {
  const e = { ...process.env, HOME: home, XDG_CONFIG_HOME: '', XDG_DATA_HOME: '' };
  if (WIN) {
    Object.assign(e, {
      USERPROFILE: home,
      APPDATA: path.join(home, 'AppData', 'Roaming'),
      LOCALAPPDATA: path.join(home, 'AppData', 'Local'),
      MIGRATE_OS: 'windows', // known folders under the test home, no font registration
    });
    fs.mkdirSync(e.APPDATA, { recursive: true });
    fs.mkdirSync(e.LOCALAPPDATA, { recursive: true });
  }
  return e;
}

async function session(home) {
  const args = ['--port', String(PORT)];
  if (WIN) {
    const dir = process.env.EDGEWEBDRIVER || '';
    args.push('--native-driver', process.env.MMA_E2E_NATIVE_DRIVER || (dir ? path.join(dir, 'msedgedriver.exe') : 'msedgedriver.exe'));
  }
  driver = spawn('tauri-driver', args, { env: homeEnv(home), stdio: process.env.MMA_E2E_VERBOSE ? 'inherit' : 'ignore' });
  for (let i = 0; i < 75; i++) { try { await fetch(`http://127.0.0.1:${PORT}/status`); break; } catch { await sleep(200); } }
  const s = await wd('POST', '/session', { capabilities: { alwaysMatch: { 'tauri:options': { application: app } } } });
  const id = s.sessionId;
  const run = (script, ...a) => wd('POST', `/session/${id}/execute/sync`, { script, args: a });
  return {
    run,
    click: sel => run('document.querySelector(arguments[0]).click()', sel),
    visible: sel => run('const e = document.querySelector(arguments[0]); return !!e && !e.closest("[hidden]")', sel),
    text: sel => run('const e = document.querySelector(arguments[0]); return e ? e.textContent : null', sel),
    async waitFor(sel, ms = 60000) {
      const t = Date.now();
      while (Date.now() - t < ms) { if (await this.visible(sel)) return true; await sleep(250); }
      return false;
    },
    async close() { await wd('DELETE', `/session/${id}`).catch(() => {}); driver.kill(); await sleep(800); },
  };
}

try {
  console.log(`Back up through the window (${process.platform})`);
  let w = await session(src);
  check('home screen shows', await w.waitFor('#goBackup', 30000));
  await w.click('#goBackup');
  check('scan lists categories', await w.waitFor('#bCats input[data-cat]'));
  const cats = await w.run('return [...document.querySelectorAll("#bCats input[data-cat]")].map(i => i.dataset.cat)');
  check(`scan found settings, projects and files (${cats})`, ['Configs', 'Projects', 'Media_Docs'].every(c => cats.includes(c)));
  check('backup goes to migration_backup in the home folder', (await w.text('#bOut')) === path.join(src, 'migration_backup'));
  const total = await w.text('#bTotal');
  check(`size shown is the files', not the whole home's (${total})`, /KB|bytes/.test(total));
  // Native Yes/No dialogs can't be clicked over WebDriver; answer yes and count the questions.
  await w.run('window.__asked = 0; window.__TAURI__.dialog.ask = async () => { window.__asked++; return true; };');
  await w.click('#bGo');
  check('backup finishes', await w.waitFor('#done', 180000));
  const bTitle = await w.text('#doneTitle');
  check('says the backup is ready', bTitle === 'Backup ready', bTitle);
  if (bTitle !== 'Backup ready') console.log((await w.text('#doneLede')) + '\n' + (await w.text('#raw2')).split('\n').slice(-40).join('\n'));
  const bak = path.join(src, 'migration_backup');
  check('backup folder written with both scripts', ['restore-map.tsv', 'migrate.sh', 'migrate.ps1', 'MANIFEST.sha256'].every(f => fs.existsSync(path.join(bak, f))));
  check('offers to show the folder', await w.run('return !!document.querySelector("#doneActions [data-reveal]")'));

  await w.click('#done [data-home]');
  await w.click('#goBackup');
  await w.waitFor('#bCats input[data-cat]');
  await w.click('#bGo');
  check('a second backup over the first finishes', await w.waitFor('#done', 180000) && (await w.text('#doneTitle')) === 'Backup ready');
  check('it asked before replacing the old backup', (await w.run('return window.__asked')) === 1);
  await w.close();

  console.log('Check and restore through the window onto an empty home');
  const dst = path.join(work, 'new');
  fs.mkdirSync(dst);
  fs.cpSync(bak, path.join(dst, 'migration_backup'), { recursive: true });
  w = await session(dst);
  check('home finds the backup', await w.waitFor('#found .found button[data-dir]', 30000));
  await w.click('#found .found button[data-dir]');
  check('review names the source', await w.waitFor('#rReview') && (await w.text('#rTitle')).includes(WIN ? 'Windows PC' : 'Linux PC'));
  await w.click('#rCheck');
  check('checking finishes', await w.waitFor('#done', 120000));
  check('the backup is intact', (await w.text('#doneTitle')) === 'The backup is intact');
  await w.click('#done [data-home]');
  await w.waitFor('#found .found button[data-dir]', 30000);
  await w.click('#found .found button[data-dir]');
  await w.waitFor('#rReview');
  // The web view keeps its own data under the home folder; compare before and after.
  const before = listTree(dst).join('\n');
  await w.click('#rDry');
  await w.click('#rGo');
  check('preview finishes', await w.waitFor('#done', 120000) && (await w.text('#doneTitle')) === 'Preview finished');
  check('preview lists the moves', /move/.test(await w.text('#doneNext')) && (await w.run('return document.querySelectorAll("#doneNext li").length')) > 3);
  check('preview changed nothing', listTree(dst).join('\n') === before);
  await w.click('#done [data-home]');
  await w.waitFor('#found .found button[data-dir]', 30000);
  await w.click('#found .found button[data-dir]');
  await w.waitFor('#rReview');
  await w.click('#rGo');
  check('restore finishes', await w.waitFor('#done', 180000));
  const title = await w.text('#doneTitle');
  check(`says it's restored (${title})`, title === 'Restored');
  const key = path.join(dst, '.ssh', 'id_ed25519');
  check('ssh key restored', fs.existsSync(key));
  if (!WIN) check('ssh key private', (fs.statSync(key).mode & 0o777) === 0o600);
  check('git config restored', fs.existsSync(path.join(dst, '.gitconfig')) && fs.readFileSync(path.join(dst, '.gitconfig'), 'utf8').includes('Sam'));
  check('nvim config restored', fs.existsSync(nvim(dst)));
  const script = path.join(dst, 'Projects', 'tool', 'run.sh');
  check('project restored', fs.existsSync(script));
  if (!WIN) check('project keeps its exec bit', (fs.statSync(script).mode & 0o111) !== 0);
  check('document restored', !!findFile(path.join(dst, 'Documents'), 'plan.txt'));
  await w.close();

  if (process.env.MMA_E2E_SSH) {
    console.log('Pull over SSH through the window');
    const [target, remote, password] = process.env.MMA_E2E_SSH.split('|');
    const pdst = path.join(work, 'pulled');
    fs.mkdirSync(pdst);
    w = await session(pdst);
    await w.waitFor('#goRestore', 30000);
    await w.click('#goRestore');
    await w.click('#tabNet');
    await w.run('document.querySelector("#nTarget").value = arguments[0]; document.querySelector("#nRemote").value = arguments[1]', target, remote);
    await w.run('document.querySelector("#paneNet").requestSubmit()');
    let askedHost = false; let askedPassword = false;
    const t0 = Date.now();
    while (Date.now() - t0 < 180000 && !(await w.visible('#done'))) {
      if (await w.run('return document.querySelector("#ask").open')) {
        const prompt = await w.text('#askPrompt');
        if (await w.run('return document.querySelector("#askInput").hidden')) askedHost = true;
        else { askedPassword = askedPassword || /password/i.test(prompt); await w.run('document.querySelector("#askInput").value = arguments[0]', password); }
        await w.click('#askYes');
      }
      await sleep(250);
    }
    check('asked for the password in the window', askedPassword);
    console.log(`  (host key question ${askedHost ? 'asked' : 'not needed: already known'})`);
    check('pull and restore finish', (await w.text('#doneTitle')) === 'Restored');
    check('pulled backup restored the git config', fs.existsSync(path.join(pdst, '.gitconfig')));
    check('the password left nothing behind', !fs.readdirSync(os.tmpdir()).some(n => n.startsWith('mma-askpass-')));
    await w.close();
  }
} catch (e) {
  fail++; console.log(`  FAIL ${e.message}`);
  if (driver) driver.kill();
} finally {
  try { fs.rmSync(work, { recursive: true, force: true }); } catch { /* Windows may still hold a file */ }
}
console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
