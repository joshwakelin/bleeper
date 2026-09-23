#!/bin/bash
# scripts/flash.sh
# Flashes bleeper BLE firmware to a connected Feather nRF52840.
#
# Flashing method: UF2 (drag-and-drop to the bootloader drive).
# This is the reliable method — it's just a file copy that the board's
# bootloader reads and writes to flash. It does NOT depend on the old
# serial DFU tool (adafruit-nrfutil), which breaks on newer Python
# versions, and it does NOT depend on the currently-running firmware
# cooperating with a software reset trigger. You put the board into
# bootloader mode yourself with a double-tap of RESET.
#
set -e
cd "$(dirname "$0")/.."

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

ok()     { printf "  ${GREEN}ok${RESET}    $*\n"; }
err()    { printf "  ${RED}error${RESET}  $*\n" >&2; exit 1; }
warn()   { printf "  ${YELLOW}warn${RESET}   $*\n"; }
note()   { printf "  ${BLUE}--${RESET}     $*\n"; }
header() { printf "\n${BOLD}==> $*${RESET}\n"; }

[ -f .env ] && export $(grep -v '^#' .env | grep -v '^$' | xargs 2>/dev/null) || true
VENV="${VENV_DIR:-.venv}"
if [ -f "$VENV/bin/activate" ]; then
    source "$VENV/bin/activate"
else
    warn "No venv found at $VENV — using system Python."
fi

KEYS_FILE="${KEYS_FILE:-poller/keys.json}"
DEVICE_REGISTRY="poller/devices.json"

printf "\n"
printf "  ${BOLD}╔══════════════════════════════════════════╗${RESET}\n"
printf "  ${BOLD}║  bleeper :: flash firmware               ║${RESET}\n"
printf "  ${BOLD}╚══════════════════════════════════════════╝${RESET}\n"

[ -f "$KEYS_FILE" ] || err "No keys found at $KEYS_FILE. Run setup first."

# ── [1/3] Detect device ─────────────────────────────────────────────────────────
header "[1/3] Detecting device"
note "Plug in your Feather now (or it may already be detected)..."
printf "\n"

WAITED=0
DEVICE_INFO=""
while [ $WAITED -lt 30 ]; do
    DEVICE_INFO=$(python3 - << 'PYEOF' 2>/dev/null
import subprocess, json, glob
try:
    out  = subprocess.check_output(["system_profiler","SPUSBDataType","-json"], stderr=subprocess.DEVNULL).decode()
    data = json.loads(out)
except Exception:
    raise SystemExit(0)
def walk(items):
    for item in items:
        name   = item.get("_name", "")
        serial = item.get("serial_num", "").strip()
        if serial and any(k in name.lower() for k in ["feather","adafruit","nrf52","cdc","serial","arduino"]):
            ports = sorted(glob.glob("/dev/cu.usbmodem*"))
            print(f"{ports[0] if ports else 'unknown'}|{serial}|{name}")
            return
        if "_items" in item:
            walk(item["_items"])
if isinstance(data, dict):
    [walk(v) for v in data.values() if isinstance(v, list)]
elif isinstance(data, list):
    walk(data)
PYEOF
    )
    [ -n "$DEVICE_INFO" ] && break
    printf "  ${BLUE}--${RESET}     Waiting for device.\n"
    sleep 1
    WAITED=$((WAITED + 1))
done

[ -n "$DEVICE_INFO" ] || err "No Feather detected after 30s. Check USB cable."

PORT=$(echo "$DEVICE_INFO"   | cut -d'|' -f1)
SERIAL=$(echo "$DEVICE_INFO" | cut -d'|' -f2)
BOARD=$(echo "$DEVICE_INFO"  | cut -d'|' -f3)

ok "Detected: $BOARD"
note "Serial : $SERIAL"

# ── Match key to this device ────────────────────────────────────────────────────
# Look up which key this device's serial is linked to (devices.json).
DEVICE_NAME=$(python3 - "$SERIAL" "$DEVICE_REGISTRY" 2>/dev/null << 'PYEOF'
import json, sys, os
serial, path = sys.argv[1], sys.argv[2]
if not os.path.exists(path):
    print(""); raise SystemExit(0)
try:
    registry = json.load(open(path))
    print(registry.get(serial, {}).get("key_name", ""))
except Exception:
    print("")
PYEOF
)

# If this device isn't linked yet (brand-new board), help the user link it
# right here instead of sending them back to the menu.
if [ -z "$DEVICE_NAME" ]; then
    note "This device (serial: $SERIAL) isn't linked to a key yet."
    printf "\n"

    # List available keys (portable: works on macOS bash 3.2, no mapfile)
    KEY_LIST=()
    while IFS= read -r line; do
        [ -n "$line" ] && KEY_LIST+=("$line")
    done < <(python3 - "$KEYS_FILE" << 'PYEOF'
import json, sys
try:
    keys = json.load(open(sys.argv[1]))
    if not isinstance(keys, list): keys = [keys]
    for k in keys:
        n = k.get("name")
        if n: print(n)
except Exception:
    pass
PYEOF
)

    if [ ${#KEY_LIST[@]} -eq 0 ]; then
        err "No keys exist yet. Create one first: menu → Keys → Generate."
    elif [ ${#KEY_LIST[@]} -eq 1 ]; then
        DEVICE_NAME="${KEY_LIST[0]}"
        note "Only one key exists — linking this device to '${DEVICE_NAME}'."
    else
        printf "  Which key should this device use?\n\n"
        i=1
        for k in "${KEY_LIST[@]}"; do
            printf "    ${CYAN}[$i]${RESET} $k\n"
            i=$((i + 1))
        done
        printf "\n  Enter a number: "
        read -r CHOICE
        if ! [[ "$CHOICE" =~ ^[0-9]+$ ]] || [ "$CHOICE" -lt 1 ] || [ "$CHOICE" -gt ${#KEY_LIST[@]} ]; then
            err "Invalid choice."
        fi
        DEVICE_NAME="${KEY_LIST[$((CHOICE - 1))]}"
    fi

    # Persist the link into devices.json so future flashes are automatic.
    python3 - "$SERIAL" "$DEVICE_NAME" "$BOARD" "$DEVICE_REGISTRY" << 'PYEOF'
import json, sys, os
serial, name, board, path = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
reg = {}
if os.path.exists(path):
    try: reg = json.load(open(path))
    except Exception: reg = {}
reg[serial] = {"key_name": name, "board": board}
os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
json.dump(reg, open(path, "w"), indent=2)
PYEOF
    ok "Linked device to '$DEVICE_NAME'."
fi

# Verify the linked key actually exists in keys.json.
KEY_OK=$(python3 - "$DEVICE_NAME" "$KEYS_FILE" 2>/dev/null << 'PYEOF'
import json, sys
name = sys.argv[1]
keys = json.load(open(sys.argv[2]))
if not isinstance(keys, list): keys = [keys]
print("ok" if any(k.get("name") == name for k in keys) else "")
PYEOF
)

[ -n "$KEY_OK" ] || err "Key '$DEVICE_NAME' not found in $KEYS_FILE. Re-link via menu → Keys → Link key to device."

ok "Key matched: '$DEVICE_NAME'"

# ── [2/3] Build firmware ────────────────────────────────────────────────────────
header "[2/3] Building firmware"

ARDUINO_CLI="$HOME/.bleeper/arduino-cli"

if [ ! -f "$ARDUINO_CLI" ]; then
    note "Installing Arduino CLI..."
    mkdir -p "$HOME/.bleeper"
    curl -fsSL https://raw.githubusercontent.com/arduino/arduino-cli/master/install.sh \
        | BINDIR="$HOME/.bleeper" sh
    ok "Arduino CLI installed."
fi

"$ARDUINO_CLI" config init --overwrite > /dev/null 2>&1 || true
"$ARDUINO_CLI" config add board_manager.additional_urls \
    https://adafruit.github.io/arduino-board-index/package_adafruit_index.json > /dev/null 2>&1 || true

if ! "$ARDUINO_CLI" core list 2>/dev/null | grep -q "adafruit:nrf52"; then
    note "Installing Adafruit nRF52 board package (first run, ~2 min)..."
    "$ARDUINO_CLI" core update-index > /dev/null 2>&1 || true
    "$ARDUINO_CLI" core install adafruit:nrf52 2>&1 | grep -E "Download|Install|already|error|Error" | head -10
    "$ARDUINO_CLI" core list 2>/dev/null | grep -q "adafruit:nrf52" \
        || err "Board package installation failed. Check your internet connection and try again."
    ok "Board package installed."
else
    ok "Board package ready."
fi

SKETCH_DIR="$HOME/.bleeper/sketches/${DEVICE_NAME}"
BUILD_DIR="$HOME/.bleeper/builds/${DEVICE_NAME}"
mkdir -p "$BUILD_DIR"

# Which networks are enabled for this key?
NETWORKS=$(python3 - "$DEVICE_NAME" "$KEYS_FILE" << 'PYEOF'
import json, sys
name, kf = sys.argv[1], sys.argv[2]
try:
    keys = json.load(open(kf))
    if not isinstance(keys, list): keys = [keys]
    for k in keys:
        if k.get("name") == name:
            nets = k.get("networks", {"apple_findmy": True, "google_fmdn": True})
            parts = []
            if nets.get("apple_findmy", True): parts.append("apple")
            if nets.get("google_fmdn",  True): parts.append("google")
            print(" ".join(parts))
            sys.exit(0)
except: pass
print("apple google")
PYEOF
)

note "Networks: $NETWORKS"

python3 poller/generate_firmware.py "$DEVICE_NAME" \
    --keys-file "$KEYS_FILE" \
    --networks $NETWORKS \
    --out-dir "$HOME/.bleeper/sketches"
[ $? -eq 0 ] || err "Firmware generation failed."
ok "Sketch written for '$DEVICE_NAME'."

note "Compiling — first run takes 30–90s, please wait..."
printf "\n"
set +e
"$ARDUINO_CLI" compile \
    --fqbn adafruit:nrf52:feather52840 \
    --output-dir "$BUILD_DIR" \
    "$SKETCH_DIR"
COMPILE_EXIT=$?
set -e
printf "\n"

[ $COMPILE_EXIT -eq 0 ] || err "Compilation failed (exit $COMPILE_EXIT). Check output above."

HEX_FILE="$BUILD_DIR/${DEVICE_NAME}.ino.hex"
if [ ! -f "$HEX_FILE" ]; then
    HEX_FILE=$(find "$BUILD_DIR" -name "*.hex" 2>/dev/null | head -1)
    [ -n "$HEX_FILE" ] || err "No .hex file found in $BUILD_DIR — compilation may have failed silently."
fi
ok "Compiled successfully."

# Convert the compiled hex into a UF2 image for drag-and-drop flashing.
note "Building UF2 image..."
UF2_FILE="$BUILD_DIR/${DEVICE_NAME}.uf2"
UF2CONV="$HOME/.bleeper/uf2conv.py"
if [ ! -f "$UF2CONV" ]; then
    mkdir -p "$HOME/.bleeper"
    # Microsoft's uf2 repo is the canonical, stable source for uf2conv.py.
    curl -fsSL https://raw.githubusercontent.com/microsoft/uf2/master/utils/uf2conv.py \
        -o "$UF2CONV" 2>/dev/null || true
    curl -fsSL https://raw.githubusercontent.com/microsoft/uf2/master/utils/uf2families.json \
        -o "$HOME/.bleeper/uf2families.json" 2>/dev/null || true
fi
[ -f "$UF2CONV" ] || err "Could not download uf2conv.py. Check your internet connection."

python3 "$UF2CONV" "$HEX_FILE" --convert --family 0xADA52840 --output "$UF2_FILE" > /dev/null 2>&1 \
    || err "UF2 conversion failed."
[ -f "$UF2_FILE" ] || err "UF2 file was not created."
ok "UF2 image ready."

# ── [3/3] Flash ─────────────────────────────────────────────────────────────────
header "[3/3] Flashing"
printf "\n"
printf "  ${BOLD}Double-tap the RESET button on the Feather now.${RESET}\n"
note "The red LED will pulse and a drive named FTHR840BOOT will appear."
printf "  Press Enter once you've done the double-tap: "
read -r _

# Wait for the bootloader drive to mount (double-tap can take a moment)
note "Waiting for FTHR840BOOT..."
BOOT_WAIT=0
while [ $BOOT_WAIT -lt 15 ]; do
    [ -d "/Volumes/FTHR840BOOT" ] && break
    sleep 1
    BOOT_WAIT=$((BOOT_WAIT + 1))
done

if [ ! -d "/Volumes/FTHR840BOOT" ]; then
    err "FTHR840BOOT drive did not appear. Double-tap RESET (two quick presses) and re-run."
fi

ok "Bootloader drive found."

# SoftDevice sanity check — the drive is already mounted from the double-tap
# above, so this costs no extra step. Our compiled firmware is an application
# built against Nordic's S140 SoftDevice (the BLE stack); it does NOT contain
# the SoftDevice itself and assumes it's already on the board. New Adafruit
# Feathers ship with S140 present, so this normally just passes. But if a
# board's SoftDevice was ever wiped (e.g. by a CircuitPython/MicroPython UF2),
# our app would flash fine yet crash on boot with a rapid-red LED. We detect
# that here and tell the user exactly how to fix it, instead of leaving them
# with a mysterious dead board.
if [ -f "/Volumes/FTHR840BOOT/INFO_UF2.TXT" ]; then
    if grep -qi "SoftDevice: S140" "/Volumes/FTHR840BOOT/INFO_UF2.TXT"; then
        ok "SoftDevice S140 present."
    elif grep -qi "SoftDevice: not found\|SoftDevice: none" "/Volumes/FTHR840BOOT/INFO_UF2.TXT"; then
        printf "\n"
        warn "This board is missing the S140 SoftDevice (BLE stack)."
        warn "The firmware would flash but then crash on boot (rapid red LED)."
        printf "\n"
        note "To fix (one-time): install the Adafruit nRF52 bootloader+SoftDevice"
        note "combo UF2, which you can flash the same drag-and-drop way:"
        note "  1. Download 'update-...bootloader-0.9.x_s140_6.1.1.uf2' from:"
        note "     https://github.com/adafruit/Adafruit_nRF52_Bootloader/releases"
        note "  2. Double-tap RESET, drag that .uf2 onto FTHR840BOOT."
        note "  3. Then re-run this flash."
        printf "\n"
        printf "  Type SKIP to flash anyway (will likely crash), or press Enter to abort: "
        read -r _SD_CONFIRM
        if [ "$_SD_CONFIRM" != "SKIP" ]; then
            err "Aborted. Restore the SoftDevice, then re-run flash."
        fi
        warn "Flashing anyway at your request..."
    fi
    # Any other/unreadable value: stay quiet and proceed (common on some
    # bootloader versions that don't print a SoftDevice line at all).
fi

# Copy the UF2. IMPORTANT: cp almost always reports an I/O error here, and
# that error MEANS SUCCESS — the bootloader writes the image to flash and
# immediately reboots + unmounts the drive mid-copy, so cp sees the volume
# vanish and returns non-zero. We therefore ignore cp's exit code and verify
# success by checking whether the drive unmounted (i.e. the board rebooted).
note "Copying firmware to the board..."
cp "$UF2_FILE" "/Volumes/FTHR840BOOT/" 2>/dev/null || true
sleep 3

FLASH_OK=0
if [ ! -d "/Volumes/FTHR840BOOT" ]; then
    FLASH_OK=1
else
    # Drive still mounted — try once more, it occasionally needs a second write.
    note "Retrying copy..."
    cp "$UF2_FILE" "/Volumes/FTHR840BOOT/" 2>/dev/null || true
    sleep 3
    [ ! -d "/Volumes/FTHR840BOOT" ] && FLASH_OK=1
fi

if [ $FLASH_OK -ne 1 ]; then
    err "Flash did not take — the drive is still mounted. Double-tap RESET and re-run."
fi

ok "Firmware written — board is rebooting."
note "Waiting for board to come back up..."
sleep 4

# ── Verify the new firmware actually booted ─────────────────────────────────────
NEWPORT=$(ls /dev/cu.usbmodem* 2>/dev/null | head -1)
VERIFIED=0
if [ -n "$NEWPORT" ]; then
    BOOT_TEXT=$(python3 - "$NEWPORT" "$DEVICE_NAME" << 'PYEOF' 2>/dev/null
import sys, time
port, name = sys.argv[1], sys.argv[2]
try:
    import serial
except Exception:
    print("NOSERIAL"); raise SystemExit(0)
try:
    s = serial.Serial(port, 115200, timeout=2)
    time.sleep(1.5)
    data = s.read(400).decode("utf-8", "ignore")
    s.close()
    # The firmware prints "bleeper :: <name>" at boot and "key loaded" lines.
    if name in data or "key loaded" in data or "Switched to" in data:
        print("OK")
    elif data.strip():
        print("SOMEDATA")
    else:
        print("NODATA")
except Exception:
    print("ERR")
PYEOF
)
    case "$BOOT_TEXT" in
        OK)       VERIFIED=1 ;;
        *)        VERIFIED=0 ;;
    esac
fi

printf "\n"
if [ $VERIFIED -eq 1 ]; then
    ok "Verified — '${DEVICE_NAME}' firmware is running and broadcasting."
else
    ok "Firmware flashed — '${DEVICE_NAME}' should now be broadcasting."
    note "(Could not auto-verify serial output, but the flash completed.)"
    note "To check manually: screen ${NEWPORT:-/dev/cu.usbmodem*} 115200"
fi

printf "\n"
note "LED guide:  3× red = booted   ·   slow blue pulse = advertising"
printf "\n"