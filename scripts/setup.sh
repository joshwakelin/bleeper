#!/bin/bash
# scripts/setup.sh
# One-command first-time setup for bleeper.
# Installs dependencies, deploys AWS, then walks through adding the first device.
#
# Usage:
#   bash scripts/setup.sh
#
set -e
cd "$(dirname "$0")/.."

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BLUE='\033[0;34m'; BOLD='\033[1m'; DIM='\033[2m'; RESET='\033[0m'

ok()     { printf "  ${GREEN}ok${RESET}    $*\n"; }
divider(){ printf "  ${DIM}────────────────────────────────────────${RESET}\n"; }
err()    { printf "  ${RED}error${RESET}  $*\n"; exit 1; }
warn()   { printf "  ${YELLOW}warn${RESET}   $*\n"; }
note()   { printf "  ${BLUE}--${RESET}     $*\n"; }
header() { printf "\n${BOLD}==> $*${RESET}\n"; }

REPO_DIR="$(pwd)"
VENV_DIR="$REPO_DIR/.venv"
KEYS_FILE="${KEYS_FILE:-poller/keys.json}"

printf "${BOLD}"
echo "╔══════════════════════════════════════════╗"
echo "║  bleeper :: setup                        ║"
echo "╚══════════════════════════════════════════╝"
printf "${RESET}\n"

[[ "$OSTYPE" == "darwin"* ]] || err "bleeper requires macOS."

# ── [1/6] Homebrew ─────────────────────────────────────────────────────────────
header "[1/6] Homebrew"
if ! command -v brew &>/dev/null; then
    note "Installing Homebrew..."
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
    # Load Homebrew into PATH for the rest of this script session
    # (the installer adds it to .zprofile but that only takes effect in new shells)
    if [ -f "/opt/homebrew/bin/brew" ]; then
        eval "$(/opt/homebrew/bin/brew shellenv)"
        ok "Homebrew PATH loaded (Apple Silicon)."
    elif [ -f "/usr/local/bin/brew" ]; then
        eval "$(/usr/local/bin/brew shellenv)"
        ok "Homebrew PATH loaded (Intel)."
    fi
else
    ok "Homebrew already installed."
fi

# Ensure brew is in PATH even if it was already installed but not in current PATH
if ! command -v brew &>/dev/null; then
    [ -f "/opt/homebrew/bin/brew" ] && eval "$(/opt/homebrew/bin/brew shellenv)"
    [ -f "/usr/local/bin/brew" ]    && eval "$(/usr/local/bin/brew shellenv)"
fi

# ── [2/6] AWS CLI ──────────────────────────────────────────────────────────────
header "[2/6] AWS CLI"
if ! command -v aws &>/dev/null; then
    note "Installing AWS CLI..."
    brew install awscli
else
    ok "AWS CLI: $(aws --version 2>&1 | head -1)"
fi

if ! aws sts get-caller-identity &>/dev/null; then
    warn "AWS CLI not configured."
    echo ""
    echo "  Get credentials: AWS Console → IAM → Users → Security credentials → Create access key"
    echo ""
    printf "\n"
    printf "  ${BOLD}AWS credentials needed:${RESET}\n"
    note "Access Key ID     : from IAM → Users → Security credentials → Create access key"
    note "Secret Access Key : shown once at creation — copy it now"
    note "Default region    : ${BOLD}us-east-1${RESET}  (type this exactly)"
    note "Default output    : ${BOLD}json${RESET}"
    printf "\n"
    read -p "  Run 'aws configure' now? [Y/n] " choice
    if [[ ! "$choice" =~ ^[Nn]$ ]]; then
        aws configure
        # Verify region is correct — common mistake is us-east1 vs us-east-1
        CONFIGURED_REGION=$(aws configure get region 2>/dev/null)
        if [[ "$CONFIGURED_REGION" != *"-"* ]] || [[ "$CONFIGURED_REGION" == *"east1"* && "$CONFIGURED_REGION" != *"east-1"* ]]; then
            warn "Region '${CONFIGURED_REGION}' looks wrong. AWS regions use hyphens, e.g. us-east-1"
            note "Fix with: aws configure set region us-east-1"
            aws configure set region us-east-1
            ok "Region corrected to us-east-1"
        fi
    fi
else
    ok "AWS configured (account: $(aws sts get-caller-identity --query Account --output text))"
fi

# ── [3/6] Python venv ──────────────────────────────────────────────────────────
header "[3/6] Python virtual environment"
if ! command -v python3 &>/dev/null; then
    brew install python3
fi
ok "Python: $(python3 --version)"

if [ ! -d "$VENV_DIR" ]; then
    python3 -m venv "$VENV_DIR"
    ok "Virtual environment created."
fi

source "$VENV_DIR/bin/activate"
ok "Virtual environment activated."

pip install -q --upgrade pip
pip install -q -r poller/requirements.txt
# viewer deps (rich, boto3, requests) installed directly — no separate requirements file needed
pip install -q "rich>=13.0.0" "boto3>=1.26.0" "requests>=2.31.0" "certifi"
ok "Python packages installed."

# ── [4/6] Docker + anisette ────────────────────────────────────────────────────
header "[4/6] Docker + anisette server"

SKIP_DOCKER=false

if ! command -v docker &>/dev/null; then
    warn "Docker not found — required for anisette server (Apple authentication)."
    note "Download: https://www.docker.com/products/docker-desktop/"
    printf "\n"
    while true; do
        printf "  ${CYAN}[O]${RESET}  Open download page in browser\n"
        printf "  ${CYAN}[R]${RESET}  Retry  ${DIM}(choose after installing Docker)${RESET}\n"
        printf "  ${CYAN}[S]${RESET}  Skip   ${DIM}(Apple Find My won't work without Docker)${RESET}\n"
        printf "\n  > "
        read -r DOCKER_CHOICE
        case "$DOCKER_CHOICE" in
            o|O)
                python3 -c "import webbrowser; webbrowser.open('https://www.docker.com/products/docker-desktop/')"
                note "Press Enter after Docker is installed, then choose [R]..."
                read -r ;;
            r|R)
                if command -v docker &>/dev/null; then ok "Docker found."; break
                else warn "Still not found. Install Docker Desktop and retry."; fi ;;
            s|S)
                warn "Skipping Docker — re-run setup.sh after installing Docker."
                SKIP_DOCKER=true; break ;;
            *) warn "Enter O, R, or S." ;;
        esac
    done
else
    ok "Docker found."
fi

if ! $SKIP_DOCKER; then
    if docker ps | grep -q anisette; then
        ok "Anisette server already running."
    else
        docker rm -f anisette-v3 2>/dev/null || true
        note "Starting anisette server..."
        docker run -d \
            --name anisette-v3 \
            --restart always \
            -p 6969:6969 \
            dadoum/anisette-v3-server:latest \
            --host 0.0.0.0

        WAIT=0
        printf "  Waiting for anisette"
        until curl -sf http://localhost:6969/ | grep -q "X-Apple-I-MD"; do
            printf "."; sleep 3; WAIT=$((WAIT + 3))
            [ $WAIT -ge 90 ] && { echo ""; err "Anisette timed out."; }
        done
        echo ""
        ok "Anisette server running on :6969"
    fi
fi

# ── [5/6] pypush ───────────────────────────────────────────────────────────────
header "[5/6] pypush (Apple authentication)"
PYPUSH_DIR="$HOME/.bleeper/pypush"
if [ ! -d "$PYPUSH_DIR" ]; then
    mkdir -p "$HOME/.bleeper"
    git clone -q https://github.com/beeper/pypush "$PYPUSH_DIR"
    pip install -q "$PYPUSH_DIR/"
    ok "pypush installed."
else
    ok "pypush already installed."
fi

# ── [6/6] .env + deploy ────────────────────────────────────────────────────────
header "[6/6] Environment config + AWS deploy"

if [ ! -f .env ]; then
    cat > .env << 'ENVEOF'
AWS_ENDPOINT=
AWS_REGION=us-east-1
POLL_INTERVAL=60
KEYS_FILE=poller/keys.json
ANISETTE_URL=http://localhost:6969
ENVEOF
    ok "Created .env"
fi

# Save venv path
if grep -q "^VENV_DIR=" .env 2>/dev/null; then
    sed -i.bak "s|^VENV_DIR=.*|VENV_DIR=$VENV_DIR|" .env && rm -f .env.bak
else
    echo "" >> .env
    echo "VENV_DIR=$VENV_DIR" >> .env
fi
ok "Venv path saved."

# Deploy AWS if not already done
if ! grep -q "^AWS_ENDPOINT=https://" .env 2>/dev/null; then
    note "Deploying AWS infrastructure..."
    bash scripts/deploy.sh
else
    ok "AWS already deployed."
fi

# ── Add first device ────────────────────────────────────────────────────────────
printf "\n"
printf "${GREEN}${BOLD}Infrastructure ready.${RESET}\n"
printf "\n"

# ── Network selection ──────────────────────────────────────────────────────────
_detect_os_setup() {
    case "$(uname -s 2>/dev/null)" in
        Darwin*) echo "macos" ;;
        Linux*)  echo "linux" ;;
        *)       echo "windows" ;;
    esac
}
_OS=$(detect_os 2>/dev/null || _detect_os_setup)

SETUP_APPLE=false
SETUP_GOOGLE=true
[ "$_OS" = "macos" ] && SETUP_APPLE=true

while true; do
    clear
    printf "\n"
    printf "  ${BOLD}╔══════════════════════════════════════════╗${RESET}\n"
    printf "  ${BOLD}║  bleeper :: select tracking networks     ║${RESET}\n"
    printf "  ${BOLD}╚══════════════════════════════════════════╝${RESET}\n"
    printf "\n"
    printf "  Toggle networks on/off. Type ${CYAN}ok${RESET} when done.\n"
    printf "\n"
    divider

    if [ "$_OS" = "macos" ]; then
        $SETUP_APPLE \
            && printf "  ${CYAN}[1]${RESET}  Apple Find My     ${GREEN}${BOLD}● enabled${RESET}\n" \
            || printf "  ${CYAN}[1]${RESET}  Apple Find My     ${DIM}● disabled${RESET}\n"
    else
        printf "  ${DIM}[1]  Apple Find My     ● disabled  ${RESET}${RED}(requires macOS)${RESET}\n"
    fi

    $SETUP_GOOGLE \
        && printf "  ${CYAN}[2]${RESET}  Google FMDN       ${GREEN}${BOLD}● enabled${RESET}\n" \
        || printf "  ${CYAN}[2]${RESET}  Google FMDN       ${DIM}● disabled${RESET}\n"

    divider
    printf "\n"
    printf "  ${CYAN}[ok]${RESET}  Continue\n"
    printf "\n  > "
    read -r _NET_CHOICE

    case "$_NET_CHOICE" in
        1)
            if [ "$_OS" != "macos" ]; then
                warn "Apple Find My requires macOS."; sleep 1
            else
                $SETUP_APPLE && SETUP_APPLE=false || SETUP_APPLE=true
            fi
            ;;
        2) $SETUP_GOOGLE && SETUP_GOOGLE=false || SETUP_GOOGLE=true ;;
        ok|OK|"")
            if ! $SETUP_APPLE && ! $SETUP_GOOGLE; then
                warn "At least one network must be enabled."; sleep 1; continue
            fi
            break
            ;;
        *) warn "Enter 1, 2, or ok."; sleep 1 ;;
    esac
done

# Save to config
python3 - "$SETUP_APPLE" "$SETUP_GOOGLE" << 'PYEOF'
import json, sys, os
apple  = sys.argv[1].lower() == "true"
google = sys.argv[2].lower() == "true"
path   = "bleeper.config.json"
d = {}
if os.path.exists(path):
    try: d = json.load(open(path))
    except: pass
d.setdefault("networks",   {})["apple_findmy"] = apple
d["networks"]["google_fmdn"] = google
d.setdefault("clustering", {"radius_m": 200})
d.setdefault("map",        {"port": 7474, "refresh_interval_s": 30})
d.setdefault("poller",     {"poll_interval_s": 60})
d.setdefault("display",    {"tracker_dots": True, "stale_hours": 12})
with open(path, "w") as f:
    json.dump(d, f, indent=2)
parts = (["Apple Find My"] if apple else []) + (["Google FMDN"] if google else [])
print(f"  \033[0;32mok\033[0m    Networks: {' + '.join(parts)}")
PYEOF


# ── Install dependencies based on selected networks ────────────────────────────
header "[3.5/6] Installing dependencies"
printf "\n"

if $SETUP_GOOGLE; then
    if [ ! -d "$HOME/.bleeper/GoogleFindMyTools" ]; then
        note "Cloning GoogleFindMyTools..."
        mkdir -p "$HOME/.bleeper"
        git clone -q https://github.com/leonboe1/GoogleFindMyTools "$HOME/.bleeper/GoogleFindMyTools" \
            && ok "GoogleFindMyTools cloned." \
            || warn "Could not clone GoogleFindMyTools — install manually later."
    else
        note "GoogleFindMyTools already present — pulling latest..."
        git -C "$HOME/.bleeper/GoogleFindMyTools" pull -q 2>/dev/null && ok "GoogleFindMyTools up to date." || true
    fi
    # Patch GoogleFindMyTools to add FCM timeout and return values
    if [ -d "$HOME/.bleeper/GoogleFindMyTools" ]; then
        python3 scripts/patch_google_tools.py 2>/dev/null || warn "Could not patch GoogleFindMyTools."
    fi
fi

PKGS_SETUP=""
$SETUP_APPLE  && PKGS_SETUP="$PKGS_SETUP cryptography requests urllib3 findmy"
$SETUP_GOOGLE && PKGS_SETUP="$PKGS_SETUP undetected-chromedriver selenium gpsoauth beautifulsoup4 ecdsa protobuf aiohttp httpx h2 http_ece pyscrypt pycryptodomex pytz setuptools"

if [ -n "$PKGS_SETUP" ]; then
    note "Installing packages for selected networks..."
    printf "\n"
    for pkg in $PKGS_SETUP; do
        printf "  Installing %-35s " "$pkg..."
        pip install -q "$pkg" 2>/dev/null \
            && printf "${GREEN}ok${RESET}\n" \
            || printf "${YELLOW}warn - try manually: pip install $pkg${RESET}\n"
    done
    if $SETUP_GOOGLE; then
        printf "  Installing %-35s " "frida (optional)..."
        pip install -q frida 2>/dev/null \
            && printf "${GREEN}ok${RESET}\n" \
            || printf "${DIM}skipped (optional)${RESET}\n"
    fi
    printf "\n"
    ok "Dependencies installed."
fi

printf "\n"
printf "  Now let's name your first key pair.\n"
printf "\n"

# Inline device setup (same logic as menu.sh's setup_new_device)
printf "  Name for this key pair (e.g. 'keys', 'bag', 'bike'): "
read -r DEVICE_NAME
DEVICE_NAME="${DEVICE_NAME:-device-1}"
DEVICE_NAME=$(echo "$DEVICE_NAME" | tr '[:upper:]' '[:lower:]' | tr ' ' '-' | tr -cd '[:alnum:]-')

note "Generating key pair for '$DEVICE_NAME'..."

python3 - "$DEVICE_NAME" "$KEYS_FILE" << 'PYEOF'
import base64, hashlib, json, os, sys
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives import serialization

name     = sys.argv[1]
out_file = sys.argv[2]

existing = []
if os.path.exists(out_file):
    try:
        existing = json.load(open(out_file))
        if not isinstance(existing, list):
            existing = [existing]
    except Exception:
        existing = []

if any(k.get("name") == name for k in existing):
    print(f"ERROR: Device '{name}' already exists.")
    sys.exit(1)

private_key   = ec.generate_private_key(ec.SECP224R1())
priv_bytes    = private_key.private_numbers().private_value.to_bytes(28, "big")
adv_key_bytes = private_key.public_key().public_numbers().x.to_bytes(28, "big")
pub_bytes     = private_key.public_key().public_bytes(
    serialization.Encoding.X962, serialization.PublicFormat.CompressedPoint)

keypair = {
    "name":        name,
    "private_key": base64.b64encode(priv_bytes).decode(),
    "public_key":  base64.b64encode(pub_bytes).decode(),
    "adv_key_b64": base64.b64encode(adv_key_bytes).decode(),
    "adv_key_hex": adv_key_bytes.hex(),
    "key_id":      base64.b64encode(hashlib.sha256(adv_key_bytes).digest()).decode(),
}

os.makedirs(os.path.dirname(out_file) if os.path.dirname(out_file) else ".", exist_ok=True)
existing.append(keypair)
with open(out_file, "w") as f:
    json.dump(existing, f, indent=2)

print(f"OK: key saved for '{name}'")
PYEOF

ok "Key pair generated."

# Sync trackers.json
python3 - << PYEOF
import json, os
from pathlib import Path

keys_file    = "$KEYS_FILE"
tracker_file = "viewer/trackers.json"
colors = ["cyan","green","yellow","magenta","blue","red","bright_cyan","bright_green"]
emojis = ["📍","🔵","🟢","🟡","🔴","🟣","⚡","🌟"]

try:
    keys = json.load(open(keys_file))
    if not isinstance(keys, list): keys = [keys]
except Exception:
    keys = []

existing = {}
if os.path.exists(tracker_file):
    try:
        for t in json.load(open(tracker_file)):
            existing[t["device_name"]] = t
    except Exception:
        pass

trackers = []
for i, k in enumerate(keys):
    name = k.get("name", f"device-{i+1}")
    trackers.append(existing.get(name, {
        "device_name": name,
        "label":       name.replace("-"," ").title(),
        "color":       colors[i % len(colors)],
        "emoji":       emojis[i % len(emojis)],
    }))

os.makedirs("viewer", exist_ok=True)
with open(tracker_file, "w") as f:
    json.dump(trackers, f, indent=2)
PYEOF

ok "trackers.json updated."

# Detect and register Feather
printf "\n"
printf "  ${BOLD}Plug in your Feather nRF52840 via USB.${RESET}\n"
printf "  Waiting for device"

WAITED=0
FEATHER_LINE=""
while [ $WAITED -lt 30 ]; do
    FEATHER_LINE=$(python3 - << 'PYEOF' 2>/dev/null
import subprocess, json, glob
try:
    out  = subprocess.check_output(["system_profiler","SPUSBDataType","-json"], stderr=subprocess.DEVNULL).decode()
    data = json.loads(out)
except Exception:
    exit(0)

def walk(items):
    for item in items:
        name   = item.get("_name","")
        serial = item.get("serial_num","").strip()
        if serial and any(k in name.lower() for k in ["feather","adafruit","nrf52","cdc","serial","arduino"]):
            ports = sorted(glob.glob("/dev/cu.usbmodem*"))
            print(f"{ports[0] if ports else 'unknown'}|{serial}|{name}")
            return
        if "_items" in item:
            walk(item["_items"])

if isinstance(data, dict):
    for v in data.values():
        if isinstance(v, list): walk(v)
elif isinstance(data, list):
    walk(data)
PYEOF
    )
    [ -n "$FEATHER_LINE" ] && break
    printf "."
    sleep 1
    WAITED=$((WAITED + 1))
done
printf "\n"

DEVICE_REGISTRY="poller/devices.json"

if [ -n "$FEATHER_LINE" ]; then
    PORT=$(echo "$FEATHER_LINE"   | cut -d'|' -f1)
    SERIAL=$(echo "$FEATHER_LINE" | cut -d'|' -f2)
    BOARD=$(echo "$FEATHER_LINE"  | cut -d'|' -f3)
    ok "Detected: $BOARD (serial: $SERIAL)"

    # Register
    python3 - "$SERIAL" "$DEVICE_NAME" "$BOARD" "$DEVICE_REGISTRY" << 'PYEOF'
import json, sys, os
serial, key_name, board, path = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
d = {}
if os.path.exists(path):
    try: d = json.load(open(path))
    except Exception: pass
d[serial] = {"key_name": key_name, "board_type": board}
with open(path, "w") as f:
    json.dump(d, f, indent=2)
print(f"Registered: serial {serial} → '{key_name}'")
PYEOF
    ok "Device registered."

    printf "\n"
    printf "  ${BOLD}Flash firmware now?${RESET} [Y/n] "
    read -r DO_FLASH
    if [[ ! "$DO_FLASH" =~ ^[Nn] ]]; then
        bash scripts/flash.sh
    fi
else
    warn "No Feather detected within 30s."
    note "You can flash firmware later from the main menu → 'Reflash firmware'."
fi

printf "\n"
printf "${GREEN}${BOLD}Setup complete!${RESET}\n"
printf "\n"
printf "  Run the main menu:\n"
printf "    bash scripts/menu.sh\n"
printf "\n"