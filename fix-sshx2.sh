#!/usr/bin/env bash
# Hero Cloud V1 panel — SSHX fix #2 (finds the VM's SSH port in every place the panel may keep it):
#  • "Could not log in to the VM over SSH": the panel now reads the VM's REAL SSH port from its running QEMU process
#    and shows the exact reason (port unreachable / password rejected) instead of a generic message.
#  • Fixes the earlier port fix, which moved any VM saved on a host port below 1024 (e.g. 697) to another port.
#  • Never connects to host port 22 (the server's own SSH) or to a port that belongs to another VM.
# Backups + syntax check + live check + automatic rollback.
set -Eeuo pipefail
[[ ${EUID:-$(id -u)} -eq 0 ]] || { echo 'Run as root: sudo bash fix-sshx2.sh'; exit 1; }
command -v node >/dev/null 2>&1 || { echo 'node not found.'; exit 1; }
DIR="${HERO_DIR:-/opt/hero-cloud-v1}"; PORT="${HERO_PORT:-8080}"
SERVICES=(hero-cloud-vps-v2 hero-cloud)
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
cat > "$T/route3.js" <<'PARTEOF'
// ============= HERO-SSHX: browser terminal link (sshx.io) for a VM — owner or admin only [v3] =============
const __sshxBusy = new Set();
const __SSHX_URL_GREP = `grep -aoE 'https://sshx[.]io/s/[A-Za-z0-9_-]+#[A-Za-z0-9_-]+' /tmp/hero-sshx/out.log 2>/dev/null | tail -n 1`;
const __SSHX_CMD_STATUS = `if pgrep -x sshx >/dev/null 2>&1; then echo RUNNING; ${__SSHX_URL_GREP}; else echo STOPPED; fi`;
const __SSHX_CMD_STOP = `pkill -x sshx >/dev/null 2>&1; pkill -f 'sshx[.]io/get' >/dev/null 2>&1; sleep 1; if pgrep -x sshx >/dev/null 2>&1; then echo STILL; else echo STOPPED; fi`;
const __SSHX_CMD_START = `mkdir -p /tmp/hero-sshx && cd /tmp/hero-sshx && : > out.log && (setsid nohup sh -c 'curl -sSf https://sshx.io/get | sh -s run' > out.log 2>&1 < /dev/null &) ; i=0; while [ $i -lt 45 ]; do L=$(${__SSHX_URL_GREP}); if [ -n "$L" ]; then echo "URL:$L"; exit 0; fi; i=$((i+1)); sleep 1; done; echo FAIL; tail -c 300 out.log 2>/dev/null`;
function __sshxLoadVm(req, res, cb) {
  const id = parseInt(req.params.vm_id, 10);
  if (!Number.isInteger(id) || id < 1) return res.status(400).json({ error: 'Invalid VM id' });
  db.get(`SELECT * FROM vms WHERE vm_id = ?`, [id], (err, vm) => {
    if (err) return res.status(500).json({ error: 'Database error' });
    if (!vm) return res.status(404).json({ error: 'VM not found' });
    const isAdmin = req.session.role === 'admin';
    if (!isAdmin && Number(vm.owner_id) !== Number(req.session.userId)) return res.status(403).json({ error: 'You do not have access to this VM' });
    db.all(`SELECT ssh_port, ssh_port_static FROM vms WHERE vm_id != ?`, [id], (e2, rows) => {
      const set = new Set();
      (rows || []).forEach(r => { [r.ssh_port, r.ssh_port_static].forEach(p => { p = Number(p); if (p > 22) set.add(p); }); });
      vm.__otherPorts = set;
      cb(vm);
    });
  });
}
// The port QEMU is really forwarding to this VM's SSH right now (read from the running process; no side effects).
function __sshxRealPort(vm) {
  try {
    const out = require('child_process').execSync('pgrep -af qemu-system || true', { encoding: 'utf8', timeout: 4000, shell: '/bin/bash' });
    const needles = [];
    [vm.disk_file, vm.seed_file].forEach(f => { if (f) { const b = path.basename(String(f)); if (b.length > 3) needles.push(b); } });
    const idRe = new RegExp('vm-' + vm.vm_id + '[-.]');
    for (const l of out.split('\n')) {
      if (!(idRe.test(l) || needles.some(n => l.indexOf(n) !== -1))) continue;
      const m = l.match(/hostfwd=tcp::(\d+)-:22(?![0-9])/);
      if (m) return parseInt(m[1], 10);
    }
  } catch (e) {}
  return null;
}
function __sshxCandidatePorts(vm) {
  const list = [];
  const other = vm.__otherPorts || new Set();
  const add = (p) => { p = parseInt(p, 10); if (Number.isInteger(p) && p > 22 && p < 65536 && !other.has(p) && !list.includes(p)) list.push(p); };
  const real = __sshxRealPort(vm);
  if (real) { add(real); return list; }            // the VM's own QEMU tells us the exact port: use only that
  add(vm.ssh_port); add(vm.ssh_port_static);       // the ports the panel has saved for this VM
  try { if (typeof getSSHPort === 'function') add(getSSHPort(vm)); } catch (e) {}   // the port the panel itself uses when it starts the VM
  try { const m = JSON.parse(require('fs').readFileSync(path.join(__dirname, 'hero-ssh-ports.json'), 'utf8')); add(m[String(vm.vm_id)]); } catch (e) {}
  return list;                                     // port 22 (the host's own SSH) is never used
}
function __sshxExecOn(vm, port, command, timeoutMs) {
  return new Promise((resolve, reject) => {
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
    conn.on('error', (e) => {
      const err = new Error((e && e.message) || 'SSH error');
      err.sshxAuth = !!(e && (/authentication/i.test(String(e.level || '')) || /authentication methods failed/i.test(String(e.message || ''))));
      finish(reject, err);
    });
    conn.connect({ host: '127.0.0.1', port, username: vm.username || 'root', password: vm.password || '', tryKeyboard: true, readyTimeout: 8000 });
  });
}
async function __sshxExec(vm, command, timeoutMs) {
  const ports = __sshxCandidatePorts(vm);
  if (!ports.length) throw new Error(`No usable SSH port found for this VM (saved: ${vm.ssh_port || '-'} / ${vm.ssh_port_static || '-'}; its QEMU process was not detected). Stop and Start the VM once, then try again.`);
  let auth = null, last = null;
  for (const port of ports) {
    try { return await __sshxExecOn(vm, port, command, timeoutMs); }
    catch (e) { if (e && e.sshxAuth) { auth = port; break; } last = e; }
  }
  if (auth) throw new Error(`The VM answered on SSH port ${auth}, but the login was rejected. The password saved in the panel may not match the VM's real password, or password login is turned off inside the VM.`);
  throw new Error(`Could not reach SSH inside the VM (tried port${ports.length > 1 ? 's' : ''} ${ports.join(', ')})${last && last.message ? ': ' + last.message : ''}. Check that the VM is running and has finished booting.`);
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
cat > "$T/fixpatch.js" <<'PARTEOF'
const fs = require('fs');
const [, , dir, routeF] = process.argv;
const route = fs.readFileSync(routeF, 'utf8');
const log = [];
// 1) the earlier port fix treated every host port below 1024 as unusable (e.g. a VM saved on 697 was silently moved to 2216)
for (const f of [dir + '/app.js', dir + '/panel/app.js']) {
  if (!fs.existsSync(f)) continue;
  let s = fs.readFileSync(f, 'utf8');
  if (!s.includes('__hcSafeSSHPort')) continue;
  const before = s;
  s = s.split('p >= 1024 && __hcOwnedByVm(p, id)').join('p >= 23 && __hcOwnedByVm(p, id)');
  s = s.split('mapped >= 1024 && __hcOwnedByVm(mapped, id)').join('mapped >= 23 && __hcOwnedByVm(mapped, id)');
  s = s.split('x >= 1024 && x <= 65535').join('x >= 23 && x <= 65535');
  if (s !== before) { fs.writeFileSync(f, s); log.push('port rule relaxed in ' + f.replace(dir + '/', '')); }
}
// 2) SSHX route v2 (real port detection, exact error reasons, never port 22)
const appFile = dir + '/app.js';
let app = fs.readFileSync(appFile, 'utf8');
const startMark = '// ============= HERO-SSHX: browser terminal';
const endMark = '// ============= /HERO-SSHX =============';
const a = app.indexOf(startMark), b = app.indexOf(endMark);
if (a < 0 || b < 0) { console.error('SSHX block not found — run add-sshx.sh first'); process.exit(2); }
const current = app.slice(a, b + endMark.length);
if (current.includes('[v3]')) { log.push('SSHX route already v3'); }
else { app = app.slice(0, a) + route.trimEnd() + app.slice(b + endMark.length); fs.writeFileSync(appFile, app); log.push('SSHX route upgraded to v3'); }
console.log(log.join('; ') || 'nothing to do');
PARTEOF

[[ -f "$DIR/app.js" ]] || { echo "✗ $DIR/app.js not found."; exit 1; }
echo '⚡ Hero Cloud — SSHX fix #2'
declare -a was_active=(); for s in "${SERVICES[@]}"; do systemctl is-active --quiet "$s" 2>/dev/null && was_active+=("$s") || true; done
stamp="$(date +%s)"; declare -a files=(app.js panel/app.js)
for f in "${files[@]}"; do [[ -f "$DIR/$f" ]] && cp -a "$DIR/$f" "$DIR/$f.bak-sshxfix2-$stamp"; done
rollback(){
  for f in "${files[@]}"; do [[ -f "$DIR/$f.bak-sshxfix2-$stamp" ]] && cp -a "$DIR/$f.bak-sshxfix2-$stamp" "$DIR/$f"; done
  for s in "${was_active[@]}"; do systemctl restart "$s" || true; done
  echo '  Rolled back to the previous files.'
}
if ! { res="$(node "$T/fixpatch.js" "$DIR" "$T/route3.js")" && node --check "$DIR/app.js" && { [[ ! -f "$DIR/panel/app.js" ]] || node --check "$DIR/panel/app.js"; }; }; then echo '  ✗ patch failed'; rollback; exit 1; fi
echo "  ✓ $res"
for s in "${was_active[@]}"; do systemctl restart "$s" || true; done
sleep 4
for s in "${was_active[@]}"; do systemctl is-active --quiet "$s" || { echo "  ✗ $s did not start"; rollback; echo "  Send me: journalctl -u $s -n 30 --no-pager"; exit 1; }; done
lc="$(curl -s -o /dev/null -w '%{http_code}' -m 6 "http://127.0.0.1:$PORT/login" || true)"
echo "  /login → HTTP $lc"
if [[ "$lc" =~ ^[0-9]+$ && "$lc" != 000 && "$lc" != 200 ]]; then echo '  ✗ the panel does not answer normally; rolling back'; rollback; exit 1; fi
echo '✓ Done.'
echo '  1) Reload the VM page and press "Generate SSHX link" — if it still fails, the message now names the exact reason.'
echo '  2) For a VM that was moved to another port earlier: Stop → Start it once, so the panel port and the real port match again.'
echo "  Undo: restore the *.bak-sshxfix2-$stamp files in $DIR"
