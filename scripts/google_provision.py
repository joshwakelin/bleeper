#!/usr/bin/env python3
"""
scripts/google_provision.py
Registers a new Google FMDN tracker device and saves the EIK to keys.json.

Called automatically during key generation when Google network is enabled.
Usage:
    python3 scripts/google_provision.py <key_name> [--keys-file poller/keys.json]

Writes google_eik_hex to the key entry in keys.json.
"""
import json, os, sys, secrets, argparse
from pathlib import Path

GOOGLE_TOOLS_DIR = Path.home() / ".bleeper" / "GoogleFindMyTools"

GREEN = "\033[0;32m"; RED = "\033[0;31m"; YELLOW = "\033[1;33m"
BLUE  = "\033[0;34m"; BOLD  = "\033[1m";  RESET  = "\033[0m"

def ok(m):   print(f"  {GREEN}ok{RESET}    {m}")
def err(m):  print(f"  {RED}error{RESET}  {m}"); sys.exit(1)
def note(m): print(f"  {BLUE}--{RESET}     {m}")
def warn(m): print(f"  {YELLOW}warn{RESET}   {m}")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("key_name")
    p.add_argument("--keys-file", default="poller/keys.json")
    p.add_argument("--device-label", default=None)
    p.add_argument("--reannounce", action="store_true",
                   help="Re-upload EIDs to Google without creating a new registration")
    args = p.parse_args()

    keys_file  = Path(args.keys_file)
    key_name   = args.key_name
    dev_label  = args.device_label or key_name

    if not GOOGLE_TOOLS_DIR.exists():
        err(f"GoogleFindMyTools not found at {GOOGLE_TOOLS_DIR}\nRun: bash scripts/setup.sh")

    # Add to path and chdir
    tools_str = str(GOOGLE_TOOLS_DIR)
    if tools_str not in sys.path:
        sys.path.insert(0, tools_str)
    os.chdir(GOOGLE_TOOLS_DIR)

    # Check auth
    secrets_file = GOOGLE_TOOLS_DIR / "Auth" / "secrets.json"
    if not secrets_file.exists():
        err("Not authenticated with Google. Authenticate first: Pollers → [2] Authenticate Google")
    try:
        d = json.loads(secrets_file.read_text())
        if not d.get("aas_token"):
            err("Google session incomplete. Re-authenticate via menu.")
    except Exception as e:
        err(f"Could not read secrets.json: {e}")

    # Reannounce mode: re-upload EID table using EXISTING eik to extend the 4-day window
    reannounce_mode = args.reannounce
    existing_eik = None
    if reannounce_mode:
        note(f"Re-announcing '{key_name}' to Google (extending 4-day EID window)...")
        keys_file = Path(args.keys_file)
        keys = json.loads(keys_file.read_text()) if keys_file.exists() else []
        if not isinstance(keys, list): keys = [keys]
        existing_eik = next((k.get("google_eik_hex") for k in keys if k.get("name") == key_name), None)
        if not existing_eik:
            err(f"No google_eik_hex found for '{key_name}' — run without --reannounce to provision first.")
        note(f"Using existing EIK to refresh EID table.")
    else:
        note(f"Provisioning '{key_name}' on Google FMDN...")
        note("This registers the device with Google and generates an EIK.")

    # ── Verify E2EE vault by actually fetching the owner key ─────────────────────
    # (checking cached "shared_key" is unreliable — it's only set after a location
    #  decrypt, not after vault init. The real test is whether get_owner_key works.)
    note("Verifying Google E2EE vault (fetching owner key)...")
    try:
        from SpotApi.GetEidInfoForE2eeDevices.get_owner_key import get_owner_key
        _test_owner_key = get_owner_key()
        if _test_owner_key is None:
            raise ValueError("owner key is None")
        ok("Google E2EE vault verified.")
    except Exception as _vault_e:
        print()
        print(f"  {RED}error{RESET}  Google E2EE vault not accessible.")
        print()
        print(f"  {BOLD}Your Google account's E2EE key vault could not be unlocked.{RESET}")
        print(f"  This is required before custom trackers can be registered.")
        print()
        print(f"  {BOLD}Fix option 1 — Android phone (fastest):{RESET}")
        print(f"  {BLUE}--{RESET}     Sign into your Google account on any Android phone")
        print(f"  {BLUE}--{RESET}     Set a screen lock (PIN/pattern/password)")
        print(f"  {BLUE}--{RESET}     Settings → Google → Find My Device → enable 'all areas'")
        print(f"  {BLUE}--{RESET}     Then re-run provisioning")
        print()
        print(f"  {BOLD}Fix option 2 — Android Studio emulator:{RESET}")
        print(f"  {BLUE}--{RESET}     Create a Pixel emulator with Google Play")
        print(f"  {BLUE}--{RESET}     Set a PIN, sign into Google, enable Find My Device")
        print(f"  {BLUE}--{RESET}     Then re-run provisioning")
        print()
        print(f"  {DIM}If you recently set this up, delete the session and re-auth:{RESET}")
        print(f"  {DIM}rm ~/.bleeper/GoogleFindMyTools/Auth/secrets.json{RESET}")
        print(f"  {DIM}From menu: Pollers → Authenticate Google{RESET}")
        print()
        sys.exit(1)

    try:
        import time as _time
        from FMDNCrypto.key_derivation import FMDNOwnerOperations
        from FMDNCrypto.eid_generator import ROTATION_PERIOD, generate_eid
        from KeyBackup.cloud_key_decryptor import encrypt_aes_gcm
        from ProtoDecoders.DeviceUpdate_pb2 import (
            DeviceComponentInformation, SpotDeviceType,
            RegisterBleDeviceRequest, PublicKeyIdList
        )
        from SpotApi.CreateBleDevice.config import (
            mcu_fast_pair_model_id, max_truncated_eid_seconds_server
        )
        from SpotApi.CreateBleDevice.util import flip_bits
        from SpotApi.GetEidInfoForE2eeDevices.get_owner_key import get_owner_key
        from SpotApi.spot_request import spot_request

        owner_key = get_owner_key()
        if reannounce_mode and existing_eik:
            eik = bytes.fromhex(existing_eik)  # reuse existing key
        else:
            eik = secrets.token_bytes(32)      # new key for fresh registration
        eid       = generate_eid(eik, 0)
        pair_date = int(_time.time())

        reg = RegisterBleDeviceRequest()
        reg.fastPairModelId = mcu_fast_pair_model_id

        reg.description.userDefinedName    = dev_label
        reg.description.deviceType         = SpotDeviceType.DEVICE_TYPE_BEACON
        comp = DeviceComponentInformation()
        comp.imageUrl = "https://adafruit.com/product/4062"
        reg.description.deviceComponentsInformation.append(comp)

        reg.capabilities.isAdvertising       = True
        reg.capabilities.trackableComponents = 1
        reg.capabilities.capableComponents   = 1

        reg.e2eePublicKeyRegistration.rotationExponent = 10
        reg.e2eePublicKeyRegistration.pairingDate      = pair_date
        reg.e2eePublicKeyRegistration.encryptedUserSecrets.encryptedIdentityKey = \
            flip_bits(encrypt_aes_gcm(owner_key, eik), True)
        reg.e2eePublicKeyRegistration.encryptedUserSecrets.encryptedAccountKey = \
            secrets.token_bytes(44)
        reg.e2eePublicKeyRegistration.encryptedUserSecrets.encryptedSha256AccountKeyPublicAddress = \
            secrets.token_bytes(60)
        reg.e2eePublicKeyRegistration.encryptedUserSecrets.ownerKeyVersion    = 1
        reg.e2eePublicKeyRegistration.encryptedUserSecrets.creationDate.seconds = pair_date

        # Pre-compute EID rotations for Google
        time_counter = pair_date
        truncated_eid = eid[:10]
        for _ in range(int(max_truncated_eid_seconds_server / ROTATION_PERIOD)):
            pk = PublicKeyIdList.PublicKeyIdInfo()
            pk.publicKeyId.truncatedEid    = truncated_eid
            pk.timestamp.seconds           = time_counter
            reg.e2eePublicKeyRegistration.publicKeyIdList.publicKeyIdInfo.append(pk)
            time_counter += ROTATION_PERIOD

        reg.manufacturerName = "bleeper"
        reg.modelName        = "nRF52840"

        owner_ops = FMDNOwnerOperations()
        owner_ops.generate_keys(identity_key=eik)
        reg.ringKey               = owner_ops.ringing_key
        reg.recoveryKey           = owner_ops.recovery_key
        reg.unwantedTrackingKey   = owner_ops.tracking_key

        spot_request("CreateBleDevice", reg.SerializeToString())

    except Exception as e:
        err(f"Google provisioning failed: {e}")

    eid_hex = eid.hex()
    eik_hex = eik.hex()

    ok(f"Registered with Google FMDN.")
    note(f"EID: {eid_hex}")

    # Save eik_hex to keys.json
    try:
        os.chdir(Path(__file__).parent.parent)  # back to repo root
        keys = json.loads(keys_file.read_text()) if keys_file.exists() else []
        if not isinstance(keys, list): keys = [keys]
        updated = False
        for k in keys:
            if k.get("name") == key_name:
                k["google_eik_hex"] = eik_hex
                k["google_eid_hex"] = eid_hex
                k["google_pair_date"] = pair_date
                updated = True
                break
        if not updated:
            err(f"Key '{key_name}' not found in {keys_file}")
        keys_file.write_text(json.dumps(keys, indent=2))
        ok(f"EIK saved to {keys_file} under key '{key_name}'.")
    except Exception as e:
        err(f"Could not save EIK to keys.json: {e}")

    print()
    print(f"  {BOLD}Google EID (advertisement key):{RESET}")
    print(f"  {GREEN}{eid_hex}{RESET}")
    print()
    note("This EID will be embedded in firmware automatically on next flash.")


if __name__ == "__main__":
    main()