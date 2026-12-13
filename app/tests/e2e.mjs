// End-to-end test of the real app on Linux: drives the window through
// WebDriver (tauri-driver + WebKitWebDriver), backs up a made-up home folder,
// then restores it into an empty one, and checks the files on disk.
//
//   cd app && npx tauri build --debug --no-bundle && xvfb-run node tests/e2e.mjs
//
// Needs tauri-driver (cargo install tauri-driver) and WebKitWebDriver
// (webkit2gtk-driver on Debian and Ubuntu). Linux only: tauri-driver has no
// macOS support, and Windows needs msedgedriver.

import { spawn, execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const app = process.env.MMA_E2E_APP || path.resolve(here, '../src-tauri/target/debug/migration-assistant');
const work = fs.mkdtempSync(path.join(os.tmpdir(), 'mma-e2e-'));
let pass = 0; let fail = 0;
const check = (what, ok) => { if (ok) { pass++; console.log(`  ok   ${what}`); } else { fail++; console.log(`  FAIL ${what}`); } };
const sleep = ms => new Promise(r => setTimeout(r, ms));

function put(p, text, mode) {
  fs.mkdirSync(path.dirname(p), { recursive: true });
  fs.writeFileSync(p, text);
  if (mode) fs.chmodSync(p, mode);
}

// A Linux home with keys, config, a git project and a document.
const src = path.join(work, 'old');
put(path.join(src, '.ssh/id_ed25519'), 'fake key\n', 0o600);
put(path.join(src, '.ssh/config'), 'Host gh\n  User git\n');
put(path.join(src, '.gitconfig'), '[user]\n\tname = Sam\n');
put(path.join(src, '.config/nvim/init.lua'), 'vim.o.number = true\n');
put(path.join(src, 'Documents/plan.txt'), 'the plan\n');
put(path.join(src, 'Projects/tool/run.sh'), '#!/bin/sh\necho hi\n', 0o755);
execFileSync('git', ['-C', path.join(src, 'Projects/tool'), 'init', '-q']);
execFileSync('git', ['-C', path.join(src, 'Projects/tool'), 'add', '.']);
execFileSync('git', ['-C', path.join(src, 'Projects/tool'), '-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-qm', 'i']);

const PORT = 4444;
let driver = null;

async function wd(method, url, body) {
  const r = await fetch(`http://127.0.0.1:${PORT}${url}`, { method, headers: { 'content-type': 'application/json' }, body: body ? JSON.stringify(body) : undefined });
  const j = await r.json();
  if (j.value && j.value.error) throw new Error(`${url}: ${j.value.message}`);
  return j.value;
}

async function session(home) {
  driver = spawn('tauri-driver', ['--port', String(PORT)], { env: { ...process.env, HOME: home, XDG_CONFIG_HOME: '', XDG_DATA_HOME: '' }, stdio: 'ignore' });
  for (let i = 0; i < 50; i++) { try { await fetch(`http://127.0.0.1:${PORT}/status`); break; } catch { await sleep(200); } }
  const s = await wd('POST', '/session', { capabilities: { alwaysMatch: { 'tauri:options': { application: app } } } });
  const id = s.sessionId;
  const run = (script, ...args) => wd('POST', `/session/${id}/execute/sync`, { script, args });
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
    async close() { await wd('DELETE', `/session/${id}`).catch(() => {}); driver.kill(); await sleep(500); },
  };
}

// The app's own Yes/No dialogs are native; answer them by replacing the call.
const autoYes = 'window.__TAURI__.dialog.ask = async () => true;';

try {
  console.log('Back up through the window');
  let w = await session(src);
  check('home screen shows', await w.waitFor('#goBackup', 20000));
  await w.click('#goBackup');
  check('scan lists categories', await w.waitFor('#bCats input[data-cat]'));
  const cats = await w.run('return [...document.querySelectorAll("#bCats input[data-cat]")].map(i => i.dataset.cat)');
  check('scan found settings, projects and files', ['Configs', 'Projects', 'Media_Docs'].every(c => cats.includes(c)));
  check('backup goes to ~/migration_backup', (await w.text('#bOut')) === path.join(src, 'migration_backup'));
  await w.run(autoYes);
  await w.click('#bGo');
  check('backup finishes', await w.waitFor('#done', 120000));
  check('says the backup is ready', (await w.text('#doneTitle')) === 'Backup ready');
  const bak = path.join(src, 'migration_backup');
  check('backup folder written', fs.existsSync(path.join(bak, 'restore-map.tsv')) && fs.existsSync(path.join(bak, 'migrate.ps1')));
  check('offers to show the folder', await w.run('return !!document.querySelector("#doneActions [data-reveal]")'));
  await w.close();

  console.log('Restore through the window onto an empty home');
  const dst = path.join(work, 'new');
  fs.mkdirSync(dst);
  fs.cpSync(bak, path.join(dst, 'migration_backup'), { recursive: true });
  w = await session(dst);
  check('home finds the backup', await w.waitFor('#found .found button[data-dir]', 20000));
  await w.click('#found .found button[data-dir]');
  check('review shows the source', await w.waitFor('#rReview') && /Linux PC/.test(await w.text('#rTitle')));
  await w.click('#rGo');
  check('restore finishes', await w.waitFor('#done', 120000));
  const title = await w.text('#doneTitle');
  check(`says it's restored (${title})`, title === 'Restored');
  check('ssh key restored, private', fs.existsSync(path.join(dst, '.ssh/id_ed25519')) && (fs.statSync(path.join(dst, '.ssh/id_ed25519')).mode & 0o777) === 0o600);
  check('git config restored', fs.readFileSync(path.join(dst, '.gitconfig'), 'utf8').includes('Sam'));
  check('nvim config restored', fs.existsSync(path.join(dst, '.config/nvim/init.lua')));
  check('project restored with its exec bit', (fs.statSync(path.join(dst, 'Projects/tool/run.sh')).mode & 0o111) !== 0);
  check('document restored', fs.existsSync(path.join(dst, 'Documents/From Linux PC/plan.txt')) || fs.existsSync(path.join(dst, 'Documents/plan.txt')));
  await w.close();
  // Optional: MMA_E2E_SSH="user@host|/path/to/migration_backup|password" pulls over SSH,
  // answering the host-key and password questions in the window.
  if (process.env.MMA_E2E_SSH) {
    console.log('Pull over SSH through the window');
    const [target, remote, password] = process.env.MMA_E2E_SSH.split('|');
    const pdst = path.join(work, 'pulled');
    fs.mkdirSync(pdst);
    w = await session(pdst);
    await w.waitFor('#goRestore', 20000);
    await w.click('#goRestore');
    await w.click('#tabNet');
    await w.run('document.querySelector("#nTarget").value = arguments[0]; document.querySelector("#nRemote").value = arguments[1]', target, remote);
    await w.run('document.querySelector("#paneNet").requestSubmit()');
    let askedHost = false; let askedPassword = false;
    const t0 = Date.now();
    while (Date.now() - t0 < 120000 && !(await w.visible('#done'))) {
      if (await w.run('return document.querySelector("#ask").open')) {
        const prompt = await w.text('#askPrompt');
        if (await w.run('return document.querySelector("#askInput").hidden')) askedHost = true;
        else { askedPassword = /password/i.test(prompt); await w.run('document.querySelector("#askInput").value = arguments[0]', password); }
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
  fs.rmSync(work, { recursive: true, force: true });
}
console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
