#!/usr/bin/env bash
# Hero Cloud V1 panel — login with USERNAME or EMAIL (and username is no longer case-sensitive).
# Fixes "Invalid credentials" when a registered user types their email in the Username box.
# Backups + syntax check + live check + automatic rollback.
set -Eeuo pipefail
[[ ${EUID:-$(id -u)} -eq 0 ]] || { echo 'Run as root: sudo bash login-by-email.sh'; exit 1; }
command -v node >/dev/null 2>&1 || { echo 'node not found.'; exit 1; }
DIR="${HERO_DIR:-/opt/hero-cloud-v1}"; PORT="${HERO_PORT:-8080}"
SERVICES=(hero-cloud-vps-v2 hero-cloud)
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
cat > "$T/patch.js" <<'PARTEOF'
const fs = require('fs');
const dir = process.argv[2];
const appFile = dir + '/app.js', ejsFile = dir + '/views/users/login.ejs';
let app = fs.readFileSync(appFile, 'utf8'), changed = 0;
if (!app.includes('HERO-LOGIN-ID')) {
  const oldHead = "db.get(`SELECT * FROM users WHERE username = ? AND is_active = 1`, [username], (err, user) => {";
  if (!app.includes(oldHead)) { console.error('original login query not found in ' + appFile); process.exit(2); }
  const newHead =
"// HERO-LOGIN-ID: sign in with username OR email (case-insensitive); exact username match is preferred\n" +
"  const __loginId = String(username || '').trim();\n" +
"  db.all(`SELECT * FROM users WHERE (lower(username) = lower(?) OR lower(email) = lower(?)) AND is_active = 1 ORDER BY (username = ?) DESC, id ASC LIMIT 5`, [__loginId, __loginId, __loginId], (err, __rows) => {\n" +
"    const user = (__rows || []).find(r => { try { return bcrypt.compareSync(String(password || ''), r.password); } catch (e) { return false; } }) || null;";
  app = app.replace(oldHead, () => newHead); fs.writeFileSync(appFile, app); changed++;
}
if (fs.existsSync(ejsFile)) {
  let ejs = fs.readFileSync(ejsFile, 'utf8');
  if (ejs.includes('placeholder="Enter your username"')) {
    ejs = ejs.replace('placeholder="Enter your username"', 'placeholder="Username or email"'); fs.writeFileSync(ejsFile, ejs); changed++;
  }
}
console.log(changed ? 'patched' : 'already-patched');
PARTEOF
[[ -f "$DIR/app.js" ]] || { echo "✗ $DIR/app.js not found."; exit 1; }
echo '⚡ Hero Cloud — login with username or email'
declare -a was_active=(); for s in "${SERVICES[@]}"; do systemctl is-active --quiet "$s" 2>/dev/null && was_active+=("$s") || true; done
stamp="$(date +%s)"
cp -a "$DIR/app.js" "$DIR/app.js.bak-loginid-$stamp"
[[ -f "$DIR/views/users/login.ejs" ]] && cp -a "$DIR/views/users/login.ejs" "$DIR/views/users/login.ejs.bak-loginid-$stamp"
rollback(){
  cp -a "$DIR/app.js.bak-loginid-$stamp" "$DIR/app.js"
  [[ -f "$DIR/views/users/login.ejs.bak-loginid-$stamp" ]] && cp -a "$DIR/views/users/login.ejs.bak-loginid-$stamp" "$DIR/views/users/login.ejs"
  for s in "${was_active[@]}"; do systemctl restart "$s" || true; done
  echo '  Rolled back to the previous files.'
}
if ! { res="$(node "$T/patch.js" "$DIR")" && node --check "$DIR/app.js"; }; then echo '  ✗ patch failed'; rollback; exit 1; fi
echo "  ✓ $res"
for s in "${was_active[@]}"; do systemctl restart "$s" || true; done
sleep 4
for s in "${was_active[@]}"; do systemctl is-active --quiet "$s" || { echo "  ✗ $s did not start"; rollback; echo "  Send me: journalctl -u $s -n 30 --no-pager"; exit 1; }; done
code="$(curl -s -o /dev/null -w '%{http_code}' -m 6 -X POST -H 'Content-Type: application/json' -d '{"username":"nobody@example.invalid","password":"x"}' "http://127.0.0.1:$PORT/api/login" || true)"
echo "  live login check → HTTP $code (401 = working, unknown user rejected)"
if [[ "$code" =~ ^[0-9]+$ && "$code" != 000 && "$code" != 401 ]]; then echo '  ✗ unexpected answer; rolling back'; rollback; exit 1; fi
echo '✓ Done. Users can now sign in with their username OR their email.'
echo "  Undo: restore $DIR/app.js.bak-loginid-$stamp (and views/users/login.ejs.bak-loginid-$stamp)"
