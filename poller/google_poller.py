#!/usr/bin/env python3
"""
poller/google_poller.py
Google FMDN poller — wraps leonboe1/GoogleFindMyTools correctly.

Key facts from reading the source:
- get_location_data_for_device() prints results and returns None
- We must patch it to intercept the WrappedLocation objects before they're printed
- Must os.chdir(GOOGLE_TOOLS_DIR) before any imports (relative file paths)
- FCM is async: sends request via nova API, waits for FCM push, then decrypts
"""

import json, logging, os, sys, time
from datetime import datetime, timezone
from pathlib import Path
import requests as _requests

AWS_ENDPOINT  = os.environ.get("AWS_ENDPOINT", "")
POLL_INTERVAL = int(os.environ.get("POLL_INTERVAL", "60"))
GOOGLE_TOOLS_DIR = Path.home() / ".bleeper" / "GoogleFindMyTools"

# Resolve log path absolutely BEFORE any chdir happens
_REPO_DIR = Path(os.getcwd()).resolve()
_LOG_DIR  = _REPO_DIR / "logs"
_LOG_DIR.mkdir(exist_ok=True)
_LOG_FILE = _LOG_DIR / "google_poller.log"

class ColorFormatter(logging.Formatter):
    FORMATS = {
        logging.INFO:    "%(asctime)s  \033[34m--\033[0m    %(message)s",
        logging.WARNING: "%(asctime)s  \033[33mwarn\033[0m  %(message)s",
        logging.ERROR:   "%(asctime)s  \033[31merror\033[0m %(message)s",
    }
    def format(self, record):
        fmt = self.FORMATS.get(record.levelno, self.FORMATS[logging.INFO])
        return logging.Formatter(fmt, datefmt="%H:%M:%S").format(record)

# Kill root logger handlers to prevent double printing
logging.root.handlers = []
logging.root.setLevel(logging.CRITICAL)

_sh = logging.StreamHandler(sys.stdout)
_sh.setFormatter(ColorFormatter())
_fh = logging.FileHandler(str(_LOG_FILE))
_fh.setFormatter(logging.Formatter("%(asctime)s  %(levelname)-7s %(message)s", datefmt="%H:%M:%S"))

log = logging.getLogger("bleeper.google")
log.handlers = [_sh, _fh]
log.setLevel(logging.INFO)
log.propagate = False

# Suppress noisy third-party loggers
for _noisy in ("urllib3", "requests", "aiohttp", "asyncio", "frida", "httpx",
               "googleapiclient", "google", "fcm", "firebase"):
    _l = logging.getLogger(_noisy)
    _l.setLevel(logging.CRITICAL)
    _l.propagate = False


def check_auth() -> bool:
    secrets = GOOGLE_TOOLS_DIR / "Auth" / "secrets.json"
    if not secrets.exists():
        log.error("No Google session. Authenticate via menu: Pollers → [2]")
        return False
    try:
        d = json.loads(secrets.read_text())
        if not d.get("aas_token"):
            log.error("Google session incomplete. Re-authenticate via menu.")
            return False
    except Exception as e:
        log.error(f"Could not read secrets.json: {e}")
        return False
    return True


def post_to_aws(records: list) -> bool:
    if not records or not AWS_ENDPOINT:
        return True
    try:
        resp = _requests.post(
            AWS_ENDPOINT,
            json={"records": records},
            headers={"Content-Type": "application/json"},
            timeout=10,
        )
        resp.raise_for_status()
        log.info(f"Uploaded {len(records)} Google record(s) to AWS.")
        return True
    except Exception as e:
        log.error(f"AWS upload failed: {e}")
        return False


def setup_and_import():
    """Setup path, chdir, import GoogleFindMyTools modules."""
    if not GOOGLE_TOOLS_DIR.exists():
        log.error(f"GoogleFindMyTools not found at {GOOGLE_TOOLS_DIR}")
        return None, None, None

    tools_str = str(GOOGLE_TOOLS_DIR)
    if tools_str not in sys.path:
        sys.path.insert(0, tools_str)

    # CRITICAL: GoogleFindMyTools uses relative paths for secrets.json, proto files etc
    os.chdir(GOOGLE_TOOLS_DIR)

    try:
        from NovaApi.ListDevices.nbe_list_devices import request_device_list
        from ProtoDecoders.decoder import parse_device_list_protobuf, get_canonic_ids
        # create_location_request may not exist in all versions — import safely
        try:
            from NovaApi.ExecuteAction.LocateTracker.location_request import create_location_request
        except ImportError:
            pass  # handled inside get_locations_for_device
        return request_device_list, parse_device_list_protobuf, get_canonic_ids
    except ImportError as e:
        log.error(f"Import failed: {e}")
        log.error(f"Install deps: pip install -r {GOOGLE_TOOLS_DIR}/requirements.txt")
        return None, None, None


def get_locations_for_device(canonic_id, device_name: str, timeout: int = 30) -> list:
    """
    Request location for a device and return list of location dicts.
    Patches the decrypt function to capture results instead of printing.
    """
    captured = []

    # Monkey-patch decrypt_location_response_locations to capture instead of print
    try:
        import NovaApi.ExecuteAction.LocateTracker.decrypt_locations as dl_mod
        from ProtoDecoders import DeviceUpdate_pb2, Common_pb2
        import hashlib

        original_decrypt = dl_mod.decrypt_location_response_locations

        def capturing_decrypt(device_update_protobuf):
            try:
                device_registration = device_update_protobuf.deviceMetadata.information.deviceRegistration
                identity_key = dl_mod.retrieve_identity_key(device_registration)
                locations_proto = device_update_protobuf.deviceMetadata.information.locationInformation.reports.recentLocationAndNetworkLocations
                is_mcu = dl_mod.is_mcu_tracker(device_registration)

                network_locations      = list(locations_proto.networkLocations)
                network_locations_time = list(locations_proto.networkLocationTimestamps)

                if locations_proto.HasField("recentLocation"):
                    network_locations.append(locations_proto.recentLocation)
                    network_locations_time.append(locations_proto.recentLocationTimestamp)

                for loc, ts in zip(network_locations, network_locations_time):
                    if loc.status == Common_pb2.Status.SEMANTIC:
                        continue

                    enc_loc   = loc.geoLocation.encryptedReport.encryptedLocation
                    pub_key_r = loc.geoLocation.encryptedReport.publicKeyRandom

                    try:
                        if pub_key_r == b"":
                            from KeyBackup.cloud_key_decryptor import decrypt_aes_gcm
                            decrypted = decrypt_aes_gcm(hashlib.sha256(identity_key).digest(), enc_loc)
                        else:
                            from FMDNCrypto.foreign_tracker_cryptor import decrypt
                            time_offset = 0 if is_mcu else loc.geoLocation.deviceTimeOffset
                            decrypted   = decrypt(identity_key, enc_loc, pub_key_r, time_offset)

                        proto_loc = DeviceUpdate_pb2.Location()
                        proto_loc.ParseFromString(decrypted)
                        lat = proto_loc.latitude  / 1e7
                        lon = proto_loc.longitude / 1e7

                        captured.append({
                            "latitude":    lat,
                            "longitude":   lon,
                            "confidence":  int(loc.geoLocation.accuracy),
                            "timestamp_unix": float(ts.seconds),
                            "timestamp_iso": datetime.fromtimestamp(ts.seconds, tz=timezone.utc).isoformat(),
                        })
                    except Exception as e:
                        log.warning(f"  Could not decrypt one location: {e}")

            except Exception as e:
                log.warning(f"  Decrypt failed: {e}")

        dl_mod.decrypt_location_response_locations = capturing_decrypt

        # Also patch location_request to return result (not just call decrypt)
        import NovaApi.ExecuteAction.LocateTracker.location_request as lr_mod
        from Auth.fcm_receiver import FcmReceiver
        from NovaApi.ExecuteAction.LocateTracker.location_request import create_location_request
        from NovaApi.nova_request import nova_request
        from NovaApi.scopes import NOVA_ACTION_API_SCOPE
        from NovaApi.util import generate_random_uuid
        from ProtoDecoders.decoder import parse_device_update_protobuf

        result_holder = [None]
        request_uuid  = generate_random_uuid()

        def handle_response(response):
            device_update = parse_device_update_protobuf(response)
            if device_update.fcmMetadata.requestUuid == request_uuid:
                result_holder[0] = device_update

        fcm_token   = FcmReceiver().register_for_location_updates(handle_response)
        hex_payload = create_location_request(canonic_id, fcm_token, request_uuid)
        nova_request(NOVA_ACTION_API_SCOPE, hex_payload)

        log.info(f"  Waiting for FCM response (max {timeout}s)...")
        waited = 0.0
        while result_holder[0] is None and waited < timeout:
            time.sleep(0.5)
            waited += 0.5

        if result_holder[0] is None:
            log.warning(f"  '{device_name}': FCM response timed out after {timeout}s")
        else:
            capturing_decrypt(result_holder[0])

        # Restore original
        dl_mod.decrypt_location_response_locations = original_decrypt

    except Exception as e:
        log.error(f"  Location request failed for '{device_name}': {e}")

    return captured


def run_google_poller():
    if not GOOGLE_TOOLS_DIR.exists():
        log.error(f"GoogleFindMyTools not found at {GOOGLE_TOOLS_DIR}")
        return

    if not check_auth():
        return

    request_device_list, parse_device_list_protobuf, get_canonic_ids = setup_and_import()
    if not request_device_list:
        return

    # ── Check if any devices are registered ────────────────────────────────────
    log.info("Checking for registered Google FMDN devices...")
    try:
        result_hex  = request_device_list()
        device_list = parse_device_list_protobuf(result_hex)
        canonic_ids = get_canonic_ids(device_list)
    except Exception as e:
        log.error(f"Could not fetch device list: {e}")
        return

    if not canonic_ids:
        log.warning("No Google FMDN devices registered on this account.")
        log.info("Attempting to auto-provision keys from poller/keys.json...")

        # Try to provision each key that has Google enabled
        import subprocess as _sp
        provisioned_any = False

        # Attempt provisioning directly
        os.chdir(_REPO_DIR)  # back to repo root for keys.json
        keys_file = _REPO_DIR / "poller" / "keys.json"
        if keys_file.exists():
            import json as _json
            try:
                keys = _json.loads(keys_file.read_text())
                if not isinstance(keys, list): keys = [keys]
                google_keys = [k for k in keys if k.get("networks", {}).get("google_fmdn", True)]
                for k in google_keys:
                    key_name = k.get("name", "")
                    if not key_name or k.get("google_eid_hex"):
                        continue  # skip already provisioned
                    log.info(f"  Auto-provisioning '{key_name}'...")
                    result = _sp.run(
                        [sys.executable, "scripts/google_provision.py", key_name,
                         "--keys-file", str(keys_file)],
                        capture_output=True, text=True,
                        cwd=str(_REPO_DIR)
                    )
                    if result.returncode == 0:
                        log.info(f"  '{key_name}' provisioned successfully.")
                        provisioned_any = True
                    else:
                        log.warning(f"  Could not provision '{key_name}': {result.stderr.strip()}")
            except Exception as e:
                log.warning(f"Auto-provision attempt failed: {e}")

        if provisioned_any:
            # Re-fetch device list after provisioning
            log.info("Re-checking device list after provisioning...")
            os.chdir(GOOGLE_TOOLS_DIR)
            try:
                result_hex  = request_device_list()
                device_list = parse_device_list_protobuf(result_hex)
                canonic_ids = get_canonic_ids(device_list)
            except Exception as e:
                log.error(f"Could not re-fetch device list: {e}")
                return

        if not canonic_ids:
            log.error("No devices found after provisioning attempt.")
            log.error("Check android.com/find — devices may take a few minutes to appear.")
            log.error("Restart the Google poller once a device appears there.")
            return

        log.info(f"Found {len(canonic_ids)} device(s) after provisioning.")
    else:
        log.info(f"Found {len(canonic_ids)} registered device(s).")

    # Ensure we're in the right directory for the poll loop
    os.chdir(GOOGLE_TOOLS_DIR)

    # Re-suppress root logger after GoogleFindMyTools imports (they may re-enable it)
    logging.root.handlers = []
    logging.root.setLevel(logging.CRITICAL)

    log.info("=== bleeper Google FMDN poller starting ===")
    # Persistent dedup: track ALL uploaded (device, timestamp) pairs, saved to disk.
    # (The old single-timestamp-per-device dict silently dropped batched reports
    #  and "recovered" them on restart when the in-memory dict cleared.)
    import json as _json_seen
    _seen_file = (_REPO_DIR / "logs" / "google_seen.json").resolve()
    _seen_file.parent.mkdir(exist_ok=True)
    def _load_seen():
        try:
            return set(tuple(x) for x in _json_seen.loads(_seen_file.read_text()))
        except Exception:
            return set()
    def _save_seen(s):
        try:
            # Keep only the most recent 5000 to bound file size
            _seen_file.write_text(_json_seen.dumps([list(x) for x in list(s)[-5000:]]))
        except Exception as _e:
            log.warning(f"Could not persist dedup state: {_e}")
    seen_pairs = _load_seen()
    # Start at 0 so re-announcement runs on the very first cycle (refreshes 4-day window)
    last_announcement = 0

    while True:
        try:
            poll_time = datetime.now(timezone.utc).isoformat()
            records   = []
            newly_added = []  # pairs added this cycle, committed to seen only on upload success

            # ── Check for newly added unprovisioned keys each cycle ───────────
            import json as _json, subprocess as _sp
            _keys_file = (_REPO_DIR / "poller" / "keys.json").resolve()
            if _keys_file.exists():
                try:
                    _keys = _json.loads(_keys_file.read_text())
                    if not isinstance(_keys, list): _keys = [_keys]
                    _needs_provision = [
                        _k.get("name","") for _k in _keys
                        if _k.get("name")
                        and _k.get("networks", {}).get("google_fmdn", True)
                        and not _k.get("google_eid_hex")
                    ]
                    for _name in _needs_provision:
                        log.info(f"New unprovisioned key found: '{_name}' — provisioning...")
                        _r = _sp.run(
                            [sys.executable,
                             str((_REPO_DIR / "scripts" / "google_provision.py").resolve()),
                             _name,
                             "--keys-file", str(_keys_file)],
                            capture_output=True, text=True, cwd=str(_REPO_DIR)
                        )
                        if _r.returncode == 0:
                            log.info(f"  '{_name}' provisioned successfully.")
                            # Verify EID was actually saved
                            _refreshed = _json.loads(_keys_file.read_text())
                            if not isinstance(_refreshed, list): _refreshed = [_refreshed]
                            _saved = any(k.get("name") == _name and k.get("google_eid_hex") for k in _refreshed)
                            if not _saved:
                                log.warning(f"  '{_name}' EID not found in keys.json after provision — will retry next cycle")
                        else:
                            log.warning(f"  Could not provision '{_name}': {_r.stderr.strip()[:200]}")
                except Exception as _pe:
                    log.warning(f"Provision check error: {_pe}")

            # Re-announce every 3 days (Google requires it every 4 days)
            # Uses --reannounce flag which updates existing registration without creating duplicates
            import time as _time
            if _time.time() - last_announcement > (2 * 24 * 3600):  # every 2 days (window is 4)
                log.info("Re-announcing devices to Google (required every 4 days)...")
                try:
                    import json as _json2
                    _kf = _REPO_DIR / "poller" / "keys.json"
                    if _kf.exists():
                        _keys2 = _json2.loads(_kf.read_text())
                        if not isinstance(_keys2, list): _keys2 = [_keys2]
                        for _k2 in _keys2:
                            if _k2.get("networks", {}).get("google_fmdn", True) and _k2.get("google_eid_hex"):
                                _name2 = _k2.get("name", "")
                                _r2 = _sp.run(
                                    [sys.executable, "scripts/google_provision.py", _name2,
                                     "--keys-file", str(_kf), "--reannounce"],
                                    capture_output=True, text=True, cwd=str(_REPO_DIR)
                                )
                                if _r2.returncode == 0:
                                    log.info(f"  Re-announced '{_name2}'.")
                                else:
                                    log.warning(f"  Re-announcement failed for '{_name2}'.")
                    last_announcement = _time.time()
                except Exception as _re:
                    log.warning(f"Re-announcement error: {_re}")

            log.info("Fetching Google FMDN device list...")
            result_hex  = request_device_list()
            device_list = parse_device_list_protobuf(result_hex)
            canonic_ids = get_canonic_ids(device_list)

            if not canonic_ids:
                log.warning("No devices found in your Google account.")
                log.warning("Steps to fix:")
                log.warning("  1. Go to android.com/find — check if any trackers appear")
                log.warning("  2. If none: run  python3 scripts/google_provision.py <key-name>")
                log.warning("  3. Then check android.com/find again — device should appear")
                log.warning("  4. Then bleeper will detect it on next poll cycle")
            else:
                log.info(f"Found {len(canonic_ids)} device(s).")
                for device_name, canonic_id in canonic_ids:
                    log.info(f"  Requesting location for '{device_name}'...")
                    locs = get_locations_for_device(canonic_id, device_name)

                    for loc in locs:
                        ts = loc["timestamp_iso"]
                        pair = (device_name, ts)
                        if pair in seen_pairs:
                            log.info(f"  '{device_name}': {loc['latitude']:.6f},{loc['longitude']:.6f} [already uploaded]")
                            continue
                        newly_added.append(pair)
                        records.append({
                            "device_name":    device_name,
                            "latitude":       loc["latitude"],
                            "longitude":      loc["longitude"],
                            "confidence":     loc["confidence"],
                            "timestamp_iso":  ts,
                            "timestamp_unix": loc["timestamp_unix"],
                            "poll_time":      poll_time,
                            "source":         "google_fmdn",
                        })
                        log.info(f"  '{device_name}': {loc['latitude']:.6f},{loc['longitude']:.6f} @ {ts} [NEW]")

            if records:
                if post_to_aws(records):
                    seen_pairs.update(newly_added)  # commit to dedup only after success
                    _save_seen(seen_pairs)
                else:
                    log.warning(f"Upload failed — {len(newly_added)} report(s) will retry next cycle.")
            else:
                log.info("No new Google reports.")

        except KeyboardInterrupt:
            log.info("Google poller stopped.")
            break
        except Exception as e:
            err = str(e)
            if any(k in err.lower() for k in ("401", "token", "auth", "unauthorized")):
                log.error(f"Google session expired: {e}")
                log.error("Re-authenticate: Pollers → [2] Authenticate Google")
                return
            log.error(f"Poll cycle error: {e}")

        time.sleep(POLL_INTERVAL)


if __name__ == "__main__":
    run_google_poller()