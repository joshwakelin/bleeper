#!/usr/bin/env python3
"""
poller.py
Polls Apple's Find My network using the 'findmy' library,
decrypts location reports, and POSTs them to AWS.
"""

import asyncio
import base64
import json
import logging
import os
import time
from datetime import datetime, timezone
from pathlib import Path

import requests
import urllib3
urllib3.disable_warnings(urllib3.exceptions.InsecureRequestWarning)

# ── Config ─────────────────────────────────────────────────────────────────────
AWS_ENDPOINT  = os.environ.get("AWS_ENDPOINT", "")
POLL_INTERVAL = int(os.environ.get("POLL_INTERVAL", "60"))
KEYS_FILE     = os.environ.get("KEYS_FILE", "poller/keys.json")
ANISETTE_URL  = os.environ.get("ANISETTE_URL", "http://localhost:6969")

os.makedirs("logs", exist_ok=True)
import sys

class ColorFormatter(logging.Formatter):
    FORMATS = {
        logging.DEBUG:    "[2m%(asctime)s  --    %(message)s[0m",
        logging.INFO:     "%(asctime)s  [34m--[0m    %(message)s",
        logging.WARNING:  "%(asctime)s  [33mwarn[0m  %(message)s",
        logging.ERROR:    "%(asctime)s  [31merror[0m %(message)s",
        logging.CRITICAL: "%(asctime)s  [31merror[0m %(message)s",
    }
    def format(self, record):
        fmt = self.FORMATS.get(record.levelno, self.FORMATS[logging.INFO])
        formatter = logging.Formatter(fmt, datefmt="%H:%M:%S")
        return formatter.format(record)

# Color handler for terminal
_stream = logging.StreamHandler(sys.stdout)
_stream.setFormatter(ColorFormatter())

_file = logging.FileHandler("logs/poller.log")
_file.setFormatter(logging.Formatter("%(asctime)s  %(levelname)-7s %(message)s", datefmt="%H:%M:%S"))

# Named logger with propagate=False prevents double-printing from root logger
log = logging.getLogger("bleeper")
log.setLevel(logging.INFO)
log.propagate = False
log.addHandler(_stream)
log.addHandler(_file)

# Quiet noisy third-party loggers
for _noisy in ("findmy", "aiohttp", "asyncio", "urllib3"):
    logging.getLogger(_noisy).setLevel(logging.WARNING)


def load_keys() -> list[dict]:
    with open(KEYS_FILE) as f:
        keys = json.load(f)
    return keys if isinstance(keys, list) else [keys]


def post_to_aws(records: list[dict]) -> bool:
    if not records or not AWS_ENDPOINT:
        return True
    try:
        resp = requests.post(
            AWS_ENDPOINT,
            json={"records": records},
            headers={"Content-Type": "application/json"},
            timeout=10,
        )
        resp.raise_for_status()
        log.info(f"Uploaded {len(records)} record(s) to AWS.")
        return True
    except Exception as e:
        log.error(f"Failed to upload to AWS: {e}")
        return False


async def run():
    # Import findmy here so errors are clear
    try:
        from findmy import KeyPair
        from findmy.reports import RemoteAnisetteProvider, AppleAccount, AsyncAppleAccount
    except ImportError:
        log.error("findmy library not installed. Run: pip install findmy")
        return

    import getpass

    # Keys are reloaded each poll cycle so new devices appear without restart
    _keys_mtime = 0  # track file modification time

    # ── Apple session ──────────────────────────────────────────────────────────
    session_file = Path("poller/session.json")

    if not session_file.exists():
        log.error("No Apple session found. Authenticate via menu: Pollers → Authenticate Apple.")
        return

    try:
        account = AsyncAppleAccount.from_json(session_file)
        log.info("Apple session restored.")
    except Exception as e:
        log.error(f"Could not restore Apple session: {e}")
        log.error("Deleting bad session — re-authenticate via menu: Pollers → Authenticate Apple.")
        session_file.unlink(missing_ok=True)
        return

    log.info(f"Polling every {POLL_INTERVAL}s. Press Ctrl+C to stop.")

    # Track last-seen report timestamp per device to avoid redundant AWS uploads.
    # Key: device name  Value: timestamp_iso string of the last uploaded report
    seen_timestamps: dict[str, str] = {}

    while True:
        try:
            records = []
            poll_time = datetime.now(timezone.utc).isoformat()

            # Hot-reload keys.json if it changed since last cycle
            try:
                import os as _os
                _mtime = _os.path.getmtime(KEYS_FILE)
                if _mtime != _keys_mtime:
                    keys_data  = load_keys()
                    keypairs   = []
                    for k in keys_data:
                        try:
                            kp = KeyPair.from_b64(k["private_key"])
                            keypairs.append((k, kp))
                        except Exception as e:
                            log.warning(f"  Could not load key {k.get('name','?')}: {e}")
                    _keys_mtime = _mtime
                    log.info(f"Keys reloaded: {[k.get('name') for k in keys_data]}")
            except Exception as _ke:
                log.warning(f"Could not reload keys: {_ke}")

            for key_data, kp in keypairs:
                try:
                    # fetch_location_history returns all recent reports (0.10.x)
                    # Falls back to fetch_location for older versions
                    try:
                        reports = await account.fetch_location_history(kp)
                    except AttributeError:
                        reports = await account.fetch_location(kp)
                    if not isinstance(reports, list):
                        reports = [reports] if reports else []
                    log.info(f"  '{key_data.get('name','?')}': {len(reports)} report(s)")

                    for report in reports:
                        lat  = float(report.latitude)
                        lon  = float(report.longitude)
                        conf = int(report.confidence)
                        ts   = report.timestamp

                        record = {
                            "device_name":    key_data.get("name", "unknown"),
                            "latitude":       lat,
                            "longitude":      lon,
                            "confidence":     conf,
                            "status":         getattr(report, "status", None),
                            "timestamp_iso":  ts.isoformat() if hasattr(ts, "isoformat") else str(ts),
                            "timestamp_unix": ts.timestamp() if hasattr(ts, "timestamp") else time.time(),
                            "timestamp_raw":  getattr(report, "timestamp_raw", None),
                            "poll_time":      poll_time,
                            "adv_key_hex":    key_data.get("adv_key_hex", ""),
                            "status_code":    getattr(report, "status_code", None),
                            "payload_length": getattr(report, "payload_length", None),
                            "raw_payload_b64": (lambda p: p.hex() if isinstance(p, bytes) else str(p) if p else "")(getattr(report, "payload", "")),
                            "description":    getattr(report, "description", ""),
                        }
                        ts_iso = record["timestamp_iso"]
                        dev    = record["device_name"]

                        if seen_timestamps.get(dev) == ts_iso:
                            log.info(
                                f"    lat={lat:.6f} lon={lon:.6f} "
                                f"conf={conf} @ {ts_iso}  [skipped — same as last upload]"
                            )
                        else:
                            records.append(record)
                            seen_timestamps[dev] = ts_iso
                            log.info(
                                f"    lat={lat:.6f} lon={lon:.6f} "
                                f"conf={conf} @ {ts_iso}  [new]"
                            )
                except Exception as e:
                    err_str = str(e)
                    # Detect expired/invalid session — delete it so next start prompts re-auth
                    if "LoginState" in err_str or "REQUIRE_2FA" in err_str or "401" in err_str:
                        log.error(f"  Apple session invalid ({err_str})")
                        log.error("  Deleting session.json — re-authenticate via menu: Pollers → Authenticate Apple.")
                        session_file.unlink(missing_ok=True)
                        return  # Stop the poller — user must re-auth
                    log.warning(f"  Error fetching reports for '{key_data.get('name','?')}': {e}")

            if records:
                post_to_aws(records)
            else:
                log.info("No new reports this cycle (all skipped or no data from Apple).")

        except KeyboardInterrupt:
            log.info("Stopped.")
            break
        except Exception as e:
            log.error(f"Poll cycle error: {e}")

        await asyncio.sleep(POLL_INTERVAL)


def main():
    os.makedirs("logs", exist_ok=True)
    log.info("=== bleeper poller starting ===")
    asyncio.run(run())


if __name__ == "__main__":
    main()
