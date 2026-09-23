#!/usr/bin/env python3
"""
scripts/google_login.py
One-time Google authentication for bleeper's Google FMDN poller.
Runs the full GoogleFindMyTools auth chain which saves all tokens
to ~/.bleeper/GoogleFindMyTools/Auth/secrets.json automatically.
"""
import os, sys, re, subprocess
from pathlib import Path

GOOGLE_TOOLS_DIR = Path.home() / ".bleeper" / "GoogleFindMyTools"

GREEN = "\033[0;32m"; RED = "\033[0;31m"; YELLOW = "\033[1;33m"
BLUE  = "\033[0;34m"; CYAN = "\033[0;36m"; RESET = "\033[0m"

def ok(m):   print(f"  {GREEN}ok{RESET}    {m}")
def err(m):  print(f"  {RED}error{RESET}  {m}"); sys.exit(1)
def note(m): print(f"  {BLUE}--{RESET}     {m}")
def warn(m): print(f"  {YELLOW}warn{RESET}   {m}")


def patch_chrome_version():
    """Pin ChromeDriver version to match installed Chrome."""
    chrome_version = 149  # fallback
    try:
        chrome_path = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        out = subprocess.check_output([chrome_path, "--version"], stderr=subprocess.DEVNULL).decode()
        m = re.search(r"(\d+)\.\d+\.\d+\.\d+", out)
        if m:
            chrome_version = int(m.group(1))
    except Exception:
        pass

    cd_path = GOOGLE_TOOLS_DIR / "chrome_driver.py"
    if cd_path.exists():
        src = cd_path.read_text()
        patched = src.replace("version_main=None", f"version_main={chrome_version}")
        if patched != src:
            cd_path.write_text(patched)
            note(f"Pinned ChromeDriver to version {chrome_version}")


def main():
    tools_dir = str(GOOGLE_TOOLS_DIR)
    if tools_dir not in sys.path:
        sys.path.insert(0, tools_dir)

    secrets_file = GOOGLE_TOOLS_DIR / "Auth" / "secrets.json"

    # Check if already fully authenticated (has aas_token, not just oauth_token)
    if secrets_file.exists():
        try:
            import json
            d = json.loads(secrets_file.read_text())
            if d.get("aas_token"):
                ok("Google session already exists (aas_token present).")
                note(f"Delete {secrets_file} to re-authenticate.")
                return 0
            elif d.get("oauth_token"):
                note("Partial auth found (oauth_token only) — completing full auth...")
            else:
                note("secrets.json exists but is empty — re-authenticating...")
        except Exception:
            pass

    patch_chrome_version()

    try:
        from Auth.token_cache import get_cached_value, set_cached_value
    except ImportError as e:
        err(f"GoogleFindMyTools not found: {e}\nRun: bash scripts/setup.sh")

    print()
    note("Chrome will open — sign in to your Google account.")
    note("After signing in, wait for the browser to close automatically.")
    print()

    try:
        # Use get_aas_token() which runs the FULL auth chain:
        # oauth_token → aas_token (via gpsoauth) → saves both to secrets.json
        from Auth.aas_token_retrieval import get_aas_token
        token = get_aas_token()
        if token:
            ok("Google authentication complete — aas_token saved.")

            # Verify secrets.json was written
            if secrets_file.exists():
                import json
                d = json.loads(secrets_file.read_text())
                if d.get("aas_token"):
                    ok(f"Session saved to {secrets_file}")
                    return 0
                else:
                    warn("aas_token not found in secrets.json after auth.")
                    return 1
            else:
                warn("secrets.json not created — auth may have failed silently.")
                return 1
        else:
            err("Authentication failed — no token received.")

    except KeyboardInterrupt:
        print()
        warn("Authentication cancelled.")
        return 1
    except Exception as e:
        err(f"Authentication error: {e}")

if __name__ == "__main__":
    sys.exit(main() or 0)