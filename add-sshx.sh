#!/usr/bin/env bash
# Hero Cloud V1 panel — SSHX (browser terminal link) for every VM.
#   • VM page: "SSHX" button next to the SSH button + an SSHX card under "Quick SSH Connect"
#   • Generate / Copy / Open / New link / Stop — only the VM owner or an admin can use it
#   • "Quick SSH Connect" now shows the server address instead of "localhost"
# Backups + syntax check + live check + automatic rollback.
set -Eeuo pipefail
[[ ${EUID:-$(id -u)} -eq 0 ]] || { echo 'Run as root: sudo bash add-sshx.sh'; exit 1; }
command -v node >/dev/null 2>&1 || { echo 'node not found.'; exit 1; }
DIR="${HERO_DIR:-/opt/hero-cloud-v1}"; PORT="${HERO_PORT:-8080}"
SERVICES=(hero-cloud-vps-v2 hero-cloud)
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
cat > "$T/route.js" <<'PARTEOF'
// ============= HERO-SSHX: browser terminal link (sshx.io) for a VM — owner or admin only =============
const __sshxBusy = new Set();
const __SSHX_URL_GREP = `grep -aoE 'https://sshx[.]io/s/[A-Za-z0-9_-]+#[A-Za-z0-9_-]+' /tmp/hero-sshx/out.log 2>/dev/null | tail -n 1`;
const __SSHX_CMD_STATUS = `if pgrep -x sshx >/dev/null 2>&1; then echo RUNNING; ${__SSHX_URL_GREP}; else echo STOPPED; fi`;
const __SSHX_CMD_STOP = `pkill -x sshx >/dev/null 2>&1; pkill -f 'sshx[.]io/get' >/dev/null 2>&1; sleep 1; if pgrep -x sshx >/dev/null 2>&1; then echo STILL; else echo STOPPED; fi`;
const __SSHX_CMD_START = `mkdir -p /tmp/hero-sshx && cd /tmp/hero-sshx && : > out.log && (setsid nohup sh -c 'curl -sSf https://sshx.io/get | sh -s run' > out.log 2>&1 < /dev/null &) ; i=0; while [ $i -lt 45 ]; do L=$(${__SSHX_URL_GREP}); if [ -n "$L" ]; then echo "URL:$L"; exit 0; fi; i=$((i+1)); sleep 1; done; echo FAIL; tail -c 300 out.log 2>/dev/null`;
function __sshxLoadVm(req, res, cb) {
  const id = parseInt(req.params.vm_id, 10);
  if (!Number.isInteger(id) || id < 1) return res.status(400).json({ error: 'Invalid VM id' });
  db.get(`SELECT vm_id, owner_id, username, password, ssh_port, ssh_port_static FROM vms WHERE vm_id = ?`, [id], (err, vm) => {
    if (err) return res.status(500).json({ error: 'Database error' });
    if (!vm) return res.status(404).json({ error: 'VM not found' });
    const isAdmin = req.session.role === 'admin';
    if (!isAdmin && Number(vm.owner_id) !== Number(req.session.userId)) return res.status(403).json({ error: 'You do not have access to this VM' });
    cb(vm);
  });
}
function __sshxExec(vm, command, timeoutMs) {
  return new Promise((resolve, reject) => {
    let port = null;
    try { port = (typeof getSSHPort === 'function') ? getSSHPort(vm) : null; } catch (e) { port = null; }
    port = parseInt(port || vm.ssh_port || vm.ssh_port_static, 10);
    if (!port) return reject(new Error('This VM has no SSH port'));
    const conn = new Client();
    let out = '', done = false, timer = null;
    const finish = (fn, v) => { if (done) return; done = true; clearTimeout(timer); try { conn.end(); } catch (e) {} fn(v); };
    timer = setTimeout(() => finish(reject, new Error('Timed out waiting for the VM')), timeoutMs || 60000);
    conn.on('ready', () => {
      conn.exec(command, (err, stream) => {
        if (err) return finish(reject, err);
        const add = (d) => { out += d.toString(); if (out.length > 20000) out = out.slice(-20000); };
        stream.on('data', add); stream.stderr.on('data', add);
        stream.on('close', (code) => finish(resolve, { code, out }));
      });
    });
    conn.on('keyboard-interactive', (n, i, l, prompts, fin) => fin(prompts.map(() => vm.password || '')));
    conn.on('error', () => finish(reject, new Error('Could not log in to the VM over SSH. Is it running and fully booted?')));
    conn.connect({ host: '127.0.0.1', port, username: vm.username || 'root', password: vm.password || '', tryKeyboard: true, readyTimeout: 10000 });
  });
}
function __sshxParse(out) {
  const lines = String(out).split('\n').map(s => s.trim()).filter(Boolean);
  const running = lines[0] === 'RUNNING';
  const url = running ? (lines.find(l => /^https:\/\/sshx\.io\/s\/[A-Za-z0-9_-]+#[A-Za-z0-9_-]+$/.test(l)) || null) : null;
  return { running, url };
}
app.get('/api/vms/:vm_id/sshx', checkAuth, (req, res) => {
  __sshxLoadVm(req, res, async (vm) => {
    try { const r = await __sshxExec(vm, __SSHX_CMD_STATUS, 20000); res.json(Object.assign({ success: true }, __sshxParse(r.out))); }
    catch (e) { res.status(502).json({ error: e.message }); }
  });
});
app.post('/api/vms/:vm_id/sshx', checkAuth, (req, res) => {
  __sshxLoadVm(req, res, async (vm) => {
    if (__sshxBusy.has(vm.vm_id)) return res.status(429).json({ error: 'SSHX is already being set up for this VM' });
    __sshxBusy.add(vm.vm_id);
    try {
      const fresh = !!(req.body && req.body.fresh);
      if (!fresh) {
        const st = __sshxParse((await __sshxExec(vm, __SSHX_CMD_STATUS, 20000)).out);
        if (st.running && st.url) return res.json({ success: true, running: true, url: st.url });
      }
      await __sshxExec(vm, __SSHX_CMD_STOP, 20000);
      const r = await __sshxExec(vm, __SSHX_CMD_START, 75000);
      const m = r.out.match(/URL:(https:\/\/sshx\.io\/s\/[A-Za-z0-9_-]+#[A-Za-z0-9_-]+)/);
      if (!m) return res.status(502).json({ error: 'SSHX did not start. The VM needs internet access and curl installed.' });
      res.json({ success: true, running: true, url: m[1] });   // the link is a secret: never written to the log
    } catch (e) { res.status(502).json({ error: e.message }); }
    finally { __sshxBusy.delete(vm.vm_id); }
  });
});
app.delete('/api/vms/:vm_id/sshx', checkAuth, (req, res) => {
  __sshxLoadVm(req, res, async (vm) => {
    try { const r = await __sshxExec(vm, __SSHX_CMD_STOP, 20000); res.json({ success: true, running: false, stopped: /STOPPED/.test(r.out) }); }
    catch (e) { res.status(502).json({ error: e.message }); }
  });
});
// ============= /HERO-SSHX =============
PARTEOF
cat > "$T/card.html" <<'PARTEOF'
          <!-- HERO-SSHX card -->
          <div id="heroSshxCard" style="margin-top: 20px; padding: 16px; background: linear-gradient(135deg, rgba(16, 185, 129, 0.08), rgba(6, 182, 212, 0.03)); border: 1px solid rgba(16, 185, 129, 0.25); border-radius: 12px;">
            <div style="font-size: 11px; color: var(--text-muted); margin-bottom: 10px; text-transform: uppercase; letter-spacing: 0.8px;">SSHX &middot; Web Terminal Link</div>
            <div id="heroSshxBody" style="font-size: 12px; color: var(--text-muted); margin-bottom: 12px;">Generate a browser-terminal link for this VM (the VM must be running and have internet access).</div>
            <div id="heroSshxUrlRow" style="display: none; align-items: center; justify-content: space-between; gap: 10px; padding: 12px 14px; margin-bottom: 12px; border-radius: 10px; background: rgba(0, 0, 0, 0.35); font-family: monospace; font-size: 12px; word-break: break-all;">
              <span id="heroSshxUrl"></span>
              <button class="btn btn-ghost btn-sm" onclick="heroSshxCopy()">Copy</button>
            </div>
            <div style="display: flex; gap: 8px; flex-wrap: wrap;">
              <button class="btn btn-primary btn-sm" id="heroSshxGen" onclick="heroSshxGenerate(false)">Generate SSHX link</button>
              <a class="btn btn-ghost btn-sm" id="heroSshxOpen" target="_blank" rel="noopener noreferrer" style="display: none;">Open</a>
              <button class="btn btn-ghost btn-sm" id="heroSshxRegen" onclick="heroSshxGenerate(true)" style="display: none;">New link</button>
              <button class="btn btn-ghost btn-sm" id="heroSshxStop" onclick="heroSshxStop()" style="display: none;">Stop SSHX</button>
            </div>
          </div>
PARTEOF
cat > "$T/client.js" <<'PARTEOF'
/* ===== HERO-SSHX (client) ===== */
var __heroSshxUrl = '';
function heroSshxEl(id) { return document.getElementById(id); }
function heroSshxApply(d) {
  var running = !!(d && d.running && d.url);
  __heroSshxUrl = running ? d.url : '';
  if (!heroSshxEl('heroSshxCard')) return;
  heroSshxEl('heroSshxUrlRow').style.display = running ? 'flex' : 'none';
  heroSshxEl('heroSshxUrl').textContent = __heroSshxUrl;
  var open = heroSshxEl('heroSshxOpen');
  if (running) { open.href = __heroSshxUrl; open.style.display = 'inline-flex'; } else { open.removeAttribute('href'); open.style.display = 'none'; }
  heroSshxEl('heroSshxRegen').style.display = running ? 'inline-flex' : 'none';
  heroSshxEl('heroSshxStop').style.display = running ? 'inline-flex' : 'none';
  heroSshxEl('heroSshxGen').style.display = running ? 'none' : 'inline-flex';
  heroSshxEl('heroSshxBody').textContent = running
    ? 'SSHX is running. Anyone who has this link can use the terminal of this VM, so share it only with people you trust.'
    : 'Generate a browser-terminal link for this VM (the VM must be running and have internet access).';
}
async function heroSshxCall(method, body) {
  var opts = { method: method, headers: {} };
  if (body) { opts.headers['Content-Type'] = 'application/json'; opts.body = JSON.stringify(body); }
  var r = await fetch('/api/vms/' + vmId + '/sshx', opts);
  var d = {};
  try { d = await r.json(); } catch (e) {}
  if (!r.ok) throw new Error(d.error || ('Request failed (' + r.status + ')'));
  return d;
}
async function heroSshxGenerate(fresh) {
  var b = heroSshxEl(fresh ? 'heroSshxRegen' : 'heroSshxGen');
  var old = b ? b.textContent : '';
  if (b) { b.disabled = true; b.textContent = 'Starting SSHX... (up to 1 min)'; }
  try {
    var d = await heroSshxCall('POST', { fresh: !!fresh });
    heroSshxApply(d);
    showToast('SSHX link is ready', 'success');
  } catch (e) { showToast(e.message, 'error'); }
  finally { if (b) { b.disabled = false; b.textContent = old; } }
}
async function heroSshxStop() {
  if (!confirm('Stop SSHX? The current link will stop working.')) return;
  try { await heroSshxCall('DELETE'); heroSshxApply({ running: false }); showToast('SSHX stopped', 'success'); }
  catch (e) { showToast(e.message, 'error'); }
}
function heroSshxCopy() {
  if (!__heroSshxUrl) return;
  navigator.clipboard.writeText(__heroSshxUrl).then(function () { showToast('SSHX link copied to clipboard', 'success'); });
}
function heroSshxTop(ev) {
  if (ev && ev.preventDefault) ev.preventDefault();
  var card = heroSshxEl('heroSshxCard');
  if (card && card.scrollIntoView) card.scrollIntoView({ behavior: 'smooth', block: 'center' });
  if (!__heroSshxUrl) heroSshxGenerate(false);
}
(function heroSshxBoot() {
  var pending = false;
  function tick() {
    pending = false;
    var card = heroSshxEl('heroSshxCard');
    if (card && !card.getAttribute('data-hero-init')) {
      card.setAttribute('data-hero-init', '1');
      heroSshxCall('GET').then(heroSshxApply).catch(function () {});
    }
    if (!document.querySelector('[data-hero-sshx-top]')) {
      var els = document.querySelectorAll('a, button'), ref = null, i;
      for (i = 0; i < els.length; i++) {
        if ((els[i].textContent || '').trim() === 'SSH' && !els[i].closest('#heroSshxCard')) { ref = els[i]; break; }
      }
      if (ref) {
        var c = ref.cloneNode(true);
        c.setAttribute('data-hero-sshx-top', '1');
        c.removeAttribute('href'); c.removeAttribute('id');
        if (c.tagName === 'BUTTON') c.setAttribute('type', 'button');
        c.setAttribute('onclick', 'heroSshxTop(event)');
        c.style.cursor = 'pointer';
        var w = document.createTreeWalker(c, NodeFilter.SHOW_TEXT, null), n;
        while ((n = w.nextNode())) { if (n.nodeValue.trim() === 'SSH') { n.nodeValue = n.nodeValue.replace('SSH', 'SSHX'); break; } }
        ref.insertAdjacentElement('afterend', c);
      }
    }
  }
  function schedule() { if (!pending) { pending = true; setTimeout(tick, 60); } }
  function start() { new MutationObserver(schedule).observe(document.documentElement, { childList: true, subtree: true }); schedule(); }
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', start); else start();
})();
/* ===== /HERO-SSHX (client) ===== */
PARTEOF
cat > "$T/patch.js" <<'PARTEOF'
const fs = require('fs');
const [, , dir, routeF, cardF, clientF] = process.argv;
const read = (f) => fs.readFileSync(f, 'utf8');
const route = read(routeF), card = read(cardF), client = read(clientF);
const log = [];
// ---- app.js ----
const appFile = dir + '/app.js';
let app = read(appFile);
if (!app.includes('HERO-SSHX: browser terminal')) {
  const anchor = "app.post('/api/vms/:vm_id/start', checkAuth";
  if (!app.includes(anchor)) { console.error('start-VM route not found in ' + appFile); process.exit(2); }
  app = app.replace(anchor, () => route + '\n' + anchor);
  fs.writeFileSync(appFile, app); log.push('app.js');
}
// ---- the two VM detail pages ----
for (const rel of ['views/users/vm-detail.ejs', 'views/admin/vm-detail.ejs']) {
  const f = dir + '/' + rel;
  if (!fs.existsSync(f)) { log.push(rel + ': missing (skipped)'); continue; }
  let s = read(f);
  if (s.includes('HERO-SSHX')) { log.push(rel + ': already patched'); continue; }
  const cardAnchor = '<!-- ISO Management Section -->';
  const jsAnchor = 'function copySSH() {';
  if (!s.includes(cardAnchor) || !s.includes(jsAnchor)) { log.push(rel + ': layout differs (skipped)'); continue; }
  s = s.replace(cardAnchor, () => card + '          ' + cardAnchor);
  s = s.replace(jsAnchor, () => client + '\n' + jsAnchor);
  // Quick SSH Connect must show the server address, not "localhost"
  s = s.replace("@localhost -p", () => "@${escHtml(location.hostname)} -p");
  fs.writeFileSync(f, s); log.push(rel);
}
console.log('patched: ' + log.join(', '));
PARTEOF

[[ -f "$DIR/app.js" ]] || { echo "✗ $DIR/app.js not found."; exit 1; }
echo '⚡ Hero Cloud — SSHX'
declare -a was_active=(); for s in "${SERVICES[@]}"; do systemctl is-active --quiet "$s" 2>/dev/null && was_active+=("$s") || true; done
stamp="$(date +%s)"; declare -a files=(app.js views/users/vm-detail.ejs views/admin/vm-detail.ejs)
for f in "${files[@]}"; do [[ -f "$DIR/$f" ]] && cp -a "$DIR/$f" "$DIR/$f.bak-sshx-$stamp"; done
rollback(){
  for f in "${files[@]}"; do [[ -f "$DIR/$f.bak-sshx-$stamp" ]] && cp -a "$DIR/$f.bak-sshx-$stamp" "$DIR/$f"; done
  for s in "${was_active[@]}"; do systemctl restart "$s" || true; done
  echo '  Rolled back to the previous files.'
}
if ! { res="$(node "$T/patch.js" "$DIR" "$T/route.js" "$T/card.html" "$T/client.js")" && node --check "$DIR/app.js"; }; then echo '  ✗ patch failed'; rollback; exit 1; fi
echo "  ✓ $res"
for s in "${was_active[@]}"; do systemctl restart "$s" || true; done
sleep 4
for s in "${was_active[@]}"; do systemctl is-active --quiet "$s" || { echo "  ✗ $s did not start"; rollback; echo "  Send me: journalctl -u $s -n 30 --no-pager"; exit 1; }; done
lc="$(curl -s -o /dev/null -w '%{http_code}' -m 6 "http://127.0.0.1:$PORT/login" || true)"
echo "  /login → HTTP $lc"
if [[ "$lc" =~ ^[0-9]+$ && "$lc" != 000 && "$lc" != 200 ]]; then echo '  ✗ the panel does not answer normally; rolling back'; rollback; exit 1; fi
echo '✓ Done. Open a VM page and hard-refresh: SSHX button at the top, SSHX card under "Quick SSH Connect".'
echo '  Needs: the VM running, internet inside the VM, curl in the VM, and the VM login stored in the panel.'
echo "  Undo: restore the *.bak-sshx-$stamp files in $DIR and $DIR/views/*/"
