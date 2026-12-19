#!/usr/bin/env bash
# ============================================================
#  HERO VPS PANEL - install.sh  (automatic, no menu)
#  Usage:   sudo bash install.sh              -> install / update
#           sudo bash install.sh uninstall    -> remove panel
#  hero-cloud-v1.zip is searched in: current folder, install.sh folder,
#  /root, home, /tmp.  Nahi mili to GitHub repo se apne-aap download hogi
#  (PANEL_URL se link badal sakte ho).
# ============================================================
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ZIP_NAME="hero-cloud-v1.zip"
PANEL_ZIP="${PANEL_ZIP:-}"          # optional: PANEL_ZIP=/path/to/hero-cloud-v1.zip
PANEL_URL="${PANEL_URL:-https://raw.githubusercontent.com/cuteboy22/Hero-Cloud-VPS-V1/main/hero-cloud-v1.zip}"   # zip nahi mili to yahin se download hogi
PANEL_DIR="/opt/hero-cloud-v1"
SERVICE="hero-cloud"
PORT="${PORT:-8080}"

CY=$'\e[96m'; GR=$'\e[92m'; RD=$'\e[91m'; YE=$'\e[93m'; B=$'\e[1m'; C0=$'\e[0m'
step() { echo; echo "${CY}${B}[$1]${C0} $2"; }
ok()   { echo "${GR}✔ $*${C0}"; }
warn() { echo "${YE}! $*${C0}"; }
die()  { echo "${RD}✘ $*${C0}"; exit 1; }

[ "$(id -u)" -eq 0 ] || die "Root se chalao:  sudo bash install.sh"
export DEBIAN_FRONTEND=noninteractive

# ---------------- uninstall ----------------
if [ "$1" = "uninstall" ]; then
  systemctl disable --now "$SERVICE" 2>/dev/null
  rm -f "/etc/systemd/system/$SERVICE.service"; systemctl daemon-reload
  rm -rf "$PANEL_DIR"
  ok "Hero Cloud V1 hat gaya (VM data ~/.hkvm aur ~/vms me safe hai)"
  exit 0
fi

echo "${CY}${B}"
echo "  HERO VPS PANEL — automatic installer"
echo "${C0}"

# ---- zip dhundo (bash <(curl ...) se chalane par script ka folder nahi hota, isliye kai jagah dekhte hain)
if [ -z "$PANEL_ZIP" ] || [ ! -f "$PANEL_ZIP" ]; then
  PANEL_ZIP=""
  for d in "$PWD" "$SCRIPT_DIR" /root "$HOME" /home/* /tmp /opt; do
    [ -f "$d/$ZIP_NAME" ] && { PANEL_ZIP="$d/$ZIP_NAME"; break; }
  done
fi
if [ -z "$PANEL_ZIP" ] && [ -n "$PANEL_URL" ]; then
  echo "Zip download ho rahi hai: $PANEL_URL"
  curl -fL --max-time 300 -o "/tmp/$ZIP_NAME" "$PANEL_URL" && PANEL_ZIP="/tmp/$ZIP_NAME"
fi
if [ -z "$PANEL_ZIP" ]; then
  echo "${RD}${B}✘ $ZIP_NAME nahi mili.${C0}"
  echo
  echo "  Download bhi fail hua: $PANEL_URL"
  echo "  Ye karo (koi ek):"
  echo "  1) $ZIP_NAME ko GitHub repo ke root me upload karo (install.sh ke saath), ya"
  echo "  2) zip ko server par /root me rakho aur chalao:  cd /root && sudo bash install.sh"
  exit 1
fi
ok "Zip mili: $PANEL_ZIP"
command -v apt-get >/dev/null || die "Ye script sirf Ubuntu/Debian par chalti hai."

# ---------------- 1) packages ----------------
step 1/6 "Zaruri packages install ho rahe hain..."
apt-get update -y >/dev/null 2>&1
apt-get install -y curl unzip ca-certificates gnupg build-essential python3 >/dev/null 2>&1 \
  || die "Base packages install nahi hue (internet check karo)."
# VM engine (best effort - panel in ke bina bhi chalega)
apt-get install -y qemu-system-x86 qemu-utils cloud-image-utils >/dev/null 2>&1 \
  && ok "QEMU/KVM ready" || warn "QEMU install nahi hua - VM chalane ke liye baad me install karna padega"

# ---------------- 2) Node.js 20+ ----------------
step 2/6 "Node.js check..."
NODE_MAJOR=0
command -v node >/dev/null && NODE_MAJOR=$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)
if [ "$NODE_MAJOR" -lt 20 ]; then
  echo "Node.js 20 install ho raha hai (abhi: ${NODE_MAJOR})..."
  curl -fsSL https://deb.nodesource.com/setup_20.x | bash - >/dev/null 2>&1 \
    && apt-get install -y nodejs >/dev/null 2>&1 \
    || die "Node.js 20 install nahi hua."
fi
ok "Node $(node -v)"

# ---------------- 3) panel files ----------------
step 3/6 "Panel files laga raha hoon ($PANEL_DIR)..."
systemctl stop "$SERVICE" 2>/dev/null
mkdir -p "$PANEL_DIR"
[ -f "$PANEL_DIR/.env" ] && cp "$PANEL_DIR/.env" /tmp/hero-env.bak   # purani settings bachao
unzip -qo "$PANEL_ZIP" -d "$PANEL_DIR" || die "Zip khul nahi payi."
[ -f /tmp/hero-env.bak ] && mv /tmp/hero-env.bak "$PANEL_DIR/.env"
[ -f "$PANEL_DIR/app.js" ] || die "app.js nahi mili - zip galat hai?"
ok "Files ready"

# ---------------- 4) npm install ----------------
step 4/6 "Dependencies install ho rahi hain (1-3 minute lag sakte hain)..."
(cd "$PANEL_DIR" && npm install --omit=dev --no-audit --no-fund) \
  || die "npm install fail hua (upar ka error dekho)."
ok "Dependencies ready"

# ---------------- 5) service ----------------
step 5/6 "Auto-start service ban rahi hai..."
cat > "/etc/systemd/system/$SERVICE.service" <<UNIT
[Unit]
Description=Hero Cloud V1 Panel
After=network-online.target
Wants=network-online.target

[Service]
WorkingDirectory=$PANEL_DIR
Environment=PORT=$PORT
ExecStart=$(command -v node) app.js
Restart=always
RestartSec=3
User=root

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now "$SERVICE" >/dev/null 2>&1

# firewall: port kholo (agar ufw / firewalld / iptables chal raha ho)
if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
  ufw allow "$PORT"/tcp >/dev/null 2>&1 && ok "ufw: port $PORT khul gaya"
fi
if command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
  firewall-cmd --permanent --add-port="$PORT"/tcp >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1
fi
if command -v iptables >/dev/null && ! iptables -C INPUT -p tcp --dport "$PORT" -j ACCEPT >/dev/null 2>&1; then
  iptables -I INPUT -p tcp --dport "$PORT" -j ACCEPT >/dev/null 2>&1
fi

# ---------------- 6) check ----------------
step 6/6 "Panel chal raha hai ya nahi, check ho raha hai..."
UP=0
for i in $(seq 1 30); do
  if curl -s -o /dev/null "http://127.0.0.1:$PORT/"; then UP=1; break; fi
  sleep 1
done

IP=$(curl -s -4 --max-time 5 https://api.ipify.org 2>/dev/null || hostname -I | awk '{print $1}')

if [ "$UP" -eq 1 ]; then
  echo
  echo "${GR}${B}════════════════════════════════════════════${C0}"
  echo "${GR}${B}  ✔ Hero Cloud V1 chalu ho gaya!${C0}"
  echo "${GR}${B}════════════════════════════════════════════${C0}"
  echo "  Open:   ${B}http://$IP:$PORT${C0}"
  echo "  Login:  ${B}admin / admin${C0}   (pehli baar login ke baad password badal lo)"
  echo
  echo "  Agar bahar se na khule: apne hosting/cloud provider ke firewall"
  echo "  (security group) me TCP port $PORT allow karo."
  echo "  Logs:   journalctl -u $SERVICE -f"
else
  echo
  echo "${RD}${B}✘ Panel start nahi hua. Error ye hai:${C0}"
  journalctl -u "$SERVICE" -n 25 --no-pager 2>/dev/null
  echo
  die "Upar ka error bhejo, main fix kar dunga."
fi
