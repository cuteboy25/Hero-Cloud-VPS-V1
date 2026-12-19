#!/usr/bin/env bash
# Hero VPS Panel — robust automatic installer
# Finds hero-cloud-v1.zip itself: local file → repo (main/master, several owner spellings) → GitHub Release.
set -Eeuo pipefail
[[ ${EUID:-$(id -u)} -eq 0 ]] || { echo 'Run as root: sudo bash install.sh'; exit 1; }

REPOS=("${HERO_REPO:-cuteboy22/Hero-Cloud-VPS-V1}" cuteboy22/Hero-Cloud-VPS-V1 cuteboy25/Hero-Cloud-VPS-V1)
BRANCHES=(main master)
ZIPNAME='hero-cloud-v1.zip'
DEST="${HERO_DEST:-/opt/hero-cloud-v1}"
ok(){ printf '\033[0;32m✓ %s\033[0m\n' "$*"; }
info(){ printf '\033[0;36m▶ %s\033[0m\n' "$*"; }
warn(){ printf '\033[1;33m⚠ %s\033[0m\n' "$*"; }
die(){ printf '\033[0;31m✘ %s\033[0m\n' "$*" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
APT=(apt-get -o DPkg::Lock::Timeout=120 -o Dpkg::Use-Pty=0)

echo '  HERO VPS PANEL — automatic installer'
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT

zip_valid(){
  [[ -s "$1" ]] || return 1
  if command -v unzip >/dev/null 2>&1; then unzip -tq "$1" >/dev/null 2>&1
  else python3 -c 'import sys,zipfile; sys.exit(0 if zipfile.is_zipfile(sys.argv[1]) and zipfile.ZipFile(sys.argv[1]).testzip() is None else 1)' "$1" 2>/dev/null; fi
}
need_tools(){
  [[ "${HERO_SKIP_DEPS:-0}" == 1 ]] && return 0
  local miss=(); for t in curl unzip; do command -v "$t" >/dev/null 2>&1 || miss+=("$t"); done
  (( ${#miss[@]} == 0 )) && return 0
  info "Installing ${miss[*]}..."; "${APT[@]}" update -qq >/dev/null 2>&1 || true; "${APT[@]}" install -y -qq "${miss[@]}" ca-certificates >/dev/null 2>&1 || die "Could not install: ${miss[*]}"
}
find_zip(){
  local z d
  [[ -n "${HERO_ZIP:-}" ]] && zip_valid "$HERO_ZIP" && { ZIP="$HERO_ZIP"; ok "Using local zip: $ZIP"; return 0; }
  for d in "$PWD" /root "$(dirname "${BASH_SOURCE[0]:-$0}")"; do
    z="$d/$ZIPNAME"; if [[ -f "$z" ]] && zip_valid "$z"; then ZIP="$z"; ok "Using local zip: $ZIP"; return 0; fi
  done
  local seen=' ' r b url
  for r in "${REPOS[@]}"; do
    [[ "$seen" == *" $r "* ]] && continue; seen+="$r "
    for b in "${BRANCHES[@]}" ; do
      url="https://raw.githubusercontent.com/$r/$b/$ZIPNAME"
      if curl -fsSL --retry 2 --connect-timeout 15 "$url" -o "$W/$ZIPNAME" 2>/dev/null && zip_valid "$W/$ZIPNAME"; then ZIP="$W/$ZIPNAME"; ok "Downloaded: $url"; return 0; fi
    done
    url="https://github.com/$r/releases/latest/download/$ZIPNAME"
    if curl -fsSL --retry 2 --connect-timeout 15 "$url" -o "$W/$ZIPNAME" 2>/dev/null && zip_valid "$W/$ZIPNAME"; then ZIP="$W/$ZIPNAME"; ok "Downloaded (release): $url"; return 0; fi
  done
  return 1
}
install_deps(){
  [[ "${HERO_SKIP_DEPS:-0}" == 1 ]] && return 0
  info 'Installing dependencies (node, qemu, tools)...'
  "${APT[@]}" update -qq >/dev/null 2>&1 || true
  "${APT[@]}" install -y -qq ca-certificates curl unzip iproute2 qemu-system-x86 qemu-utils cloud-image-utils genisoimage >/dev/null 2>&1 \
    || { dpkg --configure -a >/dev/null 2>&1 || true; "${APT[@]}" -f install -y -qq >/dev/null 2>&1 || true; "${APT[@]}" install -y -qq qemu-system-x86 qemu-utils >/dev/null 2>&1 || warn 'Some qemu packages could not be installed.'; }
  local major=0
  command -v node >/dev/null 2>&1 && major="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
  if (( major < 18 )); then
    info 'Installing Node.js 20...'
    curl -fsSL https://deb.nodesource.com/setup_20.x -o "$W/node.sh" && bash "$W/node.sh" >/dev/null 2>&1 && "${APT[@]}" install -y -qq nodejs >/dev/null 2>&1 \
      || "${APT[@]}" install -y -qq nodejs npm >/dev/null 2>&1 || die 'Could not install Node.js.'
  fi
  command -v npm >/dev/null 2>&1 || "${APT[@]}" install -y -qq npm >/dev/null 2>&1 || true
}
npm_install_all(){
  local d
  while IFS= read -r d; do
    [[ -d "$d/node_modules" ]] && continue
    info "npm install in $d"
    if ! (cd "$d" && npm install --omit=dev --no-audit --no-fund --loglevel=error); then
      warn 'npm install failed; installing build tools and retrying...'
      "${APT[@]}" install -y -qq build-essential python3 make g++ >/dev/null 2>&1 || true
      (cd "$d" && npm install --omit=dev --no-audit --no-fund --loglevel=error) || die "npm install failed in $d"
    fi
  done < <(find "$DEST" -maxdepth 2 -name package.json -not -path '*/node_modules/*' -printf '%h\n' | sort -u)
}
install_services(){
  [[ "${HERO_NO_SERVICE:-0}" == 1 ]] && return 0
  local s n=0 entry
  for s in "$W"/x/services/*.service; do
    [[ -f "$s" ]] || continue
    cp "$s" "/etc/systemd/system/$(basename "$s")"; n=$((n+1))
  done
  if (( n == 0 )); then
    entry="$DEST/app.js"; [[ -f "$entry" ]] || entry="$DEST/panel/app.js"
    [[ -f "$entry" ]] || die 'No app.js found in the panel folder.'
    cat > /etc/systemd/system/hero-cloud.service <<UNIT
[Unit]
Description=Hero Cloud V1 Panel
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$(dirname "$entry")
ExecStart=$(command -v node) $entry
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT
    echo '  (default service created: hero-cloud)'
  fi
  systemctl daemon-reload
  for s in /etc/systemd/system/hero-cloud*.service; do [[ -f "$s" ]] && systemctl enable --now "$(basename "$s")" >/dev/null 2>&1 || true; done
}

need_tools
ZIP=''
if ! find_zip; then
  echo
  die "$ZIPNAME was not found anywhere (checked: local folders, repos ${REPOS[*]}, branches ${BRANCHES[*]}, releases).
  Fix (pick one):
   1) On the working server run:  bash pack-hero-panel.sh   → creates /root/$ZIPNAME
      then upload it to the ROOT of the GitHub repo (next to install.sh), or attach it to a Release.
   2) Copy the zip to this server's /root and run again:  cd /root && sudo bash install.sh"
fi

info 'Unpacking...'
mkdir -p "$W/x"; if command -v unzip >/dev/null 2>&1; then unzip -qo "$ZIP" -d "$W/x"; else python3 -m zipfile -e "$ZIP" "$W/x"; fi
SRC_DIR="$(find "$W/x" -mindepth 1 -maxdepth 1 -type d -not -name services | head -n1)"
[[ -n "$SRC_DIR" ]] || die 'The zip has an unexpected layout (no panel folder inside).'

if [[ -d "$DEST" ]]; then
  bk="${DEST}.backup-$(date +%Y%m%d-%H%M%S)"; info "Existing install found; backing it up to $bk"
  for s in /etc/systemd/system/hero-cloud*.service; do [[ -f "$s" ]] && systemctl stop "$(basename "$s")" >/dev/null 2>&1 || true; done
  mv "$DEST" "$bk"
  # keep the user's secrets and data across re-installs
  for keep in .env hero-ssh-ports.json; do [[ -f "$bk/$keep" ]] && cp -a "$bk/$keep" "$SRC_DIR/$keep" || true; done
  for keep in *.db *.sqlite *.sqlite3; do for f in "$bk"/$keep; do [[ -f "$f" ]] && cp -a "$f" "$SRC_DIR/" || true; done; done
fi
mkdir -p "$(dirname "$DEST")"; mv "$SRC_DIR" "$DEST"
[[ -f "$DEST/.env" || ! -f "$DEST/.env.example" ]] || { cp "$DEST/.env.example" "$DEST/.env"; warn '.env created from .env.example — edit it (keys, passwords) before using the panel.'; }

install_deps
npm_install_all
install_services
ip="$(curl -4fsS --max-time 5 https://api.ipify.org 2>/dev/null || echo YOUR-VPS-IP)"
ok 'Hero VPS Panel installed.'
echo "  Panel: http://$ip:8080   (if the port differs: ss -tlnp | grep node)"
echo '  Logs:  journalctl -u hero-cloud -n 50 --no-pager'
