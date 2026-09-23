#!/usr/bin/env python3
"""
scripts/patch_google_tools.py
Patches GoogleFindMyTools after cloning to fix issues with bleeper:
1. Adds timeout to get_location_data_for_device() so it doesn't block forever
2. Makes get_location_data_for_device() return the result instead of just printing
Run automatically by setup.sh after cloning.
"""
import sys
from pathlib import Path

TOOLS_DIR = Path.home() / ".bleeper" / "GoogleFindMyTools"


def patch_location_request():
    path = TOOLS_DIR / "NovaApi" / "ExecuteAction" / "LocateTracker" / "location_request.py"
    if not path.exists():
        print(f"  warn   {path} not found — skipping patch")
        return

    content = path.read_text()

    # Already patched
    if "BLEEPER_PATCHED" in content:
        print("  ok    location_request.py already patched.")
        return

    old_fn = '''    while result is None:
        time.sleep(0.1)

    decrypt_location_response_locations(result)'''

    new_fn = '''    # BLEEPER_PATCHED: added timeout + return value
    timeout = 30  # seconds
    waited  = 0
    while result is None and waited < timeout:
        time.sleep(0.1)
        waited += 0.1

    if result is None:
        print(f"[LocationRequest] Timed out waiting for FCM response for {name}")
        return None

    return result'''

    if old_fn in content:
        content = content.replace(old_fn, new_fn)
        path.write_text(content)
        print("  ok    Patched location_request.py (added timeout + return value).")
    else:
        print("  warn   location_request.py: could not find patch target — may already be different version.")


def main():
    if not TOOLS_DIR.exists():
        print(f"  error  GoogleFindMyTools not found at {TOOLS_DIR}")
        sys.exit(1)

    patch_location_request()


if __name__ == "__main__":
    main()
