#!/usr/bin/env bash
# Hero Cloud V1 panel — adds a REGISTER system under the login card:
# Username, Email, Password, Confirm Password → account is created and the user is logged in directly.
# New accounts are always role "user" (never admin). Safe: backups, syntax check, automatic rollback.
set -Eeuo pipefail
[[ ${EUID:-$(id -u)} -eq 0 ]] || { echo 'Run as root: sudo bash add-register.sh'; exit 1; }
command -v node >/dev/null 2>&1 || { echo 'node not found.'; exit 1; }
DIRS=("${HERO_DIR1:-/opt/hero-cloud-v1}" "${HERO_DIR2:-/opt/hero-cloud-v1/panel}")
SERVICES=(hero-cloud-vps-v2 hero-cloud)
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT

cat > "$T/route.js" <<'JSEOF'
// ============= HERO-REGISTER: public sign-up (new accounts are ALWAYS role "user") =============
const __regHits = new Map();
let __regGlobal = [];
function __regClientIp(req) {
  const xf = String(req.headers['x-forwarded-for'] || '').split(',')[0].trim();
  return String(req.headers['cf-connecting-ip'] || xf || req.ip || (req.socket && req.socket.remoteAddress) || 'unknown');
}
// per-IP: 5 sign-ups / hour, whole panel: 40 sign-ups / hour (the global cap cannot be bypassed by spoofing headers)
function __regAllowed(ip) {
  const now = Date.now(), win = 60 * 60 * 1000;
  __regGlobal = __regGlobal.filter(t => now - t < win);
  const arr = (__regHits.get(ip) || []).filter(t => now - t < win);
  if (__regGlobal.length >= 40 || arr.length >= 5) { __regHits.set(ip, arr); return false; }
  arr.push(now); __regGlobal.push(now); __regHits.set(ip, arr);
  if (__regHits.size > 5000) __regHits.clear();
  return true;
}
// Kill switch: `touch /opt/hero-cloud-v1/registration.disabled` closes sign-up, `rm` opens it again (or set HERO_REGISTER=0).
function __regClosed() {
  try { return process.env.HERO_REGISTER === '0' || fs.existsSync(path.join(__dirname, 'registration.disabled')); } catch (e) { return false; }
}
app.get('/api/register/status', (req, res) => { res.json({ open: !__regClosed() }); });
app.post('/api/register', (req, res) => {
  if (__regClosed()) return res.status(403).json({ error: 'Registration is currently closed' });
  const b = req.body || {};
  const username = String(b.username || '').trim();
  const email = String(b.email || '').trim().toLowerCase();
  const password = String(b.password || '');
  const confirm = String(b.confirm_password || '');
  if (!/^[A-Za-z0-9_.-]{3,30}$/.test(username)) return res.status(400).json({ error: 'Username must be 3-30 characters: letters, numbers, . _ -' });
  if (email.length > 120 || !/^[^@\s]+@[^@\s]+\.[^@\s]{2,}$/.test(email)) return res.status(400).json({ error: 'Please enter a valid email address' });
  if (password.length < 8) return res.status(400).json({ error: 'Password must be at least 8 characters' });
  if (Buffer.byteLength(password) > 72) return res.status(400).json({ error: 'Password is too long (max 72 bytes)' });
  if (password !== confirm) return res.status(400).json({ error: 'Passwords do not match' });
  if (!__regAllowed(__regClientIp(req))) return res.status(429).json({ error: 'Too many sign-ups from this network. Please try again later.' });
  db.get(`SELECT username, email FROM users WHERE lower(username) = lower(?) OR lower(email) = ? LIMIT 1`, [username, email], (err, row) => {
    if (err) { console.error('[Register Error]', err); return res.status(500).json({ error: 'Could not create the account' }); }
    if (row) {
      return res.status(409).json({ error: String(row.username).toLowerCase() === username.toLowerCase() ? 'Username is already taken' : 'Email is already registered' });
    }
    const hashed = bcrypt.hashSync(password, 10);
    db.run(`INSERT INTO users (username, password, email, full_name, role, is_active) VALUES (?, ?, ?, NULL, 'user', 1)`, [username, hashed, email], function (err2) {
      if (err2) {
        if (String(err2.message).includes('UNIQUE constraint failed')) return res.status(409).json({ error: 'Username is already taken' });
        console.error('[Register Error]', err2); return res.status(500).json({ error: 'Could not create the account' });
      }
      const uid = this.lastID;
      db.run(`UPDATE users SET last_login = CURRENT_TIMESTAMP WHERE id = ?`, [uid], () => {});
      // new session id => direct login without session-fixation risk
      req.session.regenerate((e) => {
        if (e) return res.status(500).json({ error: 'Account created, please sign in' });
        req.session.userId = uid; req.session.username = username; req.session.role = 'user';
        console.log(`[Register] New user ${uid} (${username}) registered and logged in`);
        res.json({ success: true, user: { id: uid, username, role: 'user' } });
      });
    });
  });
});
// ============= /HERO-REGISTER =============
JSEOF
cat > "$T/card.html" <<'HTMLEOF'
    </div><!-- /login-card -->
    <!-- HERO-REGISTER card -->
    <div class="login-card" id="registerCard" style="margin-top: 20px;">
      <div class="login-card-header">
        <div>
          <div class="login-title">Create Account</div>
          <div class="login-subtitle">Register and get instant access to your panel</div>
        </div>
        <div class="login-logo-inside">
          <div class="login-logo-icon" style="display: flex; align-items: center; justify-content: center;">
            <img src="<%= siteLogo %>" style="width: 48px; height: 48px; object-fit: contain; border-radius: 8px;" alt="Hero Cloud V1 Logo">
          </div>
        </div>
      </div>
      <div id="registerAlert" style="display:none; margin-bottom: 16px;"></div>
      <form id="registerForm" onsubmit="handleRegister(event)" novalidate>
        <div class="form-group">
          <label class="form-label" for="regUsername">
            <svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" style="display:inline;"><path d="M20 21v-2a4 4 0 00-4-4H8a4 4 0 00-4 4v2"></path><circle cx="12" cy="7" r="4"></circle></svg>
            Username
          </label>
          <input type="text" id="regUsername" class="form-control" placeholder="Choose a username" autocomplete="username" maxlength="30" required>
        </div>
        <div class="form-group">
          <label class="form-label" for="regEmail">
            <svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" style="display:inline;"><rect x="2" y="4" width="20" height="16" rx="2"></rect><path d="M22 7l-10 6L2 7"></path></svg>
            Email
          </label>
          <input type="email" id="regEmail" class="form-control" placeholder="Enter your email" autocomplete="email" maxlength="120" required>
        </div>
        <div class="form-group">
          <label class="form-label" for="regPassword">
            <svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" style="display:inline;"><rect x="3" y="11" width="18" height="11" rx="2" ry="2"></rect><path d="M7 11V7a5 5 0 0110 0v4"></path></svg>
            Password
          </label>
          <div class="pw-wrapper">
            <input type="password" id="regPassword" class="form-control" placeholder="Create a password (min 8 characters)" autocomplete="new-password" required>
            <button type="button" class="login-form-icon-toggle" onclick="toggleRegPw()" id="regPwToggle" aria-label="Toggle password">👁️</button>
          </div>
        </div>
        <div class="form-group">
          <label class="form-label" for="regConfirm">
            <svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" style="display:inline;"><rect x="3" y="11" width="18" height="11" rx="2" ry="2"></rect><path d="M7 11V7a5 5 0 0110 0v4"></path></svg>
            Confirm Password
          </label>
          <input type="password" id="regConfirm" class="form-control" placeholder="Re-enter your password" autocomplete="new-password" required>
        </div>
        <button type="submit" class="btn btn-primary w-100 btn-lg" id="registerBtn">
          <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M16 21v-2a4 4 0 00-4-4H5a4 4 0 00-4 4v2"></path><circle cx="8.5" cy="7" r="4"></circle><line x1="20" y1="8" x2="20" y2="14"></line><line x1="23" y1="11" x2="17" y2="11"></line></svg>
          Create Account
        </button>
      </form>
      <div class="login-footer">
        Hero Cloud V1
      </div>
    </div><!-- /registerCard -->
HTMLEOF
cat > "$T/script.html" <<'HTMLEOF'
<!-- HERO-REGISTER script -->
<script>
function toggleRegPw() {
  const a = document.getElementById('regPassword'), b = document.getElementById('regConfirm'), t = document.getElementById('regPwToggle');
  const show = a.type === 'password';
  a.type = b.type = show ? 'text' : 'password';
  t.textContent = show ? '🙈' : '👁️';
}
function showRegAlert(message, type) {
  const el = document.getElementById('registerAlert');
  const icons = { error: '❌', success: '✅' };
  el.className = 'alert alert-' + type;
  el.textContent = '';
  const i = document.createElement('span'); i.className = 'alert-icon'; i.textContent = icons[type] || '';
  const m = document.createElement('span'); m.textContent = message;
  el.appendChild(i); el.appendChild(m);
  el.style.display = 'flex';
}
const REG_BTN_HTML = document.getElementById('registerBtn') ? document.getElementById('registerBtn').innerHTML : '';
async function handleRegister(e) {
  e.preventDefault();
  const username = document.getElementById('regUsername').value.trim();
  const email = document.getElementById('regEmail').value.trim();
  const password = document.getElementById('regPassword').value;
  const confirm_password = document.getElementById('regConfirm').value;
  const btn = document.getElementById('registerBtn');
  const card = document.getElementById('registerCard');
  const fail = (msg) => {
    card.classList.add('shake'); setTimeout(() => card.classList.remove('shake'), 400);
    showRegAlert(msg, 'error');
    btn.disabled = false; btn.innerHTML = REG_BTN_HTML;
  };
  if (!username || !email || !password || !confirm_password) return fail('Please fill in all fields');
  if (!/^[A-Za-z0-9_.-]{3,30}$/.test(username)) return fail('Username must be 3-30 characters: letters, numbers, . _ -');
  if (!/^[^@\s]+@[^@\s]+\.[^@\s]{2,}$/.test(email)) return fail('Please enter a valid email address');
  if (password.length < 8) return fail('Password must be at least 8 characters');
  if (password !== confirm_password) return fail('Passwords do not match');
  btn.disabled = true; btn.textContent = 'Creating account...';
  document.getElementById('registerAlert').style.display = 'none';
  try {
    const res = await fetch('/api/register', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ username, email, password, confirm_password })
    });
    const data = await res.json().catch(() => ({}));
    if (res.ok && data.success) {
      btn.textContent = '✅ Account created! Logging you in...';
      btn.style.background = 'var(--gradient-green)';
      setTimeout(() => { window.location.href = '/dashboard'; }, 700);
    } else {
      fail(data.error || 'Could not create the account');
    }
  } catch (err) {
    fail('Connection error. Please try again.');
  }
}
// hide the card when the admin has closed registration
fetch('/api/register/status').then(r => r.json()).then(s => {
  if (s && s.open === false) { const c = document.getElementById('registerCard'); if (c) c.style.display = 'none'; }
}).catch(() => {});
</script>
HTMLEOF

cat > "$T/patch.js" <<'JSEOF'
const fs = require('fs');
const [, , dir, routeF, cardF, scriptF] = process.argv;
const read = (f) => fs.readFileSync(f, 'utf8');
const route = read(routeF), card = read(cardF), script = read(scriptF);
let changed = 0;
const appFile = dir + '/app.js';
let app = read(appFile);
if (!app.includes('HERO-REGISTER')) {
  const anchor = "app.post('/api/login', (req, res) => {";
  if (!app.includes(anchor)) { console.error('login route not found in ' + appFile); process.exit(2); }
  app = app.replace(anchor, () => route + '\n' + anchor);
  fs.writeFileSync(appFile, app); changed++;
}
const ejsFile = dir + '/views/users/login.ejs';
if (fs.existsSync(ejsFile)) {
  let ejs = read(ejsFile);
  if (!ejs.includes('HERO-REGISTER')) {
    const re = /(Powered by QEMU\/KVM \+ Express\.js<\/span>\s*<\/div>)(\s*<\/div>\s*<\/div>)/;
    if (!re.test(ejs)) { console.error('login page footer not found in ' + ejsFile); process.exit(3); }
    ejs = ejs.replace(re, (m, a, b) => a + '\n' + card + b);
    const i = ejs.lastIndexOf('</body>');
    if (i < 0) { console.error('</body> not found'); process.exit(4); }
    ejs = ejs.slice(0, i) + script + ejs.slice(i);
    fs.writeFileSync(ejsFile, ejs); changed++;
  }
}
console.log(changed ? 'patched' : 'already-patched');
JSEOF

echo '⚡ Hero Cloud — adding the Register system'
declare -a was_active=(); for s in "${SERVICES[@]}"; do systemctl is-active --quiet "$s" 2>/dev/null && was_active+=("$s") || true; done
stamp="$(date +%s)"; patched=0; declare -a touched=()
for d in "${DIRS[@]}"; do
  [[ -f "$d/app.js" ]] || continue
  grep -q "app.post('/api/login'" "$d/app.js" || continue
  cp -a "$d/app.js" "$d/app.js.bak-register-$stamp"
  [[ -f "$d/views/users/login.ejs" ]] && cp -a "$d/views/users/login.ejs" "$d/views/users/login.ejs.bak-register-$stamp"
  if res="$(node "$T/patch.js" "$d" "$T/route.js" "$T/card.html" "$T/script.html")" && node --check "$d/app.js"; then
    echo "  ✓ $d: $res"; patched=1; touched+=("$d")
  else
    echo "  ✗ $d could not be patched; restoring"
    cp -a "$d/app.js.bak-register-$stamp" "$d/app.js"
    [[ -f "$d/views/users/login.ejs.bak-register-$stamp" ]] && cp -a "$d/views/users/login.ejs.bak-register-$stamp" "$d/views/users/login.ejs"
  fi
done
(( patched == 1 )) || { echo 'Nothing was patched (login route not found). Send me: grep -n "api/login" /opt/hero-cloud-v1/app.js'; exit 1; }

rollback(){
  for d in "${touched[@]}"; do
    cp -a "$d/app.js.bak-register-$stamp" "$d/app.js"
    [[ -f "$d/views/users/login.ejs.bak-register-$stamp" ]] && cp -a "$d/views/users/login.ejs.bak-register-$stamp" "$d/views/users/login.ejs"
  done
  for s in "${was_active[@]}"; do systemctl restart "$s" || true; done
  echo '  Rolled back to the original files.'
}
for s in "${was_active[@]}"; do systemctl restart "$s" || true; done
sleep 4
for s in "${was_active[@]}"; do
  systemctl is-active --quiet "$s" || { echo "  ✗ $s did not start"; rollback; echo "  Send me: journalctl -u $s -n 30 --no-pager"; exit 1; }
done
code="$(curl -s -o /dev/null -w '%{http_code}' -m 5 -X POST -H 'Content-Type: application/json' -d '{}' "http://127.0.0.1:${HERO_PORT:-8080}/api/register" || true)"
if [[ "$code" == 400 ]]; then echo '  ✓ /api/register is live'; else echo "  (live check on port ${HERO_PORT:-8080} returned HTTP $code — if your panel uses another port, ignore this)"; fi
echo '✓ Done. Open the login page — the Create Account card is under the Sign In card.'
echo '  Close sign-ups:  touch /opt/hero-cloud-v1/registration.disabled     Open again:  rm /opt/hero-cloud-v1/registration.disabled'
echo "  Undo everything: cp /opt/hero-cloud-v1/app.js.bak-register-$stamp /opt/hero-cloud-v1/app.js  (and views/users/login.ejs.bak-register-$stamp)"
