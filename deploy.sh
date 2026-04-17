#!/usr/bin/env bash
# =============================================================
# deploy.sh  –  Deploy research-agents to Azure VM (guildenstern)
#
# Dual-user model:
#   barelysmash  – SSH entry with sudo rights (Node install, systemd)
#   ocelia       – unprivileged app owner (files, build, runtime)
#
# Requires two SSH config entries in ~/.ssh/config:
#
#   Host guildenstern
#       HostName <VM-IP-or-FQDN>
#       User barelysmash
#       IdentityFile ~/.ssh/your_key
#
#   Host guildenstern-ocelia
#       HostName <same VM-IP-or-FQDN>
#       User ocelia
#       IdentityFile ~/.ssh/your_key   # or ocelia's own key
# =============================================================
set -euo pipefail

# ── Config ────────────────────────────────────────────────────
SUDO_SSH="guildenstern"            # barelysmash alias (has sudo)
APP_SSH="guildenstern-ocelia"      # ocelia alias      (no sudo)
APP_USER="ocelia"
REMOTE_DIR="/home/ocelia/research-agents"
SERVICE_NAME="research-agents"
LOCAL_SRC="$(cd "$(dirname "$0")" && pwd)"

# ── Colours ───────────────────────────────────────────────────
GREEN='\033[0;32m'; CYAN='\033[0;36m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
info()    { echo -e "${CYAN}[deploy]${NC} $*"; }
success() { echo -e "${GREEN}[✓]${NC} $*"; }
warn()    { echo -e "${YELLOW}[!]${NC} $*"; }
die()     { echo -e "${RED}[✗]${NC} $*" >&2; exit 1; }

# ── Preflight ─────────────────────────────────────────────────
command -v rsync >/dev/null 2>&1 || die "rsync not found locally"

info "Checking SSH connectivity…"
ssh -q -o BatchMode=yes "$SUDO_SSH" exit 2>/dev/null \
  || die "Cannot reach '$SUDO_SSH' (barelysmash). Check ~/.ssh/config."
ssh -q -o BatchMode=yes "$APP_SSH" exit 2>/dev/null \
  || die "Cannot reach '$APP_SSH' (ocelia). Check ~/.ssh/config."

success "Both SSH aliases reachable"
info "Sudo user : barelysmash → $SUDO_SSH"
info "App user  : ocelia      → $APP_SSH"

# ── 1. Install Node.js via barelysmash (needs sudo) ──────────
info "Checking Node.js on remote (barelysmash)…"
ssh "$SUDO_SSH" bash <<'REMOTE'
set -euo pipefail
if command -v node >/dev/null 2>&1; then
  echo "Node $(node --version) already installed — skipping."
  exit 0
fi
echo "Node.js not found — installing LTS via NodeSource…"
curl -fsSL https://deb.nodesource.com/setup_lts.x | sudo -E bash -
sudo apt-get install -y nodejs
echo "Installed Node $(node --version)"
REMOTE
success "Node.js ready"

# ── 2. Create app directory as barelysmash, hand to ocelia ───
info "Preparing ${REMOTE_DIR} (owned by ocelia)…"
ssh "$SUDO_SSH" bash <<REMOTE
set -euo pipefail
if [ ! -d "${REMOTE_DIR}" ]; then
  sudo mkdir -p "${REMOTE_DIR}"
  sudo chown ${APP_USER}:${APP_USER} "${REMOTE_DIR}"
  echo "Directory created and ownership set to ${APP_USER}."
else
  sudo chown -R ${APP_USER}:${APP_USER} "${REMOTE_DIR}"
  echo "Directory already exists — ownership confirmed."
fi
REMOTE
success "Directory ready"

# ── 3. Rsync files as ocelia (no sudo needed) ────────────────
info "Syncing project files → ocelia@guildenstern…"
rsync -az --delete \
  --exclude 'node_modules' \
  --exclude 'dist' \
  --exclude '.env' \
  --exclude 'deploy.sh' \
  --exclude '.git' \
  "${LOCAL_SRC}/" \
  "${APP_SSH}:${REMOTE_DIR}/"
success "Files synced"

# ── 4. npm install + build as ocelia ─────────────────────────
info "Installing dependencies and building (ocelia)…"
ssh "$APP_SSH" bash <<REMOTE
set -euo pipefail
cd ${REMOTE_DIR}
npm ci --prefer-offline 2>&1 | tail -5
npm run build
echo "Build complete."
REMOTE
success "Build done"

# ── 5. Write .env as ocelia ───────────────────────────────────
if [[ -n "${ANTHROPIC_API_KEY:-}" ]]; then
  info "Writing ANTHROPIC_API_KEY to remote .env (ocelia)…"
  ssh "$APP_SSH" "echo 'ANTHROPIC_API_KEY=${ANTHROPIC_API_KEY}' > ${REMOTE_DIR}/.env && chmod 600 ${REMOTE_DIR}/.env"
  success ".env written (chmod 600, readable only by ocelia)"
else
  warn "ANTHROPIC_API_KEY not set locally — skipping .env upload."
  warn "Set it on the VM as ocelia:"
  warn "  ssh ${APP_SSH} \"echo 'ANTHROPIC_API_KEY=sk-...' > ${REMOTE_DIR}/.env && chmod 600 ${REMOTE_DIR}/.env\""
fi

# ── 6. Install + start systemd service via barelysmash ────────
info "Installing systemd service '${SERVICE_NAME}' (barelysmash)…"
ssh "$SUDO_SSH" bash <<REMOTE
set -euo pipefail

sudo tee /etc/systemd/system/${SERVICE_NAME}.service > /dev/null <<UNIT
[Unit]
Description=Research Agents – 3-tier Orchestrator framework
After=network.target

[Service]
Type=simple
User=${APP_USER}
WorkingDirectory=${REMOTE_DIR}
EnvironmentFile=-${REMOTE_DIR}/.env
ExecStart=/usr/bin/node ${REMOTE_DIR}/dist/index.js
Restart=on-failure
RestartSec=5
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
UNIT

sudo systemctl daemon-reload
sudo systemctl enable ${SERVICE_NAME}
sudo systemctl restart ${SERVICE_NAME}
echo ""
echo "Service status:"
sudo systemctl status ${SERVICE_NAME} --no-pager -l || true
REMOTE
success "systemd service '${SERVICE_NAME}' enabled and started (running as ocelia)"

# ── Done ──────────────────────────────────────────────────────
echo ""
echo -e "${GREEN}════════════════════════════════════════════════${NC}"
echo -e "${GREEN}  Deployment complete!${NC}"
echo -e "${GREEN}════════════════════════════════════════════════${NC}"
echo ""
echo "  Live logs:"
echo "    ssh ${SUDO_SSH} 'sudo journalctl -u ${SERVICE_NAME} -f'"
echo ""
echo "  Service control (via barelysmash):"
echo "    ssh ${SUDO_SSH} 'sudo systemctl restart ${SERVICE_NAME}'"
echo "    ssh ${SUDO_SSH} 'sudo systemctl stop    ${SERVICE_NAME}'"
echo ""
echo "  Re-deploy anytime:"
echo "    bash deploy.sh"
echo ""
echo "  ─── Required ~/.ssh/config entries ───────────────────"
echo "  Host guildenstern"
echo "      HostName <VM-IP-or-FQDN>"
echo "      User barelysmash"
echo "      IdentityFile ~/.ssh/your_key"
echo ""
echo "  Host guildenstern-ocelia"
echo "      HostName <same VM-IP-or-FQDN>"
echo "      User ocelia"
echo "      IdentityFile ~/.ssh/your_key"
echo ""
