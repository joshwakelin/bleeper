#!/usr/bin/env python3
"""
scripts/battery_monitor.py
Reads battery level from Feather nRF52840 serial output and writes to logs/battery.json.
Run automatically in background when pollers start.

The Feather firmware prints every 30s:
  Battery: 3.92V  75%
  Battery: not detected (USB only)
"""
import json, os, re, sys, time, glob
from pathlib import Path
from datetime import datetime, timezone

try:
    import serial
except ImportError:
    print("pyserial not installed — battery monitoring unavailable")
    sys.exit(0)

REPO_DIR    = Path(__file__).parent.parent.resolve()
BATTERY_FILE = REPO_DIR / "logs" / "battery.json"
BATTERY_FILE.parent.mkdir(exist_ok=True)

def find_port() -> str | None:
    ports = glob.glob("/dev/cu.usbmodem*") + glob.glob("/dev/ttyUSB*") + glob.glob("/dev/ttyACM*")
    return ports[0] if ports else None

def monitor():
    while True:
        port = find_port()
        if not port:
            time.sleep(10)
            continue
        try:
            with serial.Serial(port, 115200, timeout=5) as ser:
                print(f"[battery] Monitoring {port}")
                while True:
                    line = ser.readline().decode("utf-8", errors="ignore").strip()
                    if not line:
                        continue
                    # Parse: "Battery: 3.92V  75%"
                    m = re.match(r"Battery: ([\d.]+)V\s+(\d+)%", line)
                    if m:
                        voltage = float(m.group(1))
                        percent = int(m.group(2))
                        data = {
                            "voltage": voltage,
                            "percent": percent,
                            "status":  "ok" if percent > 20 else "low",
                            "updated": datetime.now(timezone.utc).isoformat(),
                            "port":    port,
                        }
                        BATTERY_FILE.write_text(json.dumps(data))
                        print(f"[battery] {voltage}V  {percent}%")
                    elif "not detected" in line.lower() and "battery" in line.lower():
                        data = {
                            "voltage": None,
                            "percent": None,
                            "status":  "usb_only",
                            "updated": datetime.now(timezone.utc).isoformat(),
                            "port":    port,
                        }
                        BATTERY_FILE.write_text(json.dumps(data))
        except Exception as e:
            print(f"[battery] Serial error: {e} — retrying in 10s")
            time.sleep(10)

if __name__ == "__main__":
    monitor()