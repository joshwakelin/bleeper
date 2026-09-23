#!/bin/bash
# scripts/start.sh
# Starts the bleeper poller. Activates venv automatically.
#
# Usage:
#   bash scripts/start.sh             # start polling
#   bash scripts/start.sh --keygen    # generate key pair instead
#
set -e

BOLD='\033[1m'; GREEN='\033[0;32m'; RED='\033[0;31m'; RESET='\033[0m'

cd "$(dirname "$0")/.."

# ── Load .env ──────────────────────────────────────────────────────────────────
if [ ! -f .env ]; then
    echo -e "${RED}${RESET}  .env not found. Run: bash scripts/setup.sh"
    exit 1
fi
export $(grep -v '^#' .env | grep -v '^$' | xargs 2>/dev/null) || true

# ── Activate venv ──────────────────────────────────────────────────────────────
VENV="${VENV_DIR:-.venv}"
if [ ! -f "$VENV/bin/activate" ]; then
    echo -e "${RED}${RESET}  Virtual environment not found at $VENV"
    echo "   Run: bash scripts/setup.sh"
    exit 1
fi
source "$VENV/bin/activate"

# ── Key generation mode ────────────────────────────────────────────────────────
if [ "$1" = "--keygen" ]; then
    python3 poller/generate_keys.py
    exit 0
fi

# ── Checks ─────────────────────────────────────────────────────────────────────
KEYS="${KEYS_FILE:-poller/keys.json}"
if [ ! -f "$KEYS" ]; then
    echo -e "${RED}${RESET}  Keys file not found: $KEYS"
    echo "   Run: bash scripts/start.sh --keygen"
    exit 1
fi

if ! curl -sf "${ANISETTE_URL:-http://localhost:6969}/" | grep -q "X-Apple-I-MD"; then
    echo -e "${RED}${RESET}  Anisette server not running."
    echo "   Run: docker start anisette-v3"
    exit 1
fi

echo -e "${GREEN}${RESET}  Anisette server OK"
echo -e "${GREEN}${RESET}  Keys: $KEYS"
echo -e "${GREEN}${RESET}  Endpoint: $AWS_ENDPOINT"
echo -e "${GREEN}${RESET}  Poll interval: ${POLL_INTERVAL:-60}s"
echo -e "${GREEN}${RESET}  Venv: $VENV"
echo ""
echo -e "${BOLD}Starting poller... (Ctrl+C to stop)${RESET}"
echo ""

# Fix SSL certs for Python 3.14 on macOS Homebrew
CERT_FILE=$(python3 -c "import certifi; print(certifi.where())" 2>/dev/null || true)
if [ -n "$CERT_FILE" ]; then
    export SSL_CERT_FILE="$CERT_FILE"
    export REQUESTS_CA_BUNDLE="$CERT_FILE"
fi

python3 poller/poller.py