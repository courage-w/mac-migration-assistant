// Migration Assistant window. The Rust side runs the scripts and sends their
// events; this file decides what to show. No framework, no build step.
{
const T = window.__TAURI__;
const invoke = T.core.invoke;
const listen = T.event.listen;
const $ = s => document.querySelector(s);
const esc = s => String(s).replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const icon = n => `<svg aria-hidden="true"><use href="#i-${n}"/></svg>`;
const OS = { windows: 'Windows PC', mac: 'Mac', linux: 'Linux PC' };
const CAT = { Configs: 'Settings and keys', Projects: 'Code projects', Browser_Profiles: 'Browsers', Media_Docs: 'Files and media', Game_Saves: 'Game saves' };
const CAT_ORDER = Object.keys(CAT);
const sep = () => (env && env.os === 'windows' ? '\\' : '/');

function size(b) {
  if (b == null) return '';
  const u = ['bytes', 'KB', 'MB', 'GB', 'TB']; let i = 0; let v = b;
  while (v >= 1024 && i < u.length - 1) { v /= 1024; i++; }
  return i === 0 ? `${v} bytes` : `${v >= 100 ? Math.round(v) : v.toFixed(1)} ${u[i]}`;
}
const plural = (n, one, many) => `${n} ${n === 1 ? one : (many || one + 's')}`;

async function oops(e) {
  await T.dialog.message(String(e), { title: 'Migration Assistant', kind: 'error' });
}

function show(id) {
  for (const s of document.querySelectorAll('main > section')) s.hidden = s.id !== id;
  $('main').scrollTop = 0;
}

let env = null;

/* ---------------- home ---------------- */

async function home() {
  show('home');
  const found = await invoke('find_backups').catch(() => []);
  $('#found').innerHTML = found.length ? foundList(found, 'Backups on this computer') : '';
}

function foundList(found, title) {
  return `<div class="found"><h2>${esc(title)}</h2>${found.map(f =>
    `<button type="button" data-dir="${esc(f.dir)}">${icon('folder')}<span>From a ${esc(OS[f.sourceOs] || 'computer')} <em>in ${esc(f.place)}</em></span><em>Restore</em></button>`).join('')}</div>`;
}

document.addEventListener('click', e => {
  const f = e.target.closest('.found button[data-dir]');
  if (f) openBackup(f.dataset.dir);
  if (e.target.closest('[data-home]')) home();
});

/* ---------------- backup ---------------- */

let scanItems = [];
let out = '';
let extraProjects = [];
const offCats = new Set();

$('#goBackup').addEventListener('click', () => { out = out || env.defaultOut; scan(); });

async function scan() {
  show('bChoose');
  $('#bLede').textContent = 'Looking for things to bring…';
  $('#bScanning').hidden = false;
  $('#bCats').innerHTML = '';
  $('#bOpts').hidden = $('#bBar').hidden = true;
  scanItems = [];
  const r = await runCollect('start_backup', { opts: { out, projects: extraProjects, only: [], dryRun: true, replace: false } });
  $('#bScanning').hidden = true;
  if (r.die) { $('#bLede').textContent = r.die; return; }
  scanItems = r.items;
  drawScan();
}

function drawScan() {
  const by = {};
  for (const it of scanItems) (by[it.category] = by[it.category] || []).push(it);
  const cats = CAT_ORDER.filter(c => by[c]);
  $('#bLede').textContent = cats.length
    ? `Found ${plural(scanItems.length, 'thing')} to bring. Untick what you'd rather leave behind.`
    : 'Found nothing to back up in the usual places.';
  $('#bCats').innerHTML = cats.map(c => {
    const list = by[c]; const bytes = list.reduce((a, i) => a + i.bytes, 0);
    return `<div class="cat"><label><input type="checkbox" data-cat="${c}" ${offCats.has(c) ? '' : 'checked'}><b>${CAT[c]}</b><span class="mut">${plural(list.length, 'item')} · ${size(bytes)}</span></label>
      <details><summary>What's in it</summary><ul>${list.map(i => `<li><span>${esc(i.label)}</span><span>${size(i.bytes)}</span></li>`).join('')}</ul></details></div>`;
  }).join('');
  showOut();
  $('#bProjList').textContent = extraProjects.length
    ? `Also searching ${extraProjects.join(', ')}`
    : 'Projects under Projects, code, dev, src, repos and the like are found on their own.';
  $('#bOpts').hidden = $('#bBar').hidden = !cats.length;
  totals();
}

function chosenCats() {
  return [...document.querySelectorAll('#bCats input[data-cat]')].filter(i => i.checked).map(i => i.dataset.cat);
}
function totals() {
  const cats = chosenCats();
  const bytes = scanItems.filter(i => cats.includes(i.category)).reduce((a, i) => a + i.bytes, 0);
  $('#bTotal').textContent = cats.length ? `About ${size(bytes)}` : 'Nothing chosen';
  $('#bGo').disabled = !cats.length;
}
$('#bCats').addEventListener('change', e => {
  const c = e.target.dataset.cat; if (!c) return;
  if (e.target.checked) offCats.delete(c); else offCats.add(c);
  totals();
});

$('#bOutPick').addEventListener('click', async () => {
  const d = await T.dialog.open({ directory: true, title: 'Where should the backup go?', defaultPath: env.home });
  if (!d) return;
  const st = await invoke('path_state', { path: d });
  out = st.isBackup || /migration_backup$/i.test(d) ? d : d.replace(/[\\/]$/, '') + sep() + 'migration_backup';
  showOut();
});
// Where the backup goes, and a word when that's the drive the files are on.
function showOut() {
  $('#bOut').textContent = out;
  const drive = p => ((p || '').match(/^[A-Za-z]:/) || [''])[0].toUpperCase();
  const same = env.os === 'windows' && drive(out) && drive(out) === drive(env.home);
  $('#bOutNote').hidden = !same;
  $('#bOutNote').textContent = same
    ? `That's the same drive as your files (${drive(out)}). Copy the backup to a USB drive before you reset or format this PC, or choose a USB drive here.`
    : '';
}
$('#bProjAdd').addEventListener('click', async () => {
  const d = await T.dialog.open({ directory: true, title: 'A folder with code projects in it', defaultPath: env.home });
  if (!d || extraProjects.includes(d)) return;
  if (d.includes(',')) return oops('Folders with a comma in the name can\'t be added.');
  extraProjects.push(d);
  scan();
});

$('#bGo').addEventListener('click', async () => {
  const cats = chosenCats();
  const all = cats.length === new Set(scanItems.map(i => i.category)).size;
  const st = await invoke('path_state', { path: out });
  let replace = false;
  if (!st.readable) {
    return oops(`${env.os === 'windows' ? 'Windows' : 'This computer'} won't let Migration Assistant open ${out}. Another program may have made that folder with its own permissions. Click Change… and choose another place, ideally a USB drive.`);
  }
  if (st.exists && !st.empty) {
    if (!st.isBackup) return oops(`${out} already has other files in it. Choose another place for the backup.`);
    replace = await T.dialog.ask(`There's already a backup in ${out}. Replace it with a new one?`, { title: 'Replace the old backup?', kind: 'warning', okLabel: 'Replace', cancelLabel: 'Cancel' });
    if (!replace) return;
  }
  runVisible('backup', 'start_backup', { opts: { out, projects: extraProjects, only: all ? [] : cats, dryRun: false, replace } });
});

/* ---------------- restore: pick ---------------- */

$('#goRestore').addEventListener('click', async () => {
  show('rPick');
  tab(false);
  const found = await invoke('find_backups').catch(() => []);
  $('#rFound').innerHTML = found.length ? foundList(found, 'Found these') : '';
});
function tab(net) {
  $('#tabFolder').setAttribute('aria-selected', String(!net));
  $('#tabNet').setAttribute('aria-selected', String(net));
  $('#paneFolder').hidden = net; $('#paneNet').hidden = !net;
}
$('#tabFolder').addEventListener('click', () => tab(false));
$('#tabNet').addEventListener('click', () => { tab(true); $('#nTarget').focus(); });
$('#rPickDir').addEventListener('click', async () => {
  const d = await T.dialog.open({ directory: true, title: 'Choose the migration_backup folder', defaultPath: env.home });
  if (d) openBackup(d);
});
$('#paneNet').addEventListener('submit', e => {
  e.preventDefault();
  const target = $('#nTarget').value.trim(); const remote = $('#nRemote').value.trim();
  if (!target || !remote) return oops('Enter the old computer\'s address and where the backup is on it.');
  runVisible('pull', 'start_restore', { opts: { source: { type: 'pull', target, remote }, only: [], copy: false, dryRun: false, skipVerify: false, verifyOnly: false } });
});

/* ---------------- restore: review ---------------- */

let info = null;
const offRCats = new Set();

async function openBackup(dir) {
  try { info = await invoke('read_backup', { dir }); } catch (e) { return oops(e); }
  offRCats.clear();
  show('rReview');
  $('#rTitle').textContent = `Backup from a ${OS[info.sourceOs]}`;
  const same = info.sourceOs === env.os;
  $('#rLede').textContent = `${info.dir}${info.bytes ? ' · ' + size(info.bytes) : ''}. ` +
    (same ? 'Everything goes back where it was.' : `Each thing goes where ${OS[env.os] === 'Mac' ? 'macOS' : OS[env.os].replace(' PC', '')} expects it, and settings that only work on the ${OS[info.sourceOs]} are switched off, never deleted.`);
  $('#rStarted').hidden = !info.started;
  $('#rCats').innerHTML = info.categories.map(c => `<div class="cat"><label><input type="checkbox" data-rcat="${c.key}" checked><b>${esc(c.label)}</b><span class="mut">${plural(c.count, 'item')}</span></label>
    <details><summary>What's in it</summary><ul>${c.items.map(i => `<li><span>${esc(i)}</span></li>`).join('')}</ul></details></div>`).join('');
  $('#rAppsRow').hidden = !info.hasApps;
  $('#rApps').checked = info.hasApps;
  $('#rCopy').checked = false; $('#rDry').checked = false;
  $('#rTotal').textContent = info.portabilityIssues ? `${plural(info.portabilityIssues, 'file')} may need renaming here; you'll get the list.` : '';
}
$('#rBack').addEventListener('click', () => $('#goRestore').click());
$('#rCheck').addEventListener('click', () => {
  runVisible('check', 'start_restore', { opts: { source: { type: 'folder', dir: info.dir }, only: [], copy: false, dryRun: false, skipVerify: false, verifyOnly: true } });
});

$('#rGo').addEventListener('click', () => {
  const cats = [...document.querySelectorAll('#rCats input[data-rcat]')].filter(i => i.checked).map(i => i.dataset.rcat);
  const apps = info.hasApps && $('#rApps').checked;
  const everything = cats.length === info.categories.length && (apps || !info.hasApps);
  const only = everything ? [] : [...cats, ...(apps ? ['apps'] : [])];
  if (!everything && !only.length) return oops('Choose something to restore.');
  const dry = $('#rDry').checked;
  runVisible(dry ? 'preview' : 'restore', 'start_restore', { opts: { source: { type: 'folder', dir: info.dir }, only, copy: $('#rCopy').checked, dryRun: dry, skipVerify: false, verifyOnly: false } });
});

/* ---------------- running ---------------- */

// Every event goes to the current run's handler; the Rust side runs one at a time.
let onEvent = null; let onExit = null;
listen('mma-event', e => onEvent && onEvent(e.payload));
listen('mma-exit', e => { const f = onExit; onEvent = onExit = null; if (f) f(e.payload); });

/** Run quietly and gather results (the scan). */
function runCollect(cmd, args) {
  return new Promise(resolve => {
    const r = { items: [], die: null };
    onEvent = ev => {
      if (ev.kind === 'item') r.items.push(ev);
      if (ev.kind === 'die') r.die = ev.text;
    };
    onExit = x => { if (x.code !== 0 && !r.die) r.die = 'Looking for things to bring stopped early.'; resolve(r); };
    invoke(cmd, args).catch(e => { onEvent = onExit = null; r.die = String(e); resolve(r); });
  });
}

const TITLES = { check: 'Checking the backup', backup: 'Backing up', restore: 'Restoring', preview: 'Previewing the restore', pull: 'Restoring from the old computer' };
let run = null;

function runVisible(kind, cmd, args) {
  run = { kind, results: {}, next: [], warns: [], fails: [], die: null, raw: [], said: [], lastStep: '' };
  show('run');
  $('#runTitle').textContent = TITLES[kind];
  $('#runStep').textContent = 'Starting…';
  $('#feed').innerHTML = ''; $('#raw').textContent = ''; $('#pLabel').textContent = '';
  $('#pbar').classList.add('busy'); $('#pfill').style.width = '';
  $('#runNote').textContent = kind === 'restore' ? 'Stopping is safe: running it again carries on.' : '';
  $('#cancel').disabled = false;
  onEvent = handle; onExit = finished;
  invoke(cmd, args).catch(e => { onEvent = onExit = null; run.die = String(e); finished({ code: 1, cancelled: false }); });
}

let feedQueue = []; let feedTimer = 0;
function feed(kind, text) {
  feedQueue.push(`<li class="${kind}">${kind === 'step' ? '' : icon({ ok: 'check', warn: 'warn', fail: 'x', die: 'x', info: 'check' }[kind])}<span>${esc(text)}</span></li>`);
  if (!feedTimer) feedTimer = requestAnimationFrame(flushFeed);
}
function flushFeed() {
  feedTimer = 0;
  const f = $('#feed'); f.insertAdjacentHTML('beforeend', feedQueue.join('')); feedQueue = [];
  while (f.children.length > 500) f.firstElementChild.remove();
  const m = $('main'); if (m.scrollHeight - m.scrollTop - m.clientHeight < 240) m.scrollTop = m.scrollHeight;
}

function handle(ev) {
  switch (ev.kind) {
    case 'step':
      run.lastStep = ev.text; $('#runStep').textContent = ev.text; feed('step', ev.text);
      $('#pbar').classList.add('busy'); $('#pfill').style.width = ''; $('#pLabel').textContent = '';
      break;
    case 'progress': {
      const pct = ev.total ? Math.min(100, Math.round(ev.done * 100 / ev.total)) : 0;
      $('#pbar').classList.remove('busy'); $('#pfill').style.width = pct + '%';
      $('#pbar').setAttribute('aria-valuenow', String(pct));
      $('#pLabel').textContent = `${ev.done} of ${ev.total}${ev.label ? ' · ' + ev.label : ''}`;
      break;
    }
    case 'ok': case 'info': feed(ev.kind, ev.text); if (run.said.length < 2000) run.said.push(ev.text); break;
    case 'warn': run.warns.push(ev.text); feed('warn', ev.text); break;
    case 'fail': run.fails.push(ev.text); feed('fail', ev.text); break;
    case 'die': run.die = ev.text; feed('die', ev.text); break;
    case 'next': run.next.push(ev.text); break;
    case 'result': run.results[ev.key] = ev.value; break;
    case 'raw': {
      run.raw.push(ev.text);
      if (run.raw.length > 4000) run.raw.splice(0, 1000);
      const r = $('#raw'); if (r.closest('details').open) r.textContent = run.raw.join('\n');
      break;
    }
    default: break;
  }
}
$('#run details.raw').addEventListener('toggle', e => { if (e.target.open) $('#raw').textContent = run.raw.join('\n'); });

$('#cancel').addEventListener('click', async () => {
  const msg = run.kind === 'backup'
    ? 'Stop the backup? What was copied so far stays in the backup folder, but it won\'t be complete.'
    : run.kind === 'check' ? 'Stop checking?' : 'Stop now? Everything already in place stays. Running the restore again carries on where it stopped.';
  if (!(await T.dialog.ask(msg, { title: 'Stop?', kind: 'warning', okLabel: 'Stop', cancelLabel: 'Keep going' }))) return;
  $('#cancel').disabled = true; $('#runNote').textContent = 'Stopping…';
  invoke('cancel_run');
});

function finished(x) {
  flushFeed();
  const r = run; const ok = x.code === 0 && !r.die;
  show('done');
  let state; let title; let lede;
  if (x.cancelled) {
    state = 'warn'; title = 'Stopped';
    lede = r.kind === 'backup' ? 'The backup isn\'t complete. Run it again to make a full one.' : 'Everything already in place stays. Restore again from the same folder to carry on.';
  } else if (!ok) {
    state = 'bad'; title = r.kind === 'backup' ? 'The backup didn\'t finish' : r.kind === 'check' ? 'Some files don\'t match' : 'The restore didn\'t finish';
    lede = r.die || (r.fails.length ? `${plural(r.fails.length, 'thing')} went wrong. The list is below.` : 'Something went wrong. The details are at the bottom.');
  } else if (r.kind === 'backup') {
    state = r.warns.length ? 'warn' : 'ok'; title = 'Backup ready';
    lede = `It's in ${r.results.backup || out}. On the new computer, open Migration Assistant, choose Restore, and point it at this folder. It holds your keys and passwords, so keep it private and delete it once you're done.`;
  } else if (r.kind === 'check') {
    state = 'ok'; title = 'The backup is intact'; lede = 'Every file matches the checksum taken on the old computer.';
  } else if (r.kind === 'preview') {
    state = 'ok'; title = 'Preview finished'; lede = 'Nothing was changed. This is what restoring would do.';
  } else {
    state = r.warns.length ? 'warn' : 'ok'; title = 'Restored';
    lede = r.fails.length ? `Done, with ${plural(r.fails.length, 'problem')} listed below.` : 'Everything chosen is in place. A few things may still need you; they\'re listed below.';
  }
  $('#resIcon').className = 'result ' + state;
  $('#resIcon').innerHTML = icon(state === 'ok' ? 'check' : state === 'warn' ? 'warn' : 'x');
  $('#doneTitle').textContent = title;
  $('#doneLede').textContent = lede;

  const acts = [];
  const res = r.results;
  if (res.backup) acts.push(['reveal', res.backup, env.os === 'mac' ? 'Show in Finder' : env.os === 'windows' ? 'Show in Explorer' : 'Show the folder']);
  if (res.apps) acts.push(['open', res.apps, 'Open the app install list']);
  if (res.extras) acts.push(['reveal', res.extras, 'Things that had no home here']);
  if (res.log) acts.push(['open', res.log, 'Open the log']);
  $('#doneActions').innerHTML = acts.map(([how, p, l], i) => `<button type="button" class="btn${i === 0 ? ' pri' : ''}" data-${how}="${esc(p)}">${esc(l)}</button>`).join('');

  const problems = [...r.fails.map(t => ['fail', t]), ...r.warns.map(t => ['warn', t])];
  if (env.os === 'mac' && r.raw.some(l => /Operation not permitted/.test(l))) {
    problems.unshift(['warn', 'macOS blocked access to some folders. Open System Settings › Privacy & Security › Full Disk Access, turn on Migration Assistant, then run this again.']);
  }
  $('#doneProblems').innerHTML = problems.length
    ? `<div class="list"><h2>Worth a look</h2><ul>${problems.map(([k, t]) => `<li>${k === 'fail' ? '<b>Failed:</b> ' : ''}${esc(t)}</li>`).join('')}</ul></div>` : '';
  const moves = r.kind === 'preview' ? r.said.filter(t => t.startsWith('would ')) : [];
  $('#doneNext').innerHTML = moves.length
    ? `<div class="list"><h2>${plural(moves.length, 'move')}</h2><ul>${moves.map(t => `<li>${esc(t.replace(/^would put /, ''))}</li>`).join('')}</ul></div>`
    : r.next.length
    ? `<div class="list"><h2>Still to do</h2><ol>${r.next.map(t => `<li>${esc(t)}</li>`).join('')}</ol></div>` : '';
  $('#raw2').textContent = r.raw.join('\n');
}

$('#doneActions').addEventListener('click', e => {
  const b = e.target.closest('button'); if (!b) return;
  const p = b.dataset.open || b.dataset.reveal;
  invoke(b.dataset.open ? 'open_path' : 'reveal_path', { path: p }).catch(oops);
});

/* ---------------- ssh questions ---------------- */

const askQ = [];
let asking = null;
listen('mma-askpass', e => { askQ.push(e.payload); nextAsk(); });
function nextAsk() {
  if (asking || !askQ.length) return;
  asking = askQ.shift();
  const p = asking.prompt.trim();
  const yesNo = /\(yes\/no/i.test(p);
  $('#askTitle').textContent = yesNo ? 'Is this the right computer?' : 'The old computer is asking';
  $('#askPrompt').textContent = yesNo
    ? p.replace(/Are you sure you want to continue connecting.*$/s, '').trim() + '\n\nThis is normal the first time you connect. Continue only if you\'re on your own network and this is your old computer.'
    : p;
  $('#askInput').hidden = yesNo; $('#askInput').value = '';
  $('#askYes').textContent = yesNo ? 'Connect' : 'Continue';
  $('#ask').showModal();
  if (!yesNo) $('#askInput').focus();
}
function answer(text) {
  const a = asking; asking = null; $('#ask').close();
  $('#askInput').value = '';
  invoke('askpass_answer', { id: a.id, answer: text }).catch(() => {}).finally(nextAsk);
}
$('#askForm').addEventListener('submit', e => {
  e.preventDefault();
  answer(/\(yes\/no/i.test(asking.prompt) ? 'yes' : $('#askInput').value);
});
$('#askNo').addEventListener('click', () => answer(null));
$('#ask').addEventListener('cancel', e => { e.preventDefault(); answer(null); });

/* ---------------- closing mid-run ---------------- */

listen('mma-close-requested', async () => {
  const ok = await T.dialog.ask('Something is still running. Stop it and quit? What\'s finished stays in place.', { title: 'Quit Migration Assistant?', kind: 'warning', okLabel: 'Stop and quit', cancelLabel: 'Keep going' });
  if (ok) invoke('quit');
});

/* ---------------- self-test (MMA_SMOKE=1, used by CI) ---------------- */

async function smoke() {
  try {
    if (!env.scriptsFound) throw new Error('scripts not found');
    await invoke('find_backups');
    const r = await runCollect('start_backup', { opts: { out: env.defaultOut, projects: [], only: [], dryRun: true, replace: false } });
    if (r.die) throw new Error(r.die);
    const hints = r.items.map(i => i.hint);
    for (const want of ['ssh', 'dotfiles']) if (!hints.includes(want)) throw new Error(`scan missed ${want}: ${hints.join(',')}`);
    await invoke('smoke_exit', { ok: true, detail: `${env.os} scan found ${hints.length} items` });
  } catch (e) {
    await invoke('smoke_exit', { ok: false, detail: String(e) });
  }
}

/* ---------------- start ---------------- */

(async () => {
  env = await invoke('env_info');
  $('#thisPc').textContent = `This ${OS[env.os]} · ${env.version}`;
  $('#noScripts').hidden = env.scriptsFound;
  $('#nRemote').placeholder = '/Users/you/migration_backup or C:/Users/you/migration_backup';
  if (env.smoke) return smoke();
  home();
})();
}
