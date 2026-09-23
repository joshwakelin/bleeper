#!/usr/bin/env python3
"""
scripts/_apple_login.py
Interactive Apple ID authentication for findmy 0.10.x.
Saves session to poller/session.json via account.to_json().
"""
import asyncio, json, getpass, os, sys, warnings
warnings.filterwarnings("ignore", category=ResourceWarning)

from pathlib import Path

try:
    from findmy.reports import RemoteAnisetteProvider, AsyncAppleAccount, LoginState
except ImportError:
    print("  \033[31merror\033[0m  findmy not installed. Run: bash scripts/setup.sh")
    sys.exit(1)

if Path(".env").exists():
    for line in Path(".env").read_text().splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1)
            os.environ.setdefault(k.strip(), v.strip())

ANISETTE_URL = os.environ.get("ANISETTE_URL", "http://localhost:6969")
SESSION_FILE = Path("poller/session.json")

GREEN = "\033[0;32m"; RED = "\033[0;31m"; YELLOW = "\033[1;33m"
BLUE  = "\033[0;34m"; CYAN = "\033[0;36m"; RESET = "\033[0m"

def ok(m):   print(f"  {GREEN}ok{RESET}    {m}")
def err(m):  print(f"  {RED}error{RESET}  {m}")
def note(m): print(f"  {BLUE}--{RESET}     {m}")
def warn(m): print(f"  {YELLOW}warn{RESET}   {m}")


async def do_login():
    anisette = RemoteAnisetteProvider(ANISETTE_URL)

    # Restore existing session if available
    if SESSION_FILE.exists():
        try:
            account = AsyncAppleAccount.from_json(SESSION_FILE)
            ok("Existing session restored — no login needed.")
            await account.close()
            return 0
        except Exception as e:
            warn(f"Could not restore session ({e}) — logging in fresh.")
            SESSION_FILE.unlink(missing_ok=True)

    account = AsyncAppleAccount(anisette)

    # Interactive credentials
    try:
        apple_id = input(f"  {CYAN}Apple ID email:{RESET} ").strip()
        password = getpass.getpass(f"  {CYAN}Apple ID password:{RESET} ")
    except (EOFError, KeyboardInterrupt):
        print()
        err("Login cancelled.")
        await account.close()
        return 1

    note("Signing in to Apple...")
    try:
        state = await account.login(apple_id, password)
    except Exception as e:
        err(f"Login failed: {e}")
        await account.close()
        return 1

    if state == LoginState.REQUIRE_2FA:
        try:
            methods = await account.get_2fa_methods()
        except Exception as e:
            err(f"Could not get 2FA methods: {e}")
            await account.close()
            return 1

        print(f"\n  2FA required. Choose a method:")
        for i, m in enumerate(methods):
            label = getattr(m, "phone_number", None) or type(m).__name__
            print(f"  {CYAN}[{i}]{RESET}  {label}")

        try:
            choice = int(input(f"\n  Choice: "))
            m      = methods[choice]
            await m.request()
            code   = input(f"  2FA code: ").strip()
            await m.submit(code)
        except (EOFError, KeyboardInterrupt, ValueError, IndexError) as e:
            err(f"2FA input failed: {e}")
            await account.close()
            return 1
        except Exception as e:
            err(f"2FA failed: {e}")
            await account.close()
            return 1

    # Save session using to_json() — returns dict directly when no path given
    try:
        note("Exporting session...")
        SESSION_FILE.parent.mkdir(parents=True, exist_ok=True)
        # Pass path directly so to_json writes it for us
        account.to_json(SESSION_FILE)
        ok(f"Session saved to {SESSION_FILE}")
    except Exception as e:
        err(f"Could not save session: {e}")
        await account.close()
        return 1

    await account.close()
    return 0


if __name__ == "__main__":
    sys.exit(asyncio.run(do_login()))
