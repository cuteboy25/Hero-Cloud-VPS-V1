#!/usr/bin/env bash
# Hero Cloud V1 panel — Register on its own page.
#   Login page: a "Don't have an account? Register" line at the bottom  →  /register (new page)
#   /register : Username, Email, Password, Confirm Password → account created + logged in directly.
# New accounts are always role "user". Backups + syntax check + automatic rollback.
set -Eeuo pipefail
[[ ${EUID:-$(id -u)} -eq 0 ]] || { echo 'Run as root: sudo bash register-page.sh'; exit 1; }
command -v node >/dev/null 2>&1 || { echo 'node not found.'; exit 1; }
DIR="${HERO_DIR:-/opt/hero-cloud-v1}"
SERVICES=(hero-cloud-vps-v2 hero-cloud)
PORT="${HERO_PORT:-8080}"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
cat > "$T/route.js" <<'PARTEOF'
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
PARTEOF
cat > "$T/pageroute.js" <<'PARTEOF'
// ============= HERO-REGISTER-PAGE-ROUTE: GET /register (same look & template variables as /login) =============
app.get('/register', (req, res, next) => {
  if (req.session && req.session.userId) return res.redirect('/dashboard');
  if (__regClosed()) return res.redirect('/login');
  let loginHandler = null;
  try {
    const stack = (app._router && app._router.stack) || (app.router && app.router.stack) || [];
    const layer = stack.find(l => l.route && l.route.path === '/login' && l.route.methods && l.route.methods.get);
    if (layer) loginHandler = layer.route.stack[layer.route.stack.length - 1].handle;
  } catch (e) { loginHandler = null; }
  const render = res.render.bind(res);
  res.render = (view, opts, cb) => render('users/register', Object.assign({}, opts || {}, { title: 'Register - Hero Cloud V1', currentPage: 'register' }), cb);
  if (loginHandler) return loginHandler(req, res, next);
  return res.render('users/register', { siteLogo: '/images/logo.png', siteName: 'Hero Cloud V1', panelVersion: '' });
});
// ============= /HERO-REGISTER-PAGE-ROUTE =============
PARTEOF
cat > "$T/body.html" <<'PARTEOF'
<!-- HERO-REGISTER-PAGE -->
<div class="login-page">
  <div class="login-container">
    <div class="login-card" id="registerCard">
      <div class="login-card-header">
        <div>
          <div class="login-title">Create Account</div>
          <div class="login-subtitle">Register and get instant access to your panel</div>
        </div>
        <div class="login-logo-inside">
          <div class="login-logo-icon" style="display: flex; align-items: center; justify-content: center;">
            <img id="regLogo" src="<%= (typeof siteLogo !== 'undefined' && siteLogo) ? siteLogo : '/images/logo.png' %>" style="width: 48px; height: 48px; object-fit: contain; border-radius: 8px;" alt="Hero Cloud V1 Logo">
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
          <input type="text" id="regUsername" class="form-control" placeholder="Choose a username" autocomplete="username" maxlength="30" autofocus required>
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
        Already have an account?
        <a href="/login" style="color: var(--text-primary); font-weight:600; text-decoration:none;">Sign In</a>
        <br>
        Hero Cloud V1
      </div>
    </div>
  </div>
</div>
PARTEOF
cat > "$T/script.html" <<'PARTEOF'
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
// keep the site logo / favicon in sync with the panel settings (same source as the login page)
fetch('/api/settings').then(r => r.ok ? r.json() : null).then(st => {
  if (st && st['site_icon_url']) { const l = document.getElementById('regLogo'); if (l) l.src = st['site_icon_url']; }
}).catch(() => {});
</script>
PARTEOF
cat > "$T/link.html" <<'PARTEOF'
    <!-- HERO-REGISTER-LINK -->
    <div class="login-register-link" id="registerLinkBox" style="text-align:center; margin-top:16px; padding-top:14px; border-top:1px solid var(--border-color); font-size:13px; color: var(--text-muted);">
      Don't have an account?
      <a href="/register" style="color: var(--text-primary); font-weight:600; text-decoration:none;">Register</a>
    </div>
    <script>
      fetch('/api/register/status').then(function (r) { return r.json(); }).then(function (s) {
        if (s && s.open === false) { var b = document.getElementById('registerLinkBox'); if (b) b.style.display = 'none'; }
      }).catch(function () {});
    </script>
PARTEOF
cat > "$T/patch.js" <<'PARTEOF'
const fs = require('fs');
const [, , dir, routeF, pageRouteF, bodyF, scriptF, linkF] = process.argv;
const read = (f) => fs.readFileSync(f, 'utf8');
const route = read(routeF), pageRoute = read(pageRouteF), body = read(bodyF), script = read(scriptF), link = read(linkF);
let changed = 0;
// ---- app.js ----
const appFile = dir + '/app.js';
let app = read(appFile);
const loginRoute = "app.post('/api/login', (req, res) => {";
if (!app.includes(loginRoute)) { console.error('login API route not found in ' + appFile); process.exit(2); }
if (!app.includes('HERO-REGISTER: public sign-up')) { app = app.replace(loginRoute, () => route + '\n' + loginRoute); changed++; }
const loginPage = "app.get('/login', (req, res) => {";
if (!app.includes('HERO-REGISTER-PAGE-ROUTE')) {
  if (!app.includes(loginPage)) { console.error('login page route not found in ' + appFile); process.exit(3); }
  app = app.replace(loginPage, () => pageRoute + '\n' + loginPage); changed++;
}
fs.writeFileSync(appFile, app);
// ---- views/users/login.ejs : remove the old inline card, add the "Register" link ----
const ejsFile = dir + '/views/users/login.ejs';
if (!fs.existsSync(ejsFile)) { console.error('login.ejs not found at ' + ejsFile); process.exit(4); }
let ejs = read(ejsFile);
const before = ejs;
ejs = ejs.replace(/[ \t]*<\/div><!-- \/login-card -->\s*<!-- HERO-REGISTER card -->[\s\S]*?<\/div><!-- \/registerCard -->[ \t]*\n?/, '');
ejs = ejs.replace(/<!-- HERO-REGISTER script -->\s*<script>[\s\S]*?<\/script>\s*/, '');
if (!ejs.includes('HERO-REGISTER-LINK')) {
  const re = /(Powered by QEMU\/KVM \+ Express\.js<\/span>\s*<\/div>)(\s*<\/div>\s*<\/div>)/;
  if (!re.test(ejs)) { console.error('login page footer not found in ' + ejsFile); process.exit(5); }
  ejs = ejs.replace(re, (m, a, b) => a + '\n' + link + '    </div><!-- /login-card -->' + b);
}
if (ejs !== before) { fs.writeFileSync(ejsFile, ejs); changed++; }
// ---- views/users/register.ejs : same head/styles as the login page, new body ----
const idx = ejs.indexOf('<div class="login-page">');
if (idx < 0) { console.error('<div class="login-page"> not found in login.ejs'); process.exit(6); }
fs.writeFileSync(dir + '/views/users/register.ejs', ejs.slice(0, idx) + body + script + '</body>\n</html>\n');
changed++;
console.log('patched');
PARTEOF

[[ -f "$DIR/app.js" && -f "$DIR/views/users/login.ejs" ]] || { echo "✗ $DIR/app.js or views/users/login.ejs not found."; exit 1; }
echo '⚡ Hero Cloud — Register page'
declare -a was_active=(); for s in "${SERVICES[@]}"; do systemctl is-active --quiet "$s" 2>/dev/null && was_active+=("$s") || true; done
stamp="$(date +%s)"
cp -a "$DIR/app.js" "$DIR/app.js.bak-register2-$stamp"
cp -a "$DIR/views/users/login.ejs" "$DIR/views/users/login.ejs.bak-register2-$stamp"
had_register=0; [[ -f "$DIR/views/users/register.ejs" ]] && { had_register=1; cp -a "$DIR/views/users/register.ejs" "$DIR/views/users/register.ejs.bak-register2-$stamp"; }

rollback(){
  cp -a "$DIR/app.js.bak-register2-$stamp" "$DIR/app.js"
  cp -a "$DIR/views/users/login.ejs.bak-register2-$stamp" "$DIR/views/users/login.ejs"
  if (( had_register )); then cp -a "$DIR/views/users/register.ejs.bak-register2-$stamp" "$DIR/views/users/register.ejs"; else rm -f "$DIR/views/users/register.ejs"; fi
  for s in "${was_active[@]}"; do systemctl restart "$s" || true; done
  echo '  Rolled back to the previous files.'
}
if ! { node "$T/patch.js" "$DIR" "$T/route.js" "$T/pageroute.js" "$T/body.html" "$T/script.html" "$T/link.html" && node --check "$DIR/app.js"; }; then
  echo '  ✗ patch failed'; rollback; exit 1
fi
echo '  ✓ files patched'
for s in "${was_active[@]}"; do systemctl restart "$s" || true; done
sleep 4
for s in "${was_active[@]}"; do
  systemctl is-active --quiet "$s" || { echo "  ✗ $s did not start"; rollback; echo "  Send me: journalctl -u $s -n 30 --no-pager"; exit 1; }
done
lc="$(curl -s -o /dev/null -w '%{http_code}' -m 6 "http://127.0.0.1:$PORT/login" || true)"
rc="$(curl -s -o /dev/null -w '%{http_code}' -m 6 "http://127.0.0.1:$PORT/register" || true)"
echo "  /login → HTTP $lc    /register → HTTP $rc"
if [[ "$lc" =~ ^[0-9]+$ && "$lc" != 000 && ( "$lc" != 200 || "$rc" != 200 ) ]]; then
  echo '  ✗ a page did not load correctly; rolling back'; journalctl -u "${was_active[0]:-hero-cloud}" -n 15 --no-pager 2>/dev/null | sed 's/^/    /' || true
  rollback; exit 1
fi
echo '✓ Done. Login page → bottom "Register" link → opens the Create Account page.'
echo '  Close sign-ups: touch /opt/hero-cloud-v1/registration.disabled    Open again: rm /opt/hero-cloud-v1/registration.disabled'
echo "  Undo: restore the *.bak-register2-$stamp files in $DIR and $DIR/views/users"
