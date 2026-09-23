#!/bin/bash
# scripts/view.sh — launch the bleeper terminal viewer
cd "$(dirname "$0")/.."

[ -f .env ] && export $(grep -v '^#' .env | grep -v '^$' | xargs 2>/dev/null) || true
VENV="${VENV_DIR:-.venv}"
[ -f "$VENV/bin/activate" ] && source "$VENV/bin/activate"

CERT_FILE=$(python3 -c "import certifi; print(certifi.where())" 2>/dev/null || true)
[ -n "$CERT_FILE" ] && export SSL_CERT_FILE="$CERT_FILE" REQUESTS_CA_BUNDLE="$CERT_FILE"

if [ "$1" = "--map" ]; then
    python3 viewer/map/server.py
else
    python3 viewer/view.py "$@"
fi