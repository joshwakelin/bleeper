#!/bin/bash
# scripts/menu.sh — bleeper main menu
# Cross-platform: macOS + Linux. Windows support partial (no Apple Find My, no flash).
cd "$(dirname "$0")/.."

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; DIM='\033[2m'; RESET='\033[0m'; CYAN='\033[0;36m'

ok()     { printf "  ${GREEN}ok${RESET}    $*\n"; }
err()    { printf "  ${RED}error${RESET}  $*\n" >&2; }
warn()   { printf "  ${YELLOW}warn${RESET}   $*\n"; }
note()   { printf "  ${BLUE}--${RESET}     $*\n"; }
header() { printf "\n${BOLD}==> $*${RESET}\n"; }
divider(){ printf "  ${DIM}────────────────────────────────────────${RESET}\n"; }

[ -f .env ] && export $(grep -v '^#' .env | grep -v '^$' | xargs 2>/dev/null) || true
VENV="${VENV_DIR:-.venv}"
[ -f "$VENV/bin/activate" ] && source "$VENV/bin/activate"

KEYS_FILE="${KEYS_FILE:-poller/keys.json}"
DEVICE_REGISTRY="poller/devices.json"
CONFIG_FILE="bleeper.config.json"

# ── OS detection ────────────────────────────────────────────────────────────────
detect_os() {
    case "$(uname -s 2>/dev/null || echo Windows)" in
        Darwin*)  echo "macos" ;;
        Linux*)   echo "linux" ;;
        MINGW*|MSYS*|CYGWIN*|Windows*) echo "windows" ;;
        *)        echo "unknown" ;;
    esac
}
OS=$(detect_os)
IS_MAC=false;   [ "$OS" = "macos" ]   && IS_MAC=true
IS_LINUX=false; [ "$OS" = "linux" ]   && IS_LINUX=true
IS_WIN=false;   [ "$OS" = "windows" ] && IS_WIN=true

# ── Config helpers ───────────────────────────────────────────────────────────────
config_get() {
    local key="$1" default="$2"
    python3 -c "
import json, os
try:
    d = json.load(open('$CONFIG_FILE'))
    parts = '$key'.split('.')
    v = d
    for p in parts: v = v[p]
    print(v)
except: print('$default')
" 2>/dev/null
}

config_set() {
    local key="$1" value="$2"
    python3 - "$key" "$value" "$CONFIG_FILE" << 'PYEOF'
import json, sys, os
key, value, path = sys.argv[1], sys.argv[2], sys.argv[3]
d = {}
if os.path.exists(path):
    try: d = json.load(open(path))
    except: pass
# Navigate/create nested keys
parts = key.split('.')
node = d
for p in parts[:-1]:
    if p not in node or not isinstance(node[p], dict):
        node[p] = {}
    node = node[p]
# Try to parse as bool/int/float
if value.lower() == 'true': value = True
elif value.lower() == 'false': value = False
else:
    try: value = int(value)
    except:
        try: value = float(value)
        except: pass
node[parts[-1]] = value
with open(path, 'w') as f:
    json.dump(d, f, indent=2)
print('ok')
PYEOF
}

init_config() {
    [ -f "$CONFIG_FILE" ] && return
    python3 - "$CONFIG_FILE" << 'PYEOF'
import json, sys
path = sys.argv[1]
d = {
    "networks": {"apple_findmy": True, "google_fmdn": True},
    "clustering": {"radius_m": 200},
    "map": {"port": 7474, "refresh_interval_s": 30},
    "poller": {"poll_interval_s": 60},
    "display": {"tracker_dots": True, "stale_hours": 12}
}
with open(path, 'w') as f:
    json.dump(d, f, indent=2)
PYEOF
}

# ── USB device detection (cross-platform via pyserial) ──────────────────────────
detect_plugged_device() {
    python3 scripts/detect_device.py 2>/dev/null
}

key_for_serial() {
    local serial="$1"
    [ -f "$DEVICE_REGISTRY" ] || { echo ""; return; }
    python3 -c "
import json
try:
    d = json.load(open('$DEVICE_REGISTRY'))
    print(d.get('$serial', {}).get('key_name', ''))
except: print('')
" 2>/dev/null
}

bound_key_names() {
    [ -f "$DEVICE_REGISTRY" ] || return
    python3 -c "
import json
try:
    d = json.load(open('$DEVICE_REGISTRY'))
    for v in d.values(): print(v.get('key_name',''))
except: pass
" 2>/dev/null
}

# ── Networks enabled for a key ───────────────────────────────────────────────────
networks_for_key() {
    local key_name="$1"
    python3 - "$key_name" "$KEYS_FILE" << 'PYEOF'
import json, sys
name, kf = sys.argv[1], sys.argv[2]
try:
    keys = json.load(open(kf))
    if not isinstance(keys, list): keys = [keys]
    for k in keys:
        if k.get('name') == name:
            nets = k.get('networks', {'apple_findmy': True, 'google_fmdn': True})
            parts = []
            if nets.get('apple_findmy', True): parts.append('Apple')
            if nets.get('google_fmdn', True):  parts.append('Google')
            print(', '.join(parts) if parts else 'none')
            sys.exit(0)
except: pass
print('Apple, Google')
PYEOF
}

sync_trackers_json() {
    [ -f "$KEYS_FILE" ] || return
    python3 - << PYEOF 2>/dev/null
import json, os
colors = ["cyan","green","yellow","magenta","blue","red","bright_cyan","bright_green","bright_yellow"]
emojis = ["📍","🔵","🟢","🟡","🔴","🟣","⚡","🌟","💎"]
try:
    keys = json.load(open("$KEYS_FILE"))
    if not isinstance(keys, list): keys = [keys]
except: keys = []
existing = {}
if os.path.exists("viewer/trackers.json"):
    try:
        for t in json.load(open("viewer/trackers.json")):
            existing[t["device_name"]] = t
    except: pass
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
with open("viewer/trackers.json", "w") as f:
    json.dump(trackers, f, indent=2)
PYEOF
}

is_setup_done() {
    [ -f "$VENV/bin/activate" ]                       || return 1
    [ -f .env ]                                        || return 1
    grep -q "^AWS_ENDPOINT=https://" .env 2>/dev/null || return 1
    return 0
}

check_poller()        { pgrep -f "poller/poller.py"         > /dev/null 2>&1 && echo "running" || echo "stopped"; }
check_google_poller() { pgrep -f "poller/google_poller.py"  > /dev/null 2>&1 && echo "running" || echo "stopped"; }
check_anisette()      {
    if curl -sf "${ANISETTE_URL:-http://localhost:6969}/" 2>/dev/null | grep -q "X-Apple-I-MD"; then
        echo "running"
    else
        if command -v docker &>/dev/null && docker ps -a --format "{{.Names}}" 2>/dev/null | grep -q "^anisette-v3$"; then
            docker start anisette-v3 > /dev/null 2>&1 || true
            sleep 2
            curl -sf "${ANISETTE_URL:-http://localhost:6969}/" 2>/dev/null | grep -q "X-Apple-I-MD" && echo "running" || echo "stopped"
        else
            echo "stopped"
        fi
    fi
}

check_apple_auth() {
    local session="poller/session.json"
    [ -f "$session" ] && echo "authenticated" || echo "not authenticated"
}

check_google_auth() {
    local secrets="$HOME/.bleeper/GoogleFindMyTools/Auth/secrets.json"
    if [ ! -f "$secrets" ]; then
        echo "not authenticated"; return
    fi
    # Print result directly from python — avoids $? being clobbered by if/case
    python3 - "$secrets" << 'PYEOF'
import json, sys
path = sys.argv[1]
try:
    d = json.load(open(path))
    if d.get("aas_token"):
        print("authenticated")
    elif d.get("oauth_token"):
        print("partial auth")
    else:
        print("not authenticated")
except Exception:
    print("not authenticated")
PYEOF
}

check_google_deps() {
    python3 -c "
import importlib.util, sys
# Map import names to what we actually check
checks = [
    'undetected_chromedriver', 'selenium', 'gpsoauth', 'bs4',
    'cryptography', 'ecdsa', 'aiohttp', 'httpx', 'h2',
    'http_ece', 'pyscrypt', 'Cryptodome', 'pytz',
]
# protobuf imports as google.protobuf
try:
    import google.protobuf
except ImportError:
    sys.exit(1)
missing = [p for p in checks if importlib.util.find_spec(p) is None]
sys.exit(0 if not missing else 1)
" 2>/dev/null && echo "ok" || echo "missing"
}

status_dot() {
    case "$1" in
        running|ok|authenticated)  printf "${GREEN}${BOLD}●${RESET}" ;;
        stopped|error|missing)     printf "${RED}${BOLD}●${RESET}" ;;
        warn|"not authenticated")  printf "${YELLOW}${BOLD}●${RESET}" ;;
        *)                         printf "${DIM}●${RESET}" ;;
    esac
}

# ── Restart services after key change ───────────────────────────────────────────
restart_services_after_key_change() {
    printf "\n"
    APPLE_WAS_RUNNING=false; GOOGLE_WAS_RUNNING=false; MAP_WAS_RUNNING=false
    pgrep -f "poller/poller.py"        > /dev/null 2>&1 && APPLE_WAS_RUNNING=true
    pgrep -f "poller/google_poller.py" > /dev/null 2>&1 && GOOGLE_WAS_RUNNING=true
    pgrep -f "viewer/map/server.py"    > /dev/null 2>&1 && MAP_WAS_RUNNING=true

    if $APPLE_WAS_RUNNING; then
        note "Restarting Apple poller..."
        { pkill -f "poller/poller.py" 2>/dev/null || true; } 2>/dev/null
        sleep 1
        CERT_FILE=$(python3 -c "import certifi; print(certifi.where())" 2>/dev/null || true)
        [ -n "$CERT_FILE" ] && export SSL_CERT_FILE="$CERT_FILE" REQUESTS_CA_BUNDLE="$CERT_FILE"
        mkdir -p logs
        { nohup python3 poller/poller.py >> logs/poller.log 2>&1 & } 2>/dev/null
        sleep 2; pgrep -f "poller/poller.py" > /dev/null 2>&1 && ok "Apple poller restarted." || warn "Apple poller failed to restart."
    fi
    if $GOOGLE_WAS_RUNNING; then
        note "Restarting Google poller..."
        pkill -f "poller/google_poller.py" 2>/dev/null || true; sleep 1
        nohup python3 poller/google_poller.py >> logs/google_poller.log 2>&1 &
        sleep 2; pgrep -f "poller/google_poller.py" > /dev/null 2>&1 && ok "Google poller restarted." || warn "Google poller failed to restart."
    fi
    if $MAP_WAS_RUNNING; then
        note "Restarting map server..."
        pkill -f "viewer/map/server.py" 2>/dev/null || true; sleep 1
        _MAP_PORT=$(python3 -c "import json,os; d=json.load(open('bleeper.config.json')) if os.path.exists('bleeper.config.json') else {}; print(d.get('map',{}).get('port',7474))" 2>/dev/null || echo 7474)
        MAP_PORT=$_MAP_PORT nohup python3 viewer/map/server.py >> logs/map.log 2>&1 &
        sleep 2; pgrep -f "viewer/map/server.py" > /dev/null 2>&1 && ok "Map server restarted." || true
    fi
}

# ════════════════════════════════════════════════════════════════════════════════
# POLLER MENU
# ════════════════════════════════════════════════════════════════════════════════
poller_menu() {
    while true; do
        clear
        printf "\n"
        printf "  ${BOLD}╔══════════════════════════════════════════╗${RESET}\n"
        printf "  ${BOLD}║  bleeper :: pollers                      ║${RESET}\n"
        printf "  ${BOLD}╚══════════════════════════════════════════╝${RESET}\n"
        printf "\n"

        APPLE_STATUS=$(check_poller)
        GOOGLE_STATUS=$(check_google_poller)
        APPLE_AUTH=$(check_apple_auth)
        GOOGLE_AUTH=$(check_google_auth)
        GOOGLE_DEPS=$(check_google_deps)
        ANISETTE=$(check_anisette)

        APPLE_NET=$(config_get "networks.apple_findmy" "true")
        GOOGLE_NET=$(config_get "networks.google_fmdn" "true")

        printf "  ${BOLD}Network pollers${RESET}\n"
        divider

        # Apple Find My
        if $IS_MAC; then
            if [ "$APPLE_NET" = "True" ] || [ "$APPLE_NET" = "true" ]; then
                printf "  $(status_dot $APPLE_STATUS)  Apple Find My     ${DIM}${APPLE_STATUS}${RESET}  ${DIM}· anisette: ${ANISETTE}${RESET}\n"
            else
                printf "  ${DIM}●  Apple Find My     disabled in config${RESET}\n"
            fi
        else
            printf "  ${DIM}●  Apple Find My     (requires macOS)${RESET}\n"
        fi

        # Google FMDN
        if [ "$GOOGLE_NET" = "True" ] || [ "$GOOGLE_NET" = "true" ]; then
            if [ "$GOOGLE_DEPS" = "ok" ]; then
                printf "  $(status_dot $GOOGLE_STATUS)  Google FMDN       ${DIM}${GOOGLE_STATUS}${RESET}  ${DIM}· auth: ${GOOGLE_AUTH}${RESET}\n"
            else
                printf "  ${RED}${BOLD}●${RESET}  Google FMDN       ${DIM}dependencies missing${RESET}\n"
            fi
        else
            printf "  ${DIM}●  Google FMDN       disabled in config${RESET}\n"
        fi

        divider
        printf "\n"
        printf "  ${BOLD}Actions${RESET}\n"

        # Apple actions — [1] cycles through: not-auth → authenticate, auth → start/stop
        if $IS_MAC && ([ "$APPLE_NET" = "True" ] || [ "$APPLE_NET" = "true" ]); then
            if [ "$APPLE_AUTH" = "not authenticated" ]; then
                printf "  ${CYAN}[1]${RESET}  Authenticate Apple  ${YELLOW}${BOLD}● session missing${RESET}\n"
            elif [ "$APPLE_STATUS" = "running" ]; then
                printf "  ${CYAN}[1]${RESET}  Stop Apple poller\n"
            else
                printf "  ${CYAN}[1]${RESET}  Start Apple poller\n"
            fi
        else
            printf "  ${DIM}[1]  Apple poller    $([ "$OS" != "macos" ] && echo "(requires macOS)" || echo "(disabled in config)")${RESET}\n"
        fi

        # Google actions — [2] cycles through: no-deps → install, not-auth → authenticate, running → stop, stopped → start
        if [ "$GOOGLE_NET" = "True" ] || [ "$GOOGLE_NET" = "true" ]; then
            if [ "$GOOGLE_DEPS" != "ok" ]; then
                printf "  ${CYAN}[2]${RESET}  Install Google deps\n"
            elif [ "$GOOGLE_AUTH" != "authenticated" ]; then
                printf "  ${CYAN}[2]${RESET}  Authenticate Google  ${YELLOW}${BOLD}● session missing${RESET}\n"
            elif [ "$GOOGLE_STATUS" = "running" ]; then
                printf "  ${CYAN}[2]${RESET}  Stop Google poller\n"
            else
                printf "  ${CYAN}[2]${RESET}  Start Google poller\n"
            fi
        else
            printf "  ${DIM}[2]  Google poller    (disabled in config)${RESET}\n"
        fi

        printf "  ${CYAN}[3]${RESET}  View Apple logs   ${DIM}(tail -f logs/poller.log)${RESET}\n"
        printf "  ${CYAN}[4]${RESET}  View Google logs  ${DIM}(tail -f logs/google_poller.log)${RESET}\n"
        printf "  ${CYAN}[B]${RESET}  Back\n"
        printf "\n  ${DIM}> ${RESET}"
        read -r choice

        case "$choice" in
            1)
                if ! $IS_MAC; then warn "Apple Find My requires macOS."; sleep 2; continue; fi
                if ! ([ "$APPLE_NET" = "True" ] || [ "$APPLE_NET" = "true" ]); then warn "Apple Find My is disabled in config."; sleep 2; continue; fi
                if [ "$APPLE_AUTH" = "not authenticated" ]; then
                    _authenticate_apple
                elif [ "$APPLE_STATUS" = "running" ]; then
                    { pkill -f "poller/poller.py" 2>/dev/null && ok "Apple poller stopped." || warn "Was not running."; } 2>/dev/null
                    sleep 1
                else
                    _start_apple_poller
                fi
                ;;
            2)
                if ! ([ "$GOOGLE_NET" = "True" ] || [ "$GOOGLE_NET" = "true" ]); then warn "Google FMDN disabled in config."; sleep 2; continue; fi
                if [ "$GOOGLE_DEPS" != "ok" ]; then
                    _install_google_deps
                elif [ "$GOOGLE_AUTH" != "authenticated" ]; then
                    _authenticate_google
                elif [ "$GOOGLE_STATUS" = "running" ]; then
                    { pkill -f "poller/google_poller.py" 2>/dev/null && ok "Google poller stopped." || warn "Was not running."; } 2>/dev/null
                    sleep 1
                else
                    _start_google_poller
                fi
                ;;
            3)
                clear; printf "\n  ${BOLD}Apple poller logs${RESET}  ${DIM}(Ctrl+C to stop)${RESET}\n\n"
                tail -f logs/poller.log 2>/dev/null || warn "No logs yet."
                ;;
            4)
                clear; printf "\n  ${BOLD}Google poller logs${RESET}  ${DIM}(Ctrl+C to stop)${RESET}\n\n"
                tail -f logs/google_poller.log 2>/dev/null || warn "No logs yet."
                ;;

            b|B|"") return ;;
            *) warn "Invalid choice."; sleep 1 ;;
        esac
    done
}

_authenticate_apple() {
    printf "\n"
    note "Deleting any existing Apple session..."
    rm -f poller/session.json
    printf "\n"
    python3 scripts/_apple_login.py
    if [ $? -eq 0 ]; then
        ok "Apple authentication successful."
        printf "\n"
        note "Starting Apple poller..."
        _start_apple_poller
    else
        err "Apple authentication failed."
        printf "\n  Press Enter to continue..."; read -r
    fi
}

_start_apple_poller() {
    SESSION_FILE="poller/session.json"
    if [ ! -f "$SESSION_FILE" ]; then
        warn "No Apple session found — authentication required."
        printf "\n"
        python3 scripts/_apple_login.py
        [ $? -ne 0 ] && { err "Authentication failed."; printf "\n  Press Enter to continue..."; read -r; return; }
        ok "Authenticated."
    else
        ok "Apple session found."
    fi
    mkdir -p logs
    CERT_FILE=$(python3 -c "import certifi; print(certifi.where())" 2>/dev/null || true)
    [ -n "$CERT_FILE" ] && export SSL_CERT_FILE="$CERT_FILE" REQUESTS_CA_BUNDLE="$CERT_FILE"
    nohup python3 poller/poller.py >> logs/poller.log 2>&1 &
    # Auto-start battery monitor
    if ! pgrep -f "battery_monitor.py" > /dev/null 2>&1; then
        nohup python3 scripts/battery_monitor.py >> logs/battery.log 2>&1 &
    fi
    sleep 2
    pgrep -f "poller/poller.py" > /dev/null 2>&1 && ok "Apple poller started." || err "Apple poller failed to start."
    printf "\n  Press Enter to continue..."; read -r
}

_start_google_poller() {
    mkdir -p logs

    note "Checking Google FMDN status..."

    # Find keys that have Google enabled but no EID provisioned yet
    UNPROVISIONED=$(python3 - "$KEYS_FILE" << 'PYEOF' 2>/dev/null
import json, sys, os
kf = sys.argv[1]
try:
    keys = json.load(open(kf))
    if not isinstance(keys, list): keys = [keys]
    names = [k.get("name","") for k in keys
             if k.get("networks", {}).get("google_fmdn", True)
             and not k.get("google_eid_hex")]
    print("
".join(names))
except: pass
PYEOF
)

    if [ -n "$UNPROVISIONED" ]; then
        printf "\n"
        note "Found unprovisioned Google FMDN keys — provisioning now..."
        printf "\n"
        while IFS= read -r KEY_NAME; do
            [ -z "$KEY_NAME" ] && continue
            note "Provisioning '$KEY_NAME'..."
            "$VENV/bin/python3" scripts/google_provision.py "$KEY_NAME"                 --keys-file "$KEYS_FILE"                 --device-label "$KEY_NAME" 2>&1
            if [ $? -eq 0 ]; then
                ok "'$KEY_NAME' provisioned."
            else
                warn "'$KEY_NAME' provisioning failed — may need re-authentication."
                note "Trying re-authentication..."
                rm -f "$HOME/.bleeper/GoogleFindMyTools/Auth/secrets.json"
                python3 scripts/google_login.py
                if [ $? -eq 0 ]; then
                    ok "Re-authenticated. Retrying provision..."
                    "$VENV/bin/python3" scripts/google_provision.py "$KEY_NAME"                         --keys-file "$KEYS_FILE"                         --device-label "$KEY_NAME" 2>&1
                    [ $? -eq 0 ] && ok "'$KEY_NAME' provisioned after re-auth."                                || warn "'$KEY_NAME' still failed — skipping."
                fi
            fi
        done <<< "$UNPROVISIONED"
        printf "\n"
        note "Provisioning complete. You may want to reflash firmware."
        note "Reflash now? [Y/n] "
        read -r DO_REFLASH
        if [[ ! "$DO_REFLASH" =~ ^[Nn]$ ]]; then
            bash scripts/flash.sh
            restart_services_after_key_change "google provision"
        fi
    fi

    # Start the poller
    VENV="${VENV_DIR:-.venv}"
    nohup "$VENV/bin/python3" poller/google_poller.py >> logs/google_poller.log 2>&1 &
    sleep 3
    if pgrep -f "poller/google_poller.py" > /dev/null 2>&1; then
        ok "Google poller started."
    else
        err "Google poller failed to start. Last log:"
        tail -10 logs/google_poller.log 2>/dev/null | while IFS= read -r line; do
            printf "  ${DIM}%s${RESET}\n" "$line"
        done
    fi
    printf "\n  Press Enter to continue..."; read -r
}

# ── Dependency map ──────────────────────────────────────────────────────────────
# Maps: import_name → pip_package_name
# protobuf imports as google.protobuf, frida needs special handling
APPLE_DEPS="cryptography:cryptography requests:requests urllib3:urllib3 findmy:findmy"
GOOGLE_DEPS="undetected_chromedriver:undetected-chromedriver selenium:selenium gpsoauth:gpsoauth bs4:beautifulsoup4 cryptography:cryptography ecdsa:ecdsa google.protobuf:protobuf aiohttp:aiohttp httpx:httpx h2:h2 http_ece:http_ece pyscrypt:pyscrypt Cryptodome:pycryptodomex pytz:pytz"
# frida handled separately (native compilation, optional for basic polling)

_check_deps_display() {
    # Args: apple_enabled google_enabled
    local APPLE_EN="$1" GOOGLE_EN="$2"
    python3 - "$APPLE_EN" "$GOOGLE_EN" "$APPLE_DEPS" "$GOOGLE_DEPS" << 'PYEOF'
import importlib, sys

apple_en  = sys.argv[1].lower() == "true"
google_en = sys.argv[2].lower() == "true"

def parse_deps(s):
    result = {}
    for item in s.split():
        if ':' in item:
            mod, pkg = item.split(':', 1)
            result[mod] = pkg
    return result

apple_deps  = parse_deps(sys.argv[3])
google_deps = parse_deps(sys.argv[4])

GREEN="[0;32m"; RED="[0;31m"; DIM="[2m"; BOLD="[1m"; CYAN="[0;36m"; RESET="[0m"

def check(mod):
    try:
        parts = mod.split('.')
        spec = importlib.util.find_spec(parts[0])
        if spec is None: return False
        if len(parts) > 1:
            import importlib as il
            m = il.import_module(parts[0])
            return hasattr(m, parts[1]) or True  # google.protobuf — just check top level
        return True
    except Exception:
        return False

missing_apple = []
missing_google = []

# Apple section
if apple_en:
    print(f"
  {BOLD}Apple Find My{RESET}")
    print(f"  {'─'*36}")
    for mod, pkg in apple_deps.items():
        found = check(mod)
        if found:
            print(f"  {GREEN}ok{RESET}      {pkg}")
        else:
            print(f"  {RED}missing{RESET} {pkg}")
            missing_apple.append(pkg)
else:
    print(f"
  {DIM}Apple Find My  (disabled){RESET}")
    for mod, pkg in apple_deps.items():
        print(f"  {DIM}──      {pkg}  inactive{RESET}")

# Google section
if google_en:
    print(f"
  {BOLD}Google FMDN{RESET}")
    print(f"  {'─'*36}")
    for mod, pkg in google_deps.items():
        found = check(mod)
        if found:
            print(f"  {GREEN}ok{RESET}      {pkg}")
        else:
            print(f"  {RED}missing{RESET} {pkg}")
            missing_google.append(pkg)
    # frida — optional
    try:
        import frida
        print(f"  {GREEN}ok{RESET}      frida  {DIM}(optional){RESET}")
    except ImportError:
        print(f"  {DIM}──      frida  optional — skip if install fails{RESET}")
else:
    print(f"
  {DIM}Google FMDN  (disabled){RESET}")
    for mod, pkg in google_deps.items():
        print(f"  {DIM}──      {pkg}  inactive{RESET}")

all_missing = missing_apple + missing_google
if all_missing:
    print(f"
  {RED}Missing: {', '.join(all_missing)}{RESET}")
    sys.exit(1)
else:
    print(f"
  {GREEN}All required dependencies installed.{RESET}")
    sys.exit(0)
PYEOF
}

_install_deps() {
    local APPLE_EN="$1" GOOGLE_EN="$2"
    printf "
"

    # Clone GoogleFindMyTools if Google enabled and not present
    if ([ "$GOOGLE_EN" = "true" ] || [ "$GOOGLE_EN" = "True" ]) && [ ! -d "$HOME/.bleeper/GoogleFindMyTools" ]; then
        note "Cloning GoogleFindMyTools..."
        mkdir -p "$HOME/.bleeper"
        git clone -q https://github.com/leonboe1/GoogleFindMyTools "$HOME/.bleeper/GoogleFindMyTools" \
            && ok "GoogleFindMyTools cloned." \
            || { err "Failed to clone GoogleFindMyTools."; return 1; }
        python3 scripts/patch_google_tools.py 2>/dev/null || true
    fi

    # Build pip install list
    PKGS_TO_INSTALL=""
    if [ "$APPLE_EN" = "true" ] || [ "$APPLE_EN" = "True" ]; then
        PKGS_TO_INSTALL="cryptography requests urllib3 findmy"
    fi
    if [ "$GOOGLE_EN" = "true" ] || [ "$GOOGLE_EN" = "True" ]; then
        PKGS_TO_INSTALL="$PKGS_TO_INSTALL undetected-chromedriver selenium gpsoauth beautifulsoup4 ecdsa protobuf aiohttp httpx h2 http_ece pyscrypt pycryptodomex pytz setuptools"
    fi

    if [ -n "$PKGS_TO_INSTALL" ]; then
        note "Installing packages..."
        printf "
"
        # Install one by one so one failure doesn'''t block others
        for pkg in $PKGS_TO_INSTALL; do
            printf "  Installing %-30s " "$pkg..."
            if pip install -q "$pkg" 2>/dev/null; then
                printf "${GREEN}ok${RESET}
"
            else
                printf "${YELLOW}warn${RESET}
"
                warn "  Could not install $pkg — try manually: pip install $pkg"
            fi
        done

        # frida separately (optional, may need Xcode tools)
        if [ "$GOOGLE_EN" = "true" ] || [ "$GOOGLE_EN" = "True" ]; then
            printf "  Installing %-30s " "frida (optional)..."
            pip install -q frida 2>/dev/null                 && printf "${GREEN}ok${RESET}
"                 || printf "${DIM}skipped (optional)${RESET}
"
        fi
    fi

    printf "
"
    ok "Dependency installation complete."
}

_install_google_deps() {
    local APPLE_NET=$(config_get "networks.apple_findmy" "true")
    local GOOGLE_NET=$(config_get "networks.google_fmdn" "true")

    clear
    printf "
"
    printf "  ${BOLD}╔══════════════════════════════════════════╗${RESET}
"
    printf "  ${BOLD}║  bleeper :: dependencies                 ║${RESET}
"
    printf "  ${BOLD}╚══════════════════════════════════════════╝${RESET}
"
    printf "
"

    _check_deps_display "$APPLE_NET" "$GOOGLE_NET"
    DEPS_OK=$?

    printf "
"
    divider
    if [ $DEPS_OK -eq 0 ]; then
        ok "All dependencies satisfied."
        printf "
  Press Enter to continue..."; read -r; return
    fi

    printf "  ${CYAN}[I]${RESET}  Install missing
"
    printf "  ${CYAN}[B]${RESET}  Back
"
    printf "
  > "
    read -r INST_CHOICE

    if [[ "$INST_CHOICE" =~ ^[Ii]$ ]]; then
        _install_deps "$APPLE_NET" "$GOOGLE_NET"
        printf "
"
        if [ "$GOOGLE_NET" = "true" ] || [ "$GOOGLE_NET" = "True" ]; then
            note "Google Chrome required for first-time auth."
            note "Download: https://www.google.com/chrome/"
        fi
    fi
    printf "
  Press Enter to continue..."; read -r
}

_authenticate_google() {
    clear
    printf "\n"
    printf "  ${BOLD}╔══════════════════════════════════════════╗${RESET}\n"
    printf "  ${BOLD}║  bleeper :: Google authentication        ║${RESET}\n"
    printf "  ${BOLD}╚══════════════════════════════════════════╝${RESET}\n"
    printf "\n"
    note "Chrome will open to accounts.google.com."
    note "Sign in to the Google account linked to your Find My Device trackers."
    note "The session is saved locally — you won't need to do this again."
    printf "\n  Press Enter to continue or Q to quit: "
    read -r AUTH_CHOICE
    [[ "$AUTH_CHOICE" =~ ^[Qq]$ ]] && return

    # Remove partial auth (oauth_token only, no aas_token) so full chain reruns
    if [ -f "$HOME/.bleeper/GoogleFindMyTools/Auth/secrets.json" ]; then
        python3 -c "
import json, sys
try:
    d = json.load(open('$HOME/.bleeper/GoogleFindMyTools/Auth/secrets.json'))
    sys.exit(0 if not d.get('aas_token') else 1)
except: sys.exit(0)
" 2>/dev/null && rm -f "$HOME/.bleeper/GoogleFindMyTools/Auth/secrets.json" && note "Cleared partial session."
    fi

    python3 scripts/google_login.py
    GLOGIN_EXIT=$?
    if [ $GLOGIN_EXIT -eq 0 ]; then
        ok "Google authentication complete."
        printf "\n"

        # Auto-provision any keys that need it
        UNPROVISIONED=$(python3 - "$KEYS_FILE" << 'PYEOF' 2>/dev/null
import json, sys
kf = sys.argv[1]
try:
    keys = json.load(open(kf))
    if not isinstance(keys, list): keys = [keys]
    names = [k.get("name","") for k in keys
             if k.get("networks", {}).get("google_fmdn", True)
             and not k.get("google_eid_hex")]
    print("
".join(names))
except: pass
PYEOF
)
        if [ -n "$UNPROVISIONED" ]; then
            note "Auto-provisioning unprovisioned keys..."
            VENV="${VENV_DIR:-.venv}"
            while IFS= read -r KEY_NAME; do
                [ -z "$KEY_NAME" ] && continue
                note "  Provisioning '$KEY_NAME'..."
                "$VENV/bin/python3" scripts/google_provision.py "$KEY_NAME"                     --keys-file "$KEYS_FILE" --device-label "$KEY_NAME" 2>&1
                [ $? -eq 0 ] && ok "  '$KEY_NAME' provisioned."                              || warn "  '$KEY_NAME' failed — retry from Pollers → Start Google."
            done <<< "$UNPROVISIONED"
            printf "\n"
        fi

        note "Starting Google poller..."
        _start_google_poller
    else
        err "Authentication failed."
        printf "\n  Press Enter to continue..."; read -r
    fi
}

# ════════════════════════════════════════════════════════════════════════════════
# CONFIG MENU
# ════════════════════════════════════════════════════════════════════════════════

# ── Account management (called from config menu) ─────────────────────────────
_config_apple_account() {
    clear
    printf "\n"
    printf "  ${BOLD}╔══════════════════════════════════════════╗${RESET}\n"
    printf "  ${BOLD}║  bleeper :: Apple account                ║${RESET}\n"
    printf "  ${BOLD}╚══════════════════════════════════════════╝${RESET}\n"
    printf "\n"

    SESSION="poller/session.json"
    if [ -f "$SESSION" ]; then
        ok "Signed in — session exists."
        printf "\n"
        printf "  ${CYAN}[L]${RESET}  Logout  ${DIM}(delete session)${RESET}\n"
        printf "  ${CYAN}[B]${RESET}  Back\n"
        printf "\n  > "
        read -r ACCT_CHOICE
        case "$ACCT_CHOICE" in
            l|L)
                rm -f "$SESSION"
                ok "Apple session deleted."
                # Stop poller if running
                if pgrep -f "poller/poller.py" > /dev/null 2>&1; then
                    { pkill -f "poller/poller.py" 2>/dev/null || true; } 2>/dev/null
                    ok "Apple poller stopped."
                fi
                printf "\n"
                printf "  Sign back in now? [Y/n] "
                read -r RELOGIN
                if [[ ! "$RELOGIN" =~ ^[Nn]$ ]]; then
                    printf "\n"
                    python3 scripts/_apple_login.py
                    if [ $? -eq 0 ]; then
                        ok "Signed back in."
                        note "Start Apple poller from Pollers menu."
                    else
                        err "Sign-in failed."
                    fi
                fi
                ;;
        esac
    else
        warn "Not signed in."
        printf "\n"
        printf "  ${CYAN}[L]${RESET}  Sign in\n"
        printf "  ${CYAN}[B]${RESET}  Back\n"
        printf "\n  > "
        read -r ACCT_CHOICE
        case "$ACCT_CHOICE" in
            l|L)
                printf "\n"
                python3 scripts/_apple_login.py
                [ $? -eq 0 ] && ok "Signed in." || err "Sign-in failed."
                ;;
        esac
    fi
    printf "\n  Press Enter to continue..."; read -r
}

_config_google_account() {
    clear
    printf "\n"
    printf "  ${BOLD}╔══════════════════════════════════════════╗${RESET}\n"
    printf "  ${BOLD}║  bleeper :: Google account               ║${RESET}\n"
    printf "  ${BOLD}╚══════════════════════════════════════════╝${RESET}\n"
    printf "\n"

    GSESSION="$HOME/.bleeper/GoogleFindMyTools/Auth/secrets.json"
    if [ -f "$GSESSION" ]; then
        # Show account info
        GACCT=$(python3 -c "
import json, sys
try:
    d = json.load(open('$GSESSION'))
    print(d.get('username', d.get('email', 'unknown')))
except: print('unknown')
" 2>/dev/null)
        ok "Signed in${GACCT:+ as $GACCT}."
        printf "\n"
        printf "  ${CYAN}[L]${RESET}  Logout  ${DIM}(delete session)${RESET}\n"
        printf "  ${CYAN}[B]${RESET}  Back\n"
        printf "\n  > "
        read -r ACCT_CHOICE
        case "$ACCT_CHOICE" in
            l|L)
                rm -f "$GSESSION"
                ok "Google session deleted."
                # Stop Google poller if running
                if pgrep -f "poller/google_poller.py" > /dev/null 2>&1; then
                    { pkill -f "poller/google_poller.py" 2>/dev/null || true; } 2>/dev/null
                    ok "Google poller stopped."
                fi
                printf "\n"
                printf "  Sign back in now? [Y/n] "
                read -r RELOGIN
                if [[ ! "$RELOGIN" =~ ^[Nn]$ ]]; then
                    printf "\n"
                    _authenticate_google
                else
                    printf "\n  Press Enter to continue..."; read -r
                    return
                fi
                ;;
        esac
    else
        warn "Not signed in."
        printf "\n"
        printf "  ${CYAN}[L]${RESET}  Sign in\n"
        printf "  ${CYAN}[B]${RESET}  Back\n"
        printf "\n  > "
        read -r ACCT_CHOICE
        case "$ACCT_CHOICE" in
            l|L)
                _authenticate_google
                return
                ;;
        esac
    fi
    printf "\n  Press Enter to continue..."; read -r
}

config_menu() {
    while true; do
        clear
        printf "\n"
        printf "  ${BOLD}╔══════════════════════════════════════════╗${RESET}\n"
        printf "  ${BOLD}║  bleeper :: config                       ║${RESET}\n"
        printf "  ${BOLD}╚══════════════════════════════════════════╝${RESET}\n"
        printf "\n"

        APPLE_NET=$(config_get "networks.apple_findmy" "true")
        GOOGLE_NET=$(config_get "networks.google_fmdn" "true")
        RADIUS=$(config_get "clustering.radius_m" "200")
        POLL_INT=$(config_get "poller.poll_interval_s" "60")
        MAP_PORT=$(config_get "map.port" "7474")
        STALE_H=$(config_get "display.stale_hours" "12")
        TR_DOTS=$(config_get "display.tracker_dots" "true")

        APPLE_SESSION="poller/session.json"
        GOOGLE_SESSION="$HOME/.bleeper/GoogleFindMyTools/Auth/secrets.json"
        APPLE_AUTH_STATUS=$([ -f "$APPLE_SESSION" ] && echo "${GREEN}${BOLD}● signed in${RESET}" || echo "${DIM}● not signed in${RESET}")
        GOOGLE_AUTH_STATUS=$([ -f "$GOOGLE_SESSION" ] && echo "${GREEN}${BOLD}● signed in${RESET}" || echo "${DIM}● not signed in${RESET}")

        printf "  ${BOLD}Accounts${RESET}\n"
        divider
        if $IS_MAC; then
            printf "  ${CYAN}[A]${RESET}  Apple Find My       ${APPLE_AUTH_STATUS}\n"
        else
            printf "  ${DIM}[A]  Apple Find My       ● (requires macOS)${RESET}\n"
        fi
        printf "  ${CYAN}[G]${RESET}  Google FMDN         ${GOOGLE_AUTH_STATUS}\n"
        printf "\n"
        printf "  ${BOLD}Networks${RESET}\n"
        divider
        if $IS_MAC; then
            printf "  ${CYAN}[1]${RESET}  Apple Find My       $([ "$APPLE_NET" = "true" ] || [ "$APPLE_NET" = "True" ] && printf "${GREEN}${BOLD}● enabled${RESET}" || printf "${DIM}● disabled${RESET}")\n"
        else
            printf "  ${DIM}[1]  Apple Find My       ● disabled  (requires macOS)${RESET}\n"
        fi
        printf "  ${CYAN}[2]${RESET}  Google FMDN         $([ "$GOOGLE_NET" = "true" ] || [ "$GOOGLE_NET" = "True" ] && printf "${GREEN}${BOLD}● enabled${RESET}" || printf "${DIM}● disabled${RESET}")\n"
        printf "\n"
        printf "  ${BOLD}Clustering${RESET}\n"
        divider
        printf "  ${CYAN}[3]${RESET}  Grouping radius     ${BOLD}${RADIUS}m${RESET}  ${DIM}(distance to group pings into one stay)${RESET}\n"
        printf "\n"
        printf "  ${BOLD}Poller${RESET}\n"
        divider
        printf "  ${CYAN}[4]${RESET}  Poll interval       ${BOLD}${POLL_INT}s${RESET}\n"
        printf "\n"
        printf "  ${BOLD}Map${RESET}\n"
        divider
        printf "  ${CYAN}[5]${RESET}  Map port            ${BOLD}${MAP_PORT}${RESET}\n"
        printf "  ${CYAN}[6]${RESET}  Stale threshold     ${BOLD}${STALE_H}h${RESET}  ${DIM}(skull shows after this many hours silent)${RESET}\n"
        printf "  ${CYAN}[7]${RESET}  Tracker status dots ${BOLD}$([ "$TR_DOTS" = "true" ] || [ "$TR_DOTS" = "True" ] && echo "on" || echo "off")${RESET}\n"
        printf "\n"
        printf "  ${BOLD}Device networks${RESET}\n"
        divider
        printf "  ${CYAN}[8]${RESET}  Edit tracker networks  ${DIM}(which BLE networks each device advertises)${RESET}\n"
        printf "\n"
        divider
        printf "  ${CYAN}[B]${RESET}  Back\n"
        printf "\n  ${DIM}> ${RESET}"
        read -r choice

        case "$choice" in
            1)
                if ! $IS_MAC; then warn "Apple Find My requires macOS."; sleep 2; continue; fi
                if [ "$APPLE_NET" = "true" ] || [ "$APPLE_NET" = "True" ]; then
                    config_set "networks.apple_findmy" "false"
                    ok "Apple Find My disabled."
                else
                    config_set "networks.apple_findmy" "true"
                    ok "Apple Find My enabled."
                fi
                sleep 1
                ;;
            2)
                if [ "$GOOGLE_NET" = "true" ] || [ "$GOOGLE_NET" = "True" ]; then
                    config_set "networks.google_fmdn" "false"; ok "Google FMDN disabled."
                else
                    config_set "networks.google_fmdn" "true"; ok "Google FMDN enabled."
                fi
                sleep 1
                ;;
            3)
                printf "\n  New grouping radius in metres (current: ${RADIUS}m): "
                read -r NEW_RAD
                if [[ "$NEW_RAD" =~ ^[0-9]+$ ]]; then
                    config_set "clustering.radius_m" "$NEW_RAD"
                    ok "Grouping radius set to ${NEW_RAD}m."
                else
                    warn "Invalid value."
                fi
                sleep 1
                ;;
            4)
                printf "\n  New poll interval in seconds (current: ${POLL_INT}s): "
                read -r NEW_INT
                if [[ "$NEW_INT" =~ ^[0-9]+$ ]]; then
                    config_set "poller.poll_interval_s" "$NEW_INT"
                    # Update .env too
                    sed -i.bak "s/^POLL_INTERVAL=.*/POLL_INTERVAL=$NEW_INT/" .env 2>/dev/null && rm -f .env.bak
                    ok "Poll interval set to ${NEW_INT}s. Restart pollers to apply."
                else
                    warn "Invalid value."
                fi
                sleep 1
                ;;
            5)
                printf "\n  New map port (current: ${MAP_PORT}): "
                read -r NEW_PORT
                if [[ "$NEW_PORT" =~ ^[0-9]+$ ]]; then
                    config_set "map.port" "$NEW_PORT"
                    ok "Map port set to ${NEW_PORT}. Restart map server to apply."
                else
                    warn "Invalid value."
                fi
                sleep 1
                ;;
            6)
                printf "\n  Stale threshold in hours (current: ${STALE_H}h): "
                read -r NEW_STALE
                if [[ "$NEW_STALE" =~ ^[0-9]+$ ]]; then
                    config_set "display.stale_hours" "$NEW_STALE"
                    ok "Stale threshold set to ${NEW_STALE}h."
                else
                    warn "Invalid value."
                fi
                sleep 1
                ;;
            7)
                if [ "$TR_DOTS" = "true" ] || [ "$TR_DOTS" = "True" ]; then
                    config_set "display.tracker_dots" "false"; ok "Tracker status dots disabled."
                else
                    config_set "display.tracker_dots" "true"; ok "Tracker status dots enabled."
                fi
                sleep 1
                ;;
            8)
                config_device_networks
                ;;
            a|A)
                if ! $IS_MAC; then warn "Apple Find My requires macOS."; sleep 2; continue; fi
                _config_apple_account
                ;;
            g|G)
                _config_google_account
                ;;
            b|B|"") return ;;
            *) warn "Invalid choice."; sleep 1 ;;
        esac
    done
}

config_device_networks() {
    clear
    printf "\n"
    printf "  ${BOLD}╔══════════════════════════════════════════╗${RESET}\n"
    printf "  ${BOLD}║  bleeper :: device network config        ║${RESET}\n"
    printf "  ${BOLD}╚══════════════════════════════════════════╝${RESET}\n"
    printf "\n"

    if [ ! -f "$KEYS_FILE" ]; then
        warn "No keys found."
        printf "\n  Press Enter to return..."; read -r; return
    fi

    # List keys with current networks
    python3 - "$KEYS_FILE" << 'PYEOF'
import json, sys
kf = sys.argv[1]
CYAN="\033[0;36m"; BOLD="\033[1m"; DIM="\033[2m"; GREEN="\033[0;32m"; RESET="\033[0m"
try:
    keys = json.load(open(kf))
    if not isinstance(keys, list): keys = [keys]
except: keys = []
for i, k in enumerate(keys, 1):
    name = k.get("name","unnamed")
    nets = k.get("networks", {"apple_findmy": True, "google_fmdn": True})
    parts = []
    if nets.get("apple_findmy", True): parts.append(f"{GREEN}Apple{RESET}")
    if nets.get("google_fmdn",  True): parts.append(f"{GREEN}Google{RESET}")
    net_str = " + ".join(parts) if parts else f"{DIM}none{RESET}"
    print(f"  {CYAN}[{i}]{RESET}  {BOLD}{name}{RESET}  —  {net_str}")
PYEOF

    printf "\n  Select a device to configure (number): "
    read -r DEV_CHOICE

    DEV_NAME=$(python3 - "$DEV_CHOICE" "$KEYS_FILE" << 'PYEOF' 2>/dev/null
import json, sys
try:
    keys = json.load(open(sys.argv[2]))
    if not isinstance(keys, list): keys = [keys]
    print(keys[int(sys.argv[1])-1].get("name",""))
except: print("")
PYEOF
    )
    [ -z "$DEV_NAME" ] && { warn "Invalid selection."; printf "\n  Press Enter to return..."; read -r; return; }

    # Load current network settings for this device
    _DEV_APPLE=$(python3 - "$DEV_NAME" "$KEYS_FILE" << 'PYEOF' 2>/dev/null
import json, sys
try:
    keys = json.load(open(sys.argv[2]))
    if not isinstance(keys, list): keys = [keys]
    for k in keys:
        if k.get("name") == sys.argv[1]:
            print(str(k.get("networks", {}).get("apple_findmy", True)).lower())
            sys.exit(0)
except: pass
print("true")
PYEOF
    )
    _DEV_GOOGLE=$(python3 - "$DEV_NAME" "$KEYS_FILE" << 'PYEOF' 2>/dev/null
import json, sys
try:
    keys = json.load(open(sys.argv[2]))
    if not isinstance(keys, list): keys = [keys]
    for k in keys:
        if k.get("name") == sys.argv[1]:
            print(str(k.get("networks", {}).get("google_fmdn", True)).lower())
            sys.exit(0)
except: pass
print("true")
PYEOF
    )

    APPLE=$( [ "$_DEV_APPLE"  = "true" ] && echo true || echo false )
    GOOGLE=$( [ "$_DEV_GOOGLE" = "true" ] && echo true || echo false )

    # Toggle menu for device networks
    while true; do
        clear
        printf "\n"
        printf "  ${BOLD}╔══════════════════════════════════════════╗${RESET}\n"
        printf "  ${BOLD}║  bleeper :: device networks: $DEV_NAME   ║${RESET}\n"
        printf "  ${BOLD}╚══════════════════════════════════════════╝${RESET}\n"
        printf "\n"
        printf "  Toggle networks. Apple changes require reflash. Google is poller-only.\n\n"
        divider

        if $IS_MAC; then
            $APPLE                 && printf "  ${CYAN}[1]${RESET}  Apple Find My     ${GREEN}${BOLD}● enabled${RESET}\n"                 || printf "  ${CYAN}[1]${RESET}  Apple Find My     ${DIM}● disabled${RESET}\n"
        else
            printf "  ${DIM}[1]  Apple Find My     ● disabled  ${RESET}${RED}(requires macOS)${RESET}\n"
        fi

        $GOOGLE             && printf "  ${CYAN}[2]${RESET}  Google FMDN       ${GREEN}${BOLD}● enabled${RESET}\n"             || printf "  ${CYAN}[2]${RESET}  Google FMDN       ${DIM}● disabled${RESET}\n"

        divider
        printf "\n"
        printf "  ${CYAN}[ok]${RESET}  Apply\n"
        printf "  ${CYAN}[B]${RESET}   Back without saving\n"
        printf "\n  > "
        read -r NET_CHOICE

        case "$NET_CHOICE" in
            1)
                if ! $IS_MAC; then warn "Apple Find My requires macOS."; sleep 1
                else $APPLE && APPLE=false || APPLE=true; fi
                ;;
            2) $GOOGLE && GOOGLE=false || GOOGLE=true ;;
            ok|OK|"")
                if ! $APPLE && ! $GOOGLE; then warn "At least one network must be enabled."; sleep 1; continue; fi
                break ;;
            b|B) return ;;
            *) warn "Enter 1, 2, ok, or B."; sleep 1 ;;
        esac
    done

    # Save network config to keys.json
    python3 - "$DEV_NAME" "$APPLE" "$GOOGLE" "$KEYS_FILE" << 'PYEOF'
import json, sys
name, apple, google, kf = sys.argv[1], sys.argv[2].lower()=="true", sys.argv[3].lower()=="true", sys.argv[4]
keys = json.load(open(kf))
if not isinstance(keys, list): keys = [keys]
for k in keys:
    if k.get("name") == name:
        k["networks"] = {"apple_findmy": apple, "google_fmdn": google}
        break
with open(kf, "w") as f:
    json.dump(keys, f, indent=2)
parts = (["Apple"] if apple else []) + (["Google"] if google else [])
print(f"  \033[0;32mok\033[0m    Networks set: {' + '.join(parts)}")
PYEOF

    printf "\n"
    # Only reflash if Apple network setting changed (Google is poller-only, no firmware change needed)
    NEEDS_REFLASH=false
    [ "$APPLE" = "true" ] && NEEDS_REFLASH=true   # apple enabled — may need to update firmware
    [ "$APPLE" = "false" ] && NEEDS_REFLASH=true  # apple disabled — need to reflash without apple adv

    if $NEEDS_REFLASH; then
        note "Apple Find My setting changed — firmware reflash required."
        printf "  Reflash now? [Y/n] "
        read -r DO_FLASH
        if [[ ! "$DO_FLASH" =~ ^[Nn] ]]; then
            note "Plug in the Feather for '$DEV_NAME' and press Enter..."
            read -r
            bash scripts/flash.sh
            restart_services_after_key_change "network config change"
        fi
    else
        note "Google FMDN is poller-only — no reflash needed."
        # Restart pollers to pick up config change
        restart_services_after_key_change "google network config change"
    fi
    printf "\n  Press Enter to return..."; read -r
}

# ════════════════════════════════════════════════════════════════════════════════
# KEY MENU  (unchanged from before, condensed)
# ════════════════════════════════════════════════════════════════════════════════
key_menu() {
    while true; do
        clear
        printf "\n"
        printf "  ${BOLD}╔══════════════════════════════════════════╗${RESET}\n"
        printf "  ${BOLD}║  bleeper :: key management               ║${RESET}\n"
        printf "  ${BOLD}╚══════════════════════════════════════════╝${RESET}\n"
        printf "\n"

        printf "  ${BOLD}Keys${RESET}\n"
        divider
        if [ ! -f "$KEYS_FILE" ]; then
            printf "  ${DIM}no keys found${RESET}\n"
        else
            python3 - "$KEYS_FILE" "$DEVICE_REGISTRY" << 'PYEOF'
import json, os, sys
keys_file, registry_file = sys.argv[1], sys.argv[2]
GREEN="\033[0;32m"; YELLOW="\033[1;33m"; DIM="\033[2m"; BOLD="\033[1m"; CYAN="\033[0;36m"; RESET="\033[0m"

try:
    keys = json.load(open(keys_file))
    if not isinstance(keys, list): keys = [keys]
except: keys = []

registry = {}
if os.path.exists(registry_file):
    try: registry = json.load(open(registry_file))
    except: pass

# Detect plugged device via detect_device.py
import subprocess
plugged_serial = ""
try:
    r = subprocess.check_output(["python3","scripts/detect_device.py"], stderr=subprocess.DEVNULL).decode().strip()
    if r: plugged_serial = r.split("|")[1]
except: pass

key_to_device = {}
for serial, info in registry.items():
    key_to_device[info.get("key_name","")] = (serial, info.get("board_type","unknown"))

for i, k in enumerate(keys, 1):
    name    = k.get("name","unnamed")
    nets    = k.get("networks", {"apple_findmy": True, "google_fmdn": True})
    net_str = "+".join((["A"] if nets.get("apple_findmy",True) else [])+(["G"] if nets.get("google_fmdn",True) else []))
    binding = key_to_device.get(name)
    if binding:
        serial, board = binding
        plugged = (serial == plugged_serial)
        status = f"{GREEN}{BOLD}● plugged in{RESET}" if plugged else f"{YELLOW}● linked{RESET}"
        device_str = f"{status}  {DIM}{board}  {serial[:12]}…{RESET}"
    else:
        device_str = f"{DIM}● no device linked{RESET}"
    print(f"  {CYAN}[{i}]{RESET}  {BOLD}{name}{RESET}  {DIM}[{net_str}]{RESET}")
    print(f"       {device_str}")
PYEOF
        fi

        divider
        printf "\n"
        printf "  ${BOLD}Actions${RESET}\n"
        printf "  ${CYAN}[G]${RESET}  Generate new key pair\n"
        printf "  ${CYAN}[L]${RESET}  Link key to device\n"
        printf "  ${CYAN}[D]${RESET}  Delete a key\n"
        printf "  ${CYAN}[R]${RESET}  Rename a key\n"
        printf "  ${CYAN}[B]${RESET}  Back to main menu\n"
        printf "\n  ${DIM}> ${RESET}"
        read -r choice

        case "$choice" in
            g|G) km_generate_key ;;
            l|L) km_link_key ;;
            d|D) km_delete_key ;;
            r|R) km_rename_key ;;
            b|B|"") return ;;
            [0-9]*) km_key_detail "$choice" ;;
            *) warn "Invalid choice."; sleep 1 ;;
        esac
    done
}

# Key menu sub-functions (generate, link, delete, rename, detail)
km_generate_key() {
    printf "\n  ${CYAN}Name for this key pair${RESET} (e.g. 'keys', 'bag'): "
    read -r KEY_NAME
    KEY_NAME=$(echo "${KEY_NAME:-key-1}" | tr '[:upper:]' '[:lower:]' | tr ' ' '-' | tr -cd '[:alnum:]-')
    printf "\n"
    python3 - "$KEY_NAME" "$KEYS_FILE" << 'PYEOF'
import base64, hashlib, json, os, sys
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives import serialization
name, out_file = sys.argv[1], sys.argv[2]
existing = []
if os.path.exists(out_file):
    try:
        existing = json.load(open(out_file))
        if not isinstance(existing, list): existing = [existing]
    except: existing = []
if any(k.get("name") == name for k in existing):
    print(f"  \033[31merror\033[0m  Key '{name}' already exists."); sys.exit(1)
pk  = ec.generate_private_key(ec.SECP224R1())
priv= pk.private_numbers().private_value.to_bytes(28,"big")
adv = pk.public_key().public_numbers().x.to_bytes(28,"big")
pub = pk.public_key().public_bytes(serialization.Encoding.X962,serialization.PublicFormat.CompressedPoint)
existing.append({
    "name":name,"private_key":base64.b64encode(priv).decode(),
    "public_key":base64.b64encode(pub).decode(),"adv_key_b64":base64.b64encode(adv).decode(),
    "adv_key_hex":adv.hex(),"key_id":base64.b64encode(hashlib.sha256(adv).digest()).decode(),
    "networks":{"apple_findmy":True,"google_fmdn":True},
})
os.makedirs(os.path.dirname(out_file) if os.path.dirname(out_file) else ".",exist_ok=True)
with open(out_file,"w") as f: json.dump(existing,f,indent=2)
print(f"  \033[0;32mok\033[0m    Key pair '{name}' generated.")
PYEOF
    sync_trackers_json

    # Auto-provision Google FMDN if Google network is enabled and auth exists
    GOOGLE_NET=$(config_get "networks.google_fmdn" "true")
    if ([ "$GOOGLE_NET" = "true" ] || [ "$GOOGLE_NET" = "True" ]) && [ -f "$HOME/.bleeper/GoogleFindMyTools/Auth/secrets.json" ]; then
        printf "\n"
        note "Google FMDN enabled — provisioning tracker..."
        # google_provision.py has its own vault check with full instructions if it fails
        python3 scripts/google_provision.py "$KEY_NAME" --keys-file "$KEYS_FILE" --device-label "$KEY_NAME"
        if [ $? -eq 0 ]; then
            ok "Google FMDN provisioned. EID stored in keys.json."
        else
            warn "Google provisioning failed — see instructions above."
            warn "Retry later: python3 scripts/google_provision.py $KEY_NAME"
        fi
    elif ([ "$GOOGLE_NET" = "true" ] || [ "$GOOGLE_NET" = "True" ]); then
        note "Google FMDN enabled but not authenticated — skipping provisioning."
        note "Authenticate Google first, then run: python3 scripts/google_provision.py $KEY_NAME"
    fi

    note "Link to a device via ${CYAN}[L]${RESET}."
    printf "\n  Press Enter to continue..."; read -r
}

km_link_key() {
    printf "\n"
    note "Plug in the Feather you want to link, then press Enter..."
    read -r; printf "\n"
    note "Scanning USB..."
    WAITED=0; DEVICE_LINE=""
    while [ $WAITED -lt 20 ]; do
        DEVICE_LINE=$(detect_plugged_device); [ -n "$DEVICE_LINE" ] && break
        sleep 1; WAITED=$((WAITED+1))
    done
    if [ -z "$DEVICE_LINE" ]; then err "No device detected."; printf "\n  Press Enter..."; read -r; return; fi
    PORT=$(echo "$DEVICE_LINE"|cut -d'|' -f1); SERIAL=$(echo "$DEVICE_LINE"|cut -d'|' -f2); BOARD=$(echo "$DEVICE_LINE"|cut -d'|' -f3)
    ok "Detected: $BOARD"; note "Serial: $SERIAL"

    EXISTING_KEY=$(key_for_serial "$SERIAL")
    if [ -n "$EXISTING_KEY" ]; then
        warn "Already linked to '$EXISTING_KEY'."
        printf "  Re-link? [y/N] "; read -r R; printf "\n"; [[ "$R" =~ ^[Yy] ]] || return
    fi

    BOUND=$(bound_key_names)
    printf "\n  ${BOLD}Available keys:${RESET}\n"
    python3 - << PYEOF
import json
bound = """$BOUND""".strip().splitlines()
try:
    keys = json.load(open("$KEYS_FILE"))
    if not isinstance(keys, list): keys = [keys]
except: keys = []
available = [k for k in keys if k.get("name","") not in bound]
for i,k in enumerate(available,1):
    print(f"  \033[0;36m[{i}]\033[0m  {k.get('name','unnamed')}")
PYEOF
    printf "  ${CYAN}[N]${RESET}  Generate new key\n\n  Choice: "
    read -r KEY_CHOICE; printf "\n"

    if [[ "$KEY_CHOICE" =~ ^[Nn]$ ]]; then km_generate_key; return; fi

    ASSIGNED_KEY=$(python3 - "$KEY_CHOICE" << PYEOF 2>/dev/null
import json,sys
bound="""$BOUND""".strip().splitlines()
try:
    keys=json.load(open("$KEYS_FILE"))
    if not isinstance(keys,list): keys=[keys]
except: keys=[]
available=[k for k in keys if k.get("name","") not in bound]
try: print(available[int(sys.argv[1])-1].get("name",""))
except: print("")
PYEOF
    )
    [ -z "$ASSIGNED_KEY" ] && { err "No key selected."; printf "\n  Press Enter..."; read -r; return; }

    python3 - "$SERIAL" "$ASSIGNED_KEY" "$BOARD" "$DEVICE_REGISTRY" << 'PYEOF'
import json,sys,os
serial,key_name,board,path=sys.argv[1],sys.argv[2],sys.argv[3],sys.argv[4]
d={}
if os.path.exists(path):
    try: d=json.load(open(path))
    except: pass
d={s:v for s,v in d.items() if v.get("key_name")!=key_name}
d[serial]={"key_name":key_name,"board_type":board}
with open(path,"w") as f: json.dump(d,f,indent=2)
print(f"  \033[0;32mok\033[0m    Linked {serial[:12]}… → '{key_name}'")
PYEOF

    sync_trackers_json
    ok "Device linked to '$ASSIGNED_KEY'."
    printf "\n  Flash firmware now? [Y/n] "; read -r DO_FLASH; printf "\n"
    if [[ ! "$DO_FLASH" =~ ^[Nn] ]]; then
        bash scripts/flash.sh
        restart_services_after_key_change "new key linked"
    fi
    printf "\n  Press Enter to continue..."; read -r
}

km_delete_key() {
    printf "\n"
    python3 - "$KEYS_FILE" "$DEVICE_REGISTRY" << 'PYEOF'
import json,os,subprocess,sys
kf,rf=sys.argv[1],sys.argv[2]
GREEN="\033[0;32m";YELLOW="\033[1;33m";DIM="\033[2m";BOLD="\033[1m";RED="\033[0;31m";CYAN="\033[0;36m";RESET="\033[0m"
try:
    keys=json.load(open(kf))
    if not isinstance(keys,list): keys=[keys]
except: keys=[]
registry={}
if os.path.exists(rf):
    try: registry=json.load(open(rf))
    except: pass
plugged_serial=""
try:
    r=subprocess.check_output(["python3","scripts/detect_device.py"],stderr=subprocess.DEVNULL).decode().strip()
    if r: plugged_serial=r.split("|")[1]
except: pass
key_to_device={info.get("key_name",""):(serial,info.get("board_type","")) for serial,info in registry.items()}
for i,k in enumerate(keys,1):
    name=k.get("name","unnamed")
    binding=key_to_device.get(name)
    if binding:
        serial,board=binding
        tag=f" {GREEN}{BOLD}[ACTIVE]{RESET}" if serial==plugged_serial else f" {YELLOW}[linked]{RESET}"
        print(f"  {CYAN}[{i}]{RESET}  {BOLD}{name}{RESET}  —  {board} {DIM}{serial[:12]}…{RESET}{tag}")
    else:
        print(f"  {CYAN}[{i}]{RESET}  {BOLD}{name}{RESET}  —  {DIM}no device linked{RESET}")
PYEOF

    printf "\n  Choice (number) or [B] back: "
    read -r DEL_CHOICE
    [[ "$DEL_CHOICE" =~ ^[Bb]$ ]] && return

    KEY_NAME=$(python3 - "$DEL_CHOICE" "$KEYS_FILE" << 'PYEOF' 2>/dev/null
import json,sys
try:
    keys=json.load(open(sys.argv[2]))
    if not isinstance(keys,list): keys=[keys]
    print(keys[int(sys.argv[1])-1].get("name",""))
except: print("")
PYEOF
    )
    [ -z "$KEY_NAME" ] && { err "Invalid."; printf "\n  Press Enter..."; read -r; return; }

    printf "\n  ${RED}Delete key '${KEY_NAME}' and purge all AWS history?${RESET} [y/N] "
    read -r CONFIRM; printf "\n"
    [[ "$CONFIRM" =~ ^[Yy]$ ]] || { note "Cancelled."; printf "\n  Press Enter..."; read -r; return; }

    note "Purging DynamoDB records for '${KEY_NAME}'..."
    python3 - "$KEY_NAME" << 'PYEOF'
import boto3,json,os,sys,time
name=sys.argv[1]
if os.path.exists(".env"):
    for line in open(".env"):
        line=line.strip()
        if line and not line.startswith("#") and "=" in line:
            k,v=line.split("=",1); os.environ.setdefault(k.strip(),v.strip())
region=os.environ.get("AWS_REGION","us-east-1")
table_name=os.environ.get("DYNAMODB_TABLE","findmy-locations")
GREEN="\033[0;32m";RED="\033[0;31m";BLUE="\033[0;34m";RESET="\033[0m"
try:
    table=boto3.resource("dynamodb",region_name=region).Table(table_name)
    deleted=0; last_key=None
    while True:
        kwargs={"KeyConditionExpression":boto3.dynamodb.conditions.Key("device_name").eq(name),"ProjectionExpression":"device_name, sort_key"}
        if last_key: kwargs["ExclusiveStartKey"]=last_key
        resp=table.query(**kwargs)
        with table.batch_writer() as batch:
            for item in resp.get("Items",[]): batch.delete_item(Key={"device_name":item["device_name"],"sort_key":item["sort_key"]}); deleted+=1
        last_key=resp.get("LastEvaluatedKey")
        if not last_key: break
    print(f"  {GREEN}ok{RESET}    Purged {deleted} record(s).")
except Exception as e:
    print(f"  {RED}error{RESET}  DynamoDB: {e}")
PYEOF

    python3 - "$KEY_NAME" "$KEYS_FILE" << 'PYEOF'
import json,sys,os
name,kf=sys.argv[1],sys.argv[2]
try:
    keys=json.load(open(kf))
    if not isinstance(keys,list): keys=[keys]
    keys=[k for k in keys if k.get("name")!=name]
    with open(kf,"w") as f: json.dump(keys,f,indent=2)
    print(f"  \033[0;32mok\033[0m    Removed from keys.json.")
except Exception as e:
    print(f"  \033[31merror\033[0m  {e}")
PYEOF

    if [ -f "$DEVICE_REGISTRY" ]; then
        python3 -c "
import json,os
d=json.load(open('$DEVICE_REGISTRY'))
d={s:v for s,v in d.items() if v.get('key_name')!='$KEY_NAME'}
with open('$DEVICE_REGISTRY','w') as f: json.dump(d,f,indent=2)
print('  \033[0;32mok\033[0m    Device registry updated.')
" 2>/dev/null
    fi
    sync_trackers_json
    ok "Key '${KEY_NAME}' deleted."
    printf "\n  Press Enter to continue..."; read -r
}

km_rename_key() {
    printf "\n"
    python3 - "$KEYS_FILE" << 'PYEOF'
import json,sys
CYAN="\033[0;36m";BOLD="\033[1m";RESET="\033[0m"
try:
    keys=json.load(open(sys.argv[1]))
    if not isinstance(keys,list): keys=[keys]
except: keys=[]
for i,k in enumerate(keys,1):
    print(f"  {CYAN}[{i}]{RESET}  {BOLD}{k.get('name','unnamed')}{RESET}")
PYEOF
    printf "\n  Which key to rename? "; read -r REN_CHOICE
    OLD_NAME=$(python3 - "$REN_CHOICE" "$KEYS_FILE" << 'PYEOF' 2>/dev/null
import json,sys
try:
    keys=json.load(open(sys.argv[2]))
    if not isinstance(keys,list): keys=[keys]
    print(keys[int(sys.argv[1])-1].get("name",""))
except: print("")
PYEOF
    )
    [ -z "$OLD_NAME" ] && { err "Invalid."; printf "\n  Press Enter..."; read -r; return; }
    printf "\n  New name for '${OLD_NAME}': "; read -r NEW_NAME
    NEW_NAME=$(echo "${NEW_NAME}" | tr '[:upper:]' '[:lower:]' | tr ' ' '-' | tr -cd '[:alnum:]-')
    [ -z "$NEW_NAME" ] && { err "Empty name."; printf "\n  Press Enter..."; read -r; return; }

    python3 - "$OLD_NAME" "$NEW_NAME" "$KEYS_FILE" "$DEVICE_REGISTRY" << 'PYEOF'
import json,sys,os
old,new,kf,rf=sys.argv[1],sys.argv[2],sys.argv[3],sys.argv[4]
GREEN="\033[0;32m";RED="\033[0;31m";RESET="\033[0m"
try:
    keys=json.load(open(kf))
    if not isinstance(keys,list): keys=[keys]
    if any(k.get("name")==new for k in keys):
        print(f"  {RED}error{RESET}  '{new}' already exists."); sys.exit(1)
    for k in keys:
        if k.get("name")==old: k["name"]=new
    with open(kf,"w") as f: json.dump(keys,f,indent=2)
    print(f"  {GREEN}ok{RESET}    Renamed in keys.json.")
except Exception as e:
    print(f"  {RED}error{RESET}  {e}"); sys.exit(1)
if os.path.exists(rf):
    try:
        d=json.load(open(rf))
        for serial,info in d.items():
            if info.get("key_name")==old: info["key_name"]=new
        with open(rf,"w") as f: json.dump(d,f,indent=2)
        print(f"  {GREEN}ok{RESET}    Registry updated.")
    except Exception as e:
        print(f"  {RED}error{RESET}  Registry: {e}")
PYEOF
    sync_trackers_json
    ok "'${OLD_NAME}' → '${NEW_NAME}'."
    printf "\n  Press Enter to continue..."; read -r
}

km_key_detail() {
    local choice="$1"
    printf "\n"
    python3 - "$choice" "$KEYS_FILE" "$DEVICE_REGISTRY" << 'PYEOF'
import json,os,sys,subprocess
idx=int(sys.argv[1])-1; kf=sys.argv[2]; rf=sys.argv[3]
GREEN="\033[0;32m";YELLOW="\033[1;33m";DIM="\033[2m";BOLD="\033[1m";BLUE="\033[0;34m";RESET="\033[0m"
try:
    keys=json.load(open(kf))
    if not isinstance(keys,list): keys=[keys]
except: keys=[]
if idx<0 or idx>=len(keys): print(f"  \033[31merror\033[0m  Invalid."); sys.exit(0)
k=keys[idx]; name=k.get("name","")
registry={}
if os.path.exists(rf):
    try: registry=json.load(open(rf))
    except: pass
key_to_device={info.get("key_name",""):(serial,info.get("board_type","")) for serial,info in registry.items()}
plugged_serial=""
try:
    r=subprocess.check_output(["python3","scripts/detect_device.py"],stderr=subprocess.DEVNULL).decode().strip()
    if r: plugged_serial=r.split("|")[1]
except: pass
binding=key_to_device.get(name)
nets=k.get("networks",{"apple_findmy":True,"google_fmdn":True})
net_str="+".join((["Apple"] if nets.get("apple_findmy",True) else [])+(["Google"] if nets.get("google_fmdn",True) else []))
print(f"  {BOLD}Key: {name}{RESET}  {DIM}[{net_str}]{RESET}")
print(f"  {'─'*38}")
print(f"  {BLUE}--{RESET}     adv key    {DIM}{k.get('adv_key_hex','')}{RESET}")
print(f"  {BLUE}--{RESET}     key id     {DIM}{k.get('key_id','')}{RESET}")
if binding:
    serial,board=binding
    status=f"{GREEN}{BOLD}● active{RESET}" if serial==plugged_serial else f"{YELLOW}● linked{RESET}"
    print(f"  {BLUE}--{RESET}     device     {board}  {DIM}{serial}{RESET}")
    print(f"  {BLUE}--{RESET}     status     {status}")
else:
    print(f"  {BLUE}--{RESET}     device     {DIM}none linked{RESET}")
PYEOF
    printf "\n  Press Enter to continue..."; read -r
}



# ════════════════════════════════════════════════════════════════════════════════
# AWS MENU
# ════════════════════════════════════════════════════════════════════════════════
aws_menu() {
    while true; do
        clear
        printf "\n"
        printf "  ${BOLD}╔══════════════════════════════════════════╗${RESET}\n"
        printf "  ${BOLD}║  bleeper :: AWS                          ║${RESET}\n"
        printf "  ${BOLD}╚══════════════════════════════════════════╝${RESET}\n"
        printf "\n"
        printf "  ${CYAN}[1]${RESET}  Clean  ${DIM}(remove DynamoDB records for deleted/unknown keys)${RESET}\n"
        printf "  ${CYAN}[2]${RESET}  Deploy ${DIM}(first-time AWS infrastructure setup)${RESET}\n"
        printf "  ${CYAN}[3]${RESET}  Update ${DIM}(redeploy Lambda + API Gateway)${RESET}\n"
        printf "  ${CYAN}[B]${RESET}  Back\n"
        printf "\n  ${DIM}> ${RESET}"
        read -r choice
        case "$choice" in
            1) aws_clean_menu ;;
            2) bash scripts/deploy.sh ;;
            3) bash scripts/deploy.sh ;;
            b|B|"") return ;;
            *) warn "Invalid choice."; sleep 1 ;;
        esac
    done
}

aws_clean_menu() {
    clear
    printf "\n"
    printf "  ${BOLD}╔══════════════════════════════════════════╗${RESET}\n"
    printf "  ${BOLD}║  bleeper :: AWS clean                    ║${RESET}\n"
    printf "  ${BOLD}╚══════════════════════════════════════════╝${RESET}\n"
    printf "\n"
    note "Scanning DynamoDB for device names not in keys.json..."
    printf "\n"

    # Get device names from DynamoDB that are NOT in keys.json
    ORPHANS=$(python3 - "$KEYS_FILE" << 'PYEOF'
import json, os, sys, boto3

keys_file = sys.argv[1]

# Load known key names
known = set()
if os.path.exists(keys_file):
    try:
        keys = json.load(open(keys_file))
        if not isinstance(keys, list): keys = [keys]
        known = {k.get("name","") for k in keys}
    except: pass

# Load .env for AWS config
if os.path.exists(".env"):
    for line in open(".env"):
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1)
            os.environ.setdefault(k.strip(), v.strip())

region     = os.environ.get("AWS_REGION", "us-east-1")
table_name = os.environ.get("DYNAMODB_TABLE", "findmy-locations")

try:
    table    = boto3.resource("dynamodb", region_name=region).Table(table_name)
    # Scan for distinct device_names
    seen     = set()
    last_key = None
    while True:
        kwargs = {"ProjectionExpression": "device_name"}
        if last_key: kwargs["ExclusiveStartKey"] = last_key
        resp = table.scan(**kwargs)
        for item in resp.get("Items", []):
            seen.add(item.get("device_name",""))
        last_key = resp.get("LastEvaluatedKey")
        if not last_key: break
    orphans = sorted(seen - known - {""})
    for o in orphans:
        print(o)
except Exception as e:
    print(f"ERROR:{e}", file=sys.stderr)
PYEOF
)

    if [ -z "$ORPHANS" ]; then
        ok "No orphaned keys found — DynamoDB is clean."
        printf "\n  Press Enter to return..."; read -r; return
    fi

    # Build array of orphan names
    IFS=$'\n' read -r -d '' -a ORPHAN_ARRAY <<< "$ORPHANS" || true
    COUNT=${#ORPHAN_ARRAY[@]}

    # Toggle state: 0=delete(red), 1=keep(green)
    declare -a STATES
    for ((i=0; i<COUNT; i++)); do STATES[$i]=0; done

    while true; do
        clear
        printf "\n"
        printf "  ${BOLD}╔══════════════════════════════════════════╗${RESET}\n"
        printf "  ${BOLD}║  bleeper :: AWS clean                    ║${RESET}\n"
        printf "  ${BOLD}╚══════════════════════════════════════════╝${RESET}\n"
        printf "\n"
        printf "  These device names are in DynamoDB but not in your keys.\n"
        printf "  ${DIM}Toggle to keep. All red = delete by default.${RESET}\n"
        divider
        printf "\n"

        for ((i=0; i<COUNT; i++)); do
            NUM=$((i+1))
            NAME="${ORPHAN_ARRAY[$i]}"
            if [ "${STATES[$i]}" = "0" ]; then
                printf "  ${CYAN}[${NUM}]${RESET}  ${RED}${BOLD}● delete${RESET}  ${NAME}\n"
            else
                printf "  ${CYAN}[${NUM}]${RESET}  ${GREEN}${BOLD}● keep${RESET}    ${NAME}\n"
            fi
        done

        printf "\n"
        divider
        printf "  ${CYAN}[ok]${RESET}  Confirm and delete all red entries\n"
        printf "  ${CYAN}[Q]${RESET}   Cancel\n"
        printf "\n  ${DIM}Toggle number or ok/q: ${RESET}"
        read -r CHOICE

        case "$CHOICE" in
            q|Q) return ;;
            ok|OK)
                # Collect names to delete
                TO_DELETE=()
                for ((i=0; i<COUNT; i++)); do
                    [ "${STATES[$i]}" = "0" ] && TO_DELETE+=("${ORPHAN_ARRAY[$i]}")
                done

                if [ ${#TO_DELETE[@]} -eq 0 ]; then
                    note "Nothing to delete."; sleep 2; return
                fi

                printf "\n"
                warn "Deleting ${#TO_DELETE[@]} device(s) from DynamoDB..."
                printf "\n"

                python3 - "${TO_DELETE[@]}" << 'PYEOF'
import json, os, sys, boto3
from boto3.dynamodb.conditions import Key

names = sys.argv[1:]

if os.path.exists(".env"):
    for line in open(".env"):
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1)
            os.environ.setdefault(k.strip(), v.strip())

region     = os.environ.get("AWS_REGION", "us-east-1")
table_name = os.environ.get("DYNAMODB_TABLE", "findmy-locations")
GREEN = "[0;32m"; RED = "[0;31m"; BLUE = "[0;34m"; RESET = "[0m"

table = boto3.resource("dynamodb", region_name=region).Table(table_name)

for name in names:
    try:
        deleted = 0
        last_key = None
        while True:
            kwargs = {"KeyConditionExpression": Key("device_name").eq(name), "ProjectionExpression": "device_name, sort_key"}
            if last_key: kwargs["ExclusiveStartKey"] = last_key
            resp = table.query(**kwargs)
            with table.batch_writer() as batch:
                for item in resp.get("Items", []):
                    batch.delete_item(Key={"device_name": item["device_name"], "sort_key": item["sort_key"]})
                    deleted += 1
            last_key = resp.get("LastEvaluatedKey")
            if not last_key: break
        print(f"  {GREEN}ok{RESET}    Deleted {deleted} record(s) for '{name}'")
    except Exception as e:
        print(f"  {RED}error{RESET}  Failed to delete '{name}': {e}")
PYEOF
                printf "\n  Press Enter to return..."; read -r; return
                ;;
            [0-9]*)
                IDX=$((CHOICE-1))
                if [ "$IDX" -ge 0 ] && [ "$IDX" -lt "$COUNT" ]; then
                    [ "${STATES[$IDX]}" = "0" ] && STATES[$IDX]=1 || STATES[$IDX]=0
                else
                    warn "Invalid number."; sleep 1
                fi
                ;;
            *) warn "Enter a number, ok, or q."; sleep 1 ;;
        esac
    done
}

# ════════════════════════════════════════════════════════════════════════════════
# MAIN LOOP
# ════════════════════════════════════════════════════════════════════════════════
init_config

while true; do
    clear
    sync_trackers_json 2>/dev/null
    init_config

    SETUP_DONE=false; is_setup_done && SETUP_DONE=true
    APPLE_STATUS=$(check_poller)
    GOOGLE_STATUS=$(check_google_poller)
    MAP_RUNNING=false; pgrep -f "viewer/map/server.py" > /dev/null 2>&1 && MAP_RUNNING=true

    PLUGGED_LINE=$(detect_plugged_device 2>/dev/null)
    if [ -n "$PLUGGED_LINE" ]; then
        P_PORT=$(echo "$PLUGGED_LINE"|cut -d'|' -f1)
        P_SERIAL=$(echo "$PLUGGED_LINE"|cut -d'|' -f2)
        P_BOARD=$(echo "$PLUGGED_LINE"|cut -d'|' -f3)
        P_KEY=$(key_for_serial "$P_SERIAL")
        P_NETS=$([ -n "$P_KEY" ] && networks_for_key "$P_KEY" 2>/dev/null || echo "")

        # Read battery from logs/battery.json if available
        P_BATTERY_RAW=$(python3 - << 'PYEOF' 2>/dev/null
import json
from pathlib import Path
f = Path("logs/battery.json")
if not f.exists():
    print("unknown")
else:
    try:
        d = json.loads(f.read_text())
        if d.get("status") == "usb_only":
            print("no battery detected")
        elif d.get("percent") is not None:
            pct = d["percent"]
            v   = d.get("voltage", 0)
            print(f"{pct}|{v:.2f}")
        else:
            print("unknown")
    except:
        print("unknown")
PYEOF
)
        # Colorize in bash
        if echo "$P_BATTERY_RAW" | grep -q "|"; then
            PCT=$(echo "$P_BATTERY_RAW" | cut -d'|' -f1)
            VOLT=$(echo "$P_BATTERY_RAW" | cut -d'|' -f2)
            if [ "$PCT" -gt 50 ] 2>/dev/null; then
                P_BATTERY="${GREEN}${BOLD}${PCT}%${RESET}  ${DIM}(${VOLT}V)${RESET}"
            elif [ "$PCT" -gt 20 ] 2>/dev/null; then
                P_BATTERY="${YELLOW}${BOLD}${PCT}%${RESET}  ${DIM}(${VOLT}V)${RESET}"
            else
                P_BATTERY="${RED}${BOLD}${PCT}%${RESET}  ${DIM}(${VOLT}V)${RESET}"
            fi
        else
            P_BATTERY="$P_BATTERY_RAW"
        fi
    fi

    printf "\n"
    printf "  ${BOLD}╔══════════════════════════════════════════════════════╗${RESET}\n"
    printf "  ${BOLD}║  🛰  bleeper                                         ║${RESET}\n"
    printf "  ${BOLD}║  Apple Find My · Google FMDN → AWS tracker          ║${RESET}\n"
    printf "  ${BOLD}╚══════════════════════════════════════════════════════╝${RESET}\n"
    printf "\n"

    # Status panel
    printf "  ${BOLD}Status${RESET}\n"
    divider
    if $SETUP_DONE; then
        if $IS_MAC; then
            printf "  Apple poller   $(status_dot $APPLE_STATUS)  ${APPLE_STATUS}\n"
        else
            printf "  Apple poller   ${DIM}●  (requires macOS)${RESET}\n"
        fi
        printf "  Google poller  $(status_dot $GOOGLE_STATUS)  ${GOOGLE_STATUS}\n"
        printf "  Map server     $(status_dot $($MAP_RUNNING && echo "running" || echo "stopped"))  $($MAP_RUNNING && echo "running at http://localhost:$(config_get map.port 7474)" || echo "stopped")\n"
    else
        printf "  ${YELLOW}${BOLD}● setup required${RESET}\n"
    fi
    printf "  OS             ${DIM}${OS}${RESET}\n\n"

    # Device panel
    printf "  ${BOLD}Device plugged in${RESET}\n"
    divider
    if [ -n "$PLUGGED_LINE" ]; then
        printf "  board    ${GREEN}${BOLD}● ${P_BOARD}${RESET}\n"
        printf "  serial   ${DIM}${P_SERIAL}${RESET}\n"
        if [ -n "$P_KEY" ]; then
            # Clean P_NETS to first line only (prevent double print)
            CLEAN_NETS=$(echo "$P_NETS" | head -1)
            printf "  key      ${GREEN}${BOLD}● ${P_KEY}${RESET}  ${DIM}[${CLEAN_NETS}]${RESET}\n"
        else
            printf "  key      ${YELLOW}${BOLD}● unlinked${RESET}  ${DIM}Keys → Link key to device${RESET}\n"
        fi
        printf "  battery  "; echo -e "${P_BATTERY}"
    else
        printf "  ${DIM}● no device detected${RESET}\n"
    fi
    divider
    printf "\n"

    # Actions
    printf "  ${BOLD}Actions${RESET}\n"

    if ! $SETUP_DONE; then
        printf "  ${CYAN}[1]${RESET}  Setup\n"
        printf "  ${DIM}[2]  Pollers         (locked)\n"
        printf "  [3]  Terminal dashboard  (locked)\n"
        printf "  [4]  Live map            (locked)\n"
        printf "  [5]  Keys               (locked)\n"
        printf "  [6]  Config             (locked)\n"
        printf "  [7]  Reflash firmware   (locked)\n"
        printf "  [8]  Deploy / update AWS(locked)${RESET}\n"
        printf "  ${CYAN}[Q]${RESET}  Quit\n"
        printf "\n  ${DIM}> ${RESET}"
        read -r choice
        case "$choice" in
            1) bash scripts/setup.sh ;;
            q|Q) printf "\n  ${DIM}bye${RESET}\n\n"; exit 0 ;;
            *) warn "Complete setup first."; sleep 1 ;;
        esac
        continue
    fi

    printf "  ${CYAN}[1]${RESET}  Pollers  ${DIM}(start · stop · monitor)${RESET}\n"
    printf "  ${CYAN}[2]${RESET}  Terminal dashboard\n"
    printf "  ${CYAN}[3]${RESET}  Live map  ${DIM}(opens in browser)${RESET}\n"
    printf "  ${CYAN}[4]${RESET}  View logs\n"
    printf "  ${CYAN}[5]${RESET}  Keys  ${DIM}(generate · link · delete · rename)${RESET}\n"
    printf "  ${CYAN}[6]${RESET}  Config  ${DIM}(accounts · networks · radius · intervals · display)${RESET}\n"
    printf "  ${CYAN}[7]${RESET}  Reflash firmware\n"
    printf "  ${CYAN}[8]${RESET}  AWS menu  ${DIM}(clean · deploy · update)${RESET}\n"
    printf "  ${CYAN}[9]${RESET}  Setup\n"
    printf "  ${CYAN}[Q]${RESET}  Quit\n"
    printf "\n  ${DIM}> ${RESET}"
    read -r choice

    case "$choice" in
        1) poller_menu ;;
        2)
            VENV="${VENV_DIR:-.venv}"
            [ -f "$VENV/bin/activate" ] && source "$VENV/bin/activate"
            CERT_FILE=$(python3 -c "import certifi; print(certifi.where())" 2>/dev/null || true)
            [ -n "$CERT_FILE" ] && export SSL_CERT_FILE="$CERT_FILE" REQUESTS_CA_BUNDLE="$CERT_FILE"
            python3 viewer/view.py
            ;;
        3)
            pkill -f "viewer/map/server.py" 2>/dev/null || true; sleep 1
            mkdir -p logs
            MAP_PORT=$(config_get "map.port" "7474")
            MAP_PORT=$MAP_PORT nohup python3 viewer/map/server.py >> logs/map.log 2>&1 &
            sleep 2
            if pgrep -f "viewer/map/server.py" > /dev/null 2>&1; then
                ok "Map server running at http://localhost:${MAP_PORT}"
                python3 -c "import webbrowser; webbrowser.open('http://localhost:${MAP_PORT}')"
            else
                err "Map server failed to start."
                if [ -f "logs/map_crash.log" ]; then
                    printf "\n  ${BOLD}Crash log:${RESET}\n"
                    tail -20 logs/map_crash.log
                elif [ -f "logs/map.log" ]; then
                    printf "\n  ${BOLD}Map log:${RESET}\n"
                    tail -10 logs/map.log
                else
                    warn "No log found. Try running manually: python3 viewer/map/server.py"
                fi
                printf "\n  Press Enter to continue..."; read -r
            fi
            ;;
        4)
            clear
            printf "\n  ${BOLD}Logs${RESET}\n\n"
            printf "  ${CYAN}[1]${RESET}  Apple poller   (logs/poller.log)\n"
            printf "  ${CYAN}[2]${RESET}  Google poller  (logs/google_poller.log)\n"
            printf "  ${CYAN}[3]${RESET}  Map server     (logs/map.log)\n"
            printf "\n  > "
            read -r LOG_CHOICE
            case "$LOG_CHOICE" in
                1) clear; printf "\n  ${BOLD}Apple poller logs${RESET}  ${DIM}(Ctrl+C to stop)${RESET}\n\n"; tail -50 logs/poller.log 2>/dev/null || warn "No logs yet."; printf "\n  Press Enter..."; read -r ;;
                2) clear; printf "\n  ${BOLD}Google poller logs${RESET}  ${DIM}(Ctrl+C to stop)${RESET}\n\n"; tail -50 logs/google_poller.log 2>/dev/null || warn "No logs yet."; printf "\n  Press Enter..."; read -r ;;
                3) clear; printf "\n  ${BOLD}Map server logs${RESET}  ${DIM}(Ctrl+C to stop)${RESET}\n\n"; tail -50 logs/map.log 2>/dev/null || warn "No logs yet."; printf "\n  Press Enter..."; read -r ;;
            esac
            ;;
        5) key_menu ;;
        6) config_menu ;;
        7)
            clear; printf "\n"
            printf "  ${BOLD}╔══════════════════════════════════════════╗${RESET}\n"
            printf "  ${BOLD}║  bleeper :: reflash firmware             ║${RESET}\n"
            printf "  ${BOLD}╚══════════════════════════════════════════╝${RESET}\n\n"
            note "Plug in the Feather and press Enter..."
            read -r; printf "\n"
            bash scripts/flash.sh
            restart_services_after_key_change "reflash"
            printf "\n  Press Enter to return..."; read -r
            ;;
        8) aws_menu ;;
        9) bash scripts/setup.sh ;;
        q|Q) printf "\n  ${DIM}bye${RESET}\n\n"; exit 0 ;;
        *) warn "Invalid choice."; sleep 1 ;;
    esac
done