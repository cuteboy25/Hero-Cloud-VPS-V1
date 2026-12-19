#!/usr/bin/env bash
# Hero VPS Panel — run this on the WORKING server (where /opt/hero-cloud-v1 exists).
# Creates /root/hero-cloud-v1.zip without secrets, databases, VM disks or node_modules.
set -Eeuo pipefail
SRC="${HERO_SRC:-/opt/hero-cloud-v1}"
OUT="${HERO_OUT:-/root/hero-cloud-v1.zip}"
[[ -d "$SRC" ]] || { echo "✗ Folder not found: $SRC"; exit 1; }
if ! command -v zip >/dev/null 2>&1; then
  echo 'Installing zip...'; DEBIAN_FRONTEND=noninteractive apt-get install -y -qq zip >/dev/null 2>&1 || { echo '✗ Could not install zip.'; exit 1; }
fi
STAGE="$(mktemp -d)"; trap 'rm -rf "$STAGE"' EXIT
NAME="$(basename "$SRC")"

if ! grep -rqs '__hcSafeSSHPort' "$SRC/app.js" "$SRC/panel/app.js" 2>/dev/null; then
  echo '⚠ The SSH-port fix (fix-vm-panel.sh) is not applied in this panel yet.'
  echo '  Run it first, or the new server will get the same "tcp::22-:22" error.'
  [[ "${HERO_YES:-0}" == 1 ]] || { read -r -p '  Continue anyway? [y/N]: ' a || exit 1; [[ "$a" =~ ^[Yy]$ ]] || exit 1; }
fi

echo "▶ Copying $SRC (secrets, databases, VM disks and node_modules are left out)..."
tar -C "$(dirname "$SRC")" \
  --exclude='node_modules' --exclude='.git' --exclude='.env' --exclude='.env.local' --exclude='.env.production' \
  --exclude='*.db' --exclude='*.db-wal' --exclude='*.db-shm' --exclude='*.sqlite' --exclude='*.sqlite3' \
  --exclude='*.bak-*' --exclude='*.log' --exclude='logs' --exclude='backups' --exclude='hero-ssh-ports.json' \
  --exclude='*.qcow2' --exclude='*.img' --exclude='*.iso' --exclude='*.raw' --exclude='vms' --exclude='vm-disks' \
  -cf - "$NAME" | tar -C "$STAGE" -xf -

# Copy the systemd units that belong to this panel (secret-looking Environment= lines are removed).
mkdir -p "$STAGE/services"; n=0
for u in /etc/systemd/system/*.service; do
  [[ -f "$u" ]] || continue
  grep -q "$SRC" "$u" || continue
  grep -qiE 'license|cute-boy' <<<"$(basename "$u")" && continue
  grep -viE '^Environment=.*(SECRET|TOKEN|PASSWORD|PASS|KEY|LICENSE)' "$u" > "$STAGE/services/$(basename "$u")"
  echo "  + service: $(basename "$u")"; n=$((n+1))
done
(( n > 0 )) || echo '  (no systemd units found; the installer will create a default one)'

echo '▶ Looking for secrets that may still be inside the files...'
hits="$(grep -rIlE "(api[_-]?key|secret|password|token)[\"']?[[:space:]]*[:=][[:space:]]*[\"'][^\"']{10,}[\"']" "$STAGE/$NAME" --include='*.js' --include='*.json' --include='*.env*' --include='*.sh' 2>/dev/null | sed "s#$STAGE/##" | head -15 || true)"
if [[ -n "$hits" ]]; then
  echo '⚠ These files contain text that looks like a hard-coded secret. Check before uploading to a PUBLIC repo:'
  sed 's/^/    /' <<<"$hits"
fi

rm -f "$OUT"; (cd "$STAGE" && zip -qr "$OUT" "$NAME" services)
size="$(du -h "$OUT" | cut -f1)"; bytes="$(stat -c %s "$OUT")"
echo "✓ Created $OUT  ($size)"
if (( bytes > 25*1024*1024 )); then
  echo '⚠ Larger than 25 MB: the GitHub website will refuse it. Upload it as a GitHub Release asset instead:'
  echo '   repo → Releases → Draft a new release → attach hero-cloud-v1.zip (the installer finds it automatically).'
else
  echo 'Upload it to the ROOT of your repo (next to install.sh): repo → Add file → Upload files.'
fi
