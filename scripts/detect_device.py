#!/usr/bin/env python3
"""
scripts/detect_device.py
Cross-platform USB device detection for nRF52840 Feather and similar boards.
Tries pyserial first, falls back to system_profiler on macOS.

Prints: PORT|SERIAL|BOARD_NAME
or nothing if no device found.
"""
import sys, os, glob

FEATHER_KEYWORDS = [
    "feather", "adafruit", "nrf52", "nrf52840", "xiao",
    "arduino", "cdc", "serial", "cp210",
]

FEATHER_VIDS = {0x239A, 0x2886, 0x1915, 0x10C4}


def try_pyserial():
    try:
        import serial.tools.list_ports as lp
    except ImportError:
        return None

    ports = list(lp.comports())
    for port in ports:
        desc     = (port.description  or "").lower()
        mfr      = (port.manufacturer or "").lower()
        prod     = (port.product      or "").lower()
        combined = f"{desc} {mfr} {prod}"

        is_feather = (
            any(kw in combined for kw in FEATHER_KEYWORDS)
            or (port.vid in FEATHER_VIDS)
        )

        # On macOS pyserial often returns generic names — also accept any
        # /dev/cu.usbmodem* port even without a matching name
        if not is_feather and port.device and "usbmodem" in port.device:
            is_feather = True

        if is_feather:
            serial_num = port.serial_number or ""
            board      = port.product or port.description or "Feather nRF52840"
            return f"{port.device}|{serial_num}|{board}"

    return None


def try_system_profiler():
    """macOS fallback using system_profiler."""
    try:
        import subprocess, json
        out  = subprocess.check_output(
            ["system_profiler", "SPUSBDataType", "-json"],
            stderr=subprocess.DEVNULL
        ).decode()
        data = json.loads(out)
    except Exception:
        return None

    def walk(items):
        for item in items:
            name   = item.get("_name", "")
            serial = item.get("serial_num", "").strip()
            if serial and any(k in name.lower() for k in FEATHER_KEYWORDS):
                ports = sorted(glob.glob("/dev/cu.usbmodem*"))
                port  = ports[0] if ports else "unknown"
                return f"{port}|{serial}|{name}"
            if "_items" in item:
                result = walk(item["_items"])
                if result:
                    return result
        return None

    if isinstance(data, dict):
        for v in data.values():
            if isinstance(v, list):
                result = walk(v)
                if result:
                    return result
    elif isinstance(data, list):
        return walk(data)
    return None


def try_usbmodem_direct():
    """Last resort: any /dev/cu.usbmodem* port is likely a Feather on macOS."""
    ports = sorted(glob.glob("/dev/cu.usbmodem*"))
    if ports:
        return f"{ports[0]}|unknown|Feather (detected via port)"
    return None


def main():
    result = try_pyserial()
    if result:
        print(result); return

    if sys.platform == "darwin":
        result = try_system_profiler()
        if result:
            print(result); return

        result = try_usbmodem_direct()
        if result:
            print(result); return


if __name__ == "__main__":
    main()