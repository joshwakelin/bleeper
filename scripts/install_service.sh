#!/bin/bash
# scripts/install_service.sh
# Installs findmy-aws as a macOS background service (launchd).
# The poller will start on login and restart automatically if it crashes.
#
# Usage:
#   bash scripts/install_service.sh          # install
#   bash scripts/install_service.sh remove   # uninstall
#
set -e

GREEN='\033[0;32m'; RED='\033[0;31m'; BOLD='\033[1m'; RESET='\033[0m'

PLIST_NAME="com.findmy-aws.poller"
PLIST_PATH="$HOME/Library/LaunchAgents/${PLIST_NAME}.plist"
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
LOG_DIR="$REPO_DIR/logs"

# ── Remove ─────────────────────────────────────────────────────────────────────
if [ "$1" = "remove" ]; then
    launchctl unload "$PLIST_PATH" 2>/dev/null || true
    rm -f "$PLIST_PATH"
    echo -e "${GREEN}✓${RESET}  Service removed."
    exit 0
fi

# ── Install ────────────────────────────────────────────────────────────────────
mkdir -p "$LOG_DIR"

# Resolve python path
PYTHON=$(which python3)

cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${PLIST_NAME}</string>

    <key>ProgramArguments</key>
    <array>
        <string>${PYTHON}</string>
        <string>${REPO_DIR}/poller/poller.py</string>
    </array>

    <key>WorkingDirectory</key>
    <string>${REPO_DIR}</string>

    <key>EnvironmentVariables</key>
    <dict>
        <key>AWS_ENDPOINT</key>
        <string>${AWS_ENDPOINT}</string>
        <key>POLL_INTERVAL</key>
        <string>${POLL_INTERVAL:-60}</string>
        <key>KEYS_FILE</key>
        <string>${KEYS_FILE:-poller/keys.json}</string>
        <key>ANISETTE_URL</key>
        <string>${ANISETTE_URL:-http://localhost:6969}</string>
    </dict>

    <!-- Start on login -->
    <key>RunAtLoad</key>
    <true/>

    <!-- Restart if it crashes -->
    <key>KeepAlive</key>
    <true/>

    <!-- Logs -->
    <key>StandardOutPath</key>
    <string>${LOG_DIR}/poller.log</string>
    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/poller.error.log</string>
</dict>
</plist>
EOF

# Load .env first so env vars are available
[ -f "$REPO_DIR/.env" ] && export $(grep -v '^#' "$REPO_DIR/.env" | grep -v '^$' | xargs)

# Reload plist with env vars substituted
cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${PLIST_NAME}</string>

    <key>ProgramArguments</key>
    <array>
        <string>${PYTHON}</string>
        <string>${REPO_DIR}/poller/poller.py</string>
    </array>

    <key>WorkingDirectory</key>
    <string>${REPO_DIR}</string>

    <key>EnvironmentVariables</key>
    <dict>
        <key>AWS_ENDPOINT</key>
        <string>${AWS_ENDPOINT}</string>
        <key>POLL_INTERVAL</key>
        <string>${POLL_INTERVAL:-60}</string>
        <key>KEYS_FILE</key>
        <string>${KEYS_FILE:-poller/keys.json}</string>
        <key>ANISETTE_URL</key>
        <string>${ANISETTE_URL:-http://localhost:6969}</string>
    </dict>

    <key>RunAtLoad</key>
    <true/>

    <key>KeepAlive</key>
    <true/>

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/poller.log</string>
    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/poller.error.log</string>
</dict>
</plist>
EOF

launchctl unload "$PLIST_PATH" 2>/dev/null || true
launchctl load "$PLIST_PATH"

echo -e "${GREEN}✓${RESET}  Service installed and started."
echo ""
echo "  Logs : $LOG_DIR/poller.log"
echo "  Stop : launchctl unload $PLIST_PATH"
echo "  Remove: bash scripts/install_service.sh remove"
echo ""
echo -e "${BOLD}The poller will now run in the background and restart on login.${RESET}"
