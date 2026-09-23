#!/usr/bin/env python3
"""
viewer/view.py
Bleeper terminal dashboard.

Live tracker status at top, scrollable history below.
Each tracker is named and color-coded via trackers.json.
Addresses resolved via Nominatim (OpenStreetMap, free, no API key).

Usage:
    python3 viewer/view.py              # interactive menu
    python3 viewer/view.py --live       # jump straight to live dashboard
    python3 viewer/view.py --history    # jump straight to history
"""

import argparse
import json
import os
import sys
import time
from datetime import datetime, timezone
from decimal import Decimal
from pathlib import Path
from typing import Optional

import boto3
import requests
from rich import box
from rich.columns import Columns
from rich.console import Console
from rich.layout import Layout
from rich.live import Live
from rich.panel import Panel
from rich.prompt import Prompt, IntPrompt
from rich.table import Table
from rich.text import Text
from rich.theme import Theme

# Clustering — try several locations for cluster.py, then fall back to inline
import sys as _sys, os as _os, math as _math

_here = _os.path.dirname(_os.path.abspath(__file__))
for _p in [
    _os.path.join(_here, "..", "poller"),   # viewer/../poller
    _os.path.join(_here, "..", ".."),       # repo root
    _os.path.join(_here, ".."),             # one up
]:
    if _os.path.isfile(_os.path.join(_p, "cluster.py")):
        _sys.path.insert(0, _os.path.abspath(_p))
        break

try:
    from cluster import cluster_points, RADIUS_M
except ImportError:
    RADIUS_M = 200.0
    def _hav(la1,lo1,la2,lo2):
        R=6_371_000;p1,p2=_math.radians(la1),_math.radians(la2)
        dp=_math.radians(la2-la1);dl=_math.radians(lo2-lo1)
        a=_math.sin(dp/2)**2+_math.cos(p1)*_math.cos(p2)*_math.sin(dl/2)**2
        return R*2*_math.asin(_math.sqrt(a))
    def _cen(pts):
        return sum(p["latitude"] for p in pts)/len(pts), sum(p["longitude"] for p in pts)/len(pts)
    def _ts(pt):
        # pts dicts use "timestamp" key; raw DynamoDB records use "timestamp_iso"
        return pt.get("timestamp") or pt.get("timestamp_iso") or ""
    def cluster_points(points):
        if not points: return []
        stays = []
        group = [points[0]]
        alat  = points[0]["latitude"]
        alon  = points[0]["longitude"]
        for pt in points[1:]:
            if _hav(alat, alon, pt["latitude"], pt["longitude"]) <= RADIUS_M:
                group.append(pt)
            else:
                clat, clon = _cen(group)
                stays.append({"anchor_lat": clat, "anchor_lon": clon,
                               "first_ts": _ts(group[0]), "last_ts": _ts(group[-1]),
                               "count": len(group), "points": group})
                group = [pt]; alat = pt["latitude"]; alon = pt["longitude"]
        clat, clon = _cen(group)
        stays.append({"anchor_lat": clat, "anchor_lon": clon,
                      "first_ts": _ts(group[0]), "last_ts": _ts(group[-1]),
                      "count": len(group), "points": group})
        return stays

# ── Config ─────────────────────────────────────────────────────────────────────

ENV_FILE   = Path(__file__).parent.parent / ".env"
TRACKER_FILE = Path(__file__).parent / "trackers.json"
NOMINATIM_URL = "https://nominatim.openstreetmap.org/reverse"
GEOCODE_CACHE: dict[str, str] = {}   # (lat,lon) → address, in-memory cache
LIVE_REFRESH = 30                    # seconds between live dashboard refreshes
HISTORY_PAGE = 20                    # records per page in history view

THEME = Theme({
    "header":    "bold bright_white on navy_blue",
    "subheader": "bright_white",
    "good":      "bright_green",
    "warn":      "yellow",
    "bad":       "bright_red",
    "muted":     "color(244)",       # medium grey — visible but not dominant
    "label":     "bold bright_white",
    "key":       "bold bright_cyan", # menu key labels like [N] [Q]
    "nav":       "color(248)",       # nav bar text
})

console = Console(theme=THEME)

# ── Env loading ─────────────────────────────────────────────────────────────────

def load_env():
    if ENV_FILE.exists():
        for line in ENV_FILE.read_text().splitlines():
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                os.environ.setdefault(k.strip(), v.strip())

# ── Tracker config ──────────────────────────────────────────────────────────────

def load_trackers() -> list[dict]:
    if not TRACKER_FILE.exists():
        return []
    with open(TRACKER_FILE) as f:
        return json.load(f)

def tracker_meta(device_name: str, trackers: list[dict]) -> dict:
    for t in trackers:
        if t["device_name"] == device_name:
            return t
    return {"device_name": device_name, "label": device_name, "color": "white", "emoji": "📍"}

# ── AWS / DynamoDB ──────────────────────────────────────────────────────────────

def get_table():
    region = os.environ.get("AWS_REGION", "us-east-1")
    table_name = os.environ.get("DYNAMODB_TABLE", "findmy-locations")
    ddb = boto3.resource("dynamodb", region_name=region)
    return ddb.Table(table_name)

def fetch_latest(table, device_name: str) -> Optional[dict]:
    resp = table.query(
        KeyConditionExpression=boto3.dynamodb.conditions.Key("device_name").eq(device_name),
        ScanIndexForward=False,
        Limit=1,
    )
    items = resp.get("Items", [])
    return items[0] if items else None

def fetch_history(table, device_name: str, limit: int = 100) -> list[dict]:
    resp = table.query(
        KeyConditionExpression=boto3.dynamodb.conditions.Key("device_name").eq(device_name),
        ScanIndexForward=False,
        Limit=limit,
    )
    return resp.get("Items", [])

def fetch_all_device_names(table) -> list[str]:
    """Scan for all unique device names."""
    result = table.scan(
        ProjectionExpression="device_name",
    )
    names = {item["device_name"] for item in result.get("Items", [])}
    return sorted(names)

# ── Geocoding ───────────────────────────────────────────────────────────────────

def reverse_geocode(lat: float, lon: float) -> str:
    """Convert lat/lon to human address via Nominatim (free, no key needed)."""
    cache_key = f"{round(lat, 4)},{round(lon, 4)}"
    if cache_key in GEOCODE_CACHE:
        return GEOCODE_CACHE[cache_key]
    try:
        resp = requests.get(
            NOMINATIM_URL,
            params={"lat": lat, "lon": lon, "format": "json", "zoom": 16},
            headers={"User-Agent": "bleeper/1.0"},
            timeout=5,
        )
        resp.raise_for_status()
        data = resp.json()
        addr = data.get("display_name", "Unknown address")
        # Shorten: take first 2 parts (street + city)
        parts = [p.strip() for p in addr.split(",")]
        short = ", ".join(parts[:3])
        GEOCODE_CACHE[cache_key] = short
        return short
    except Exception:
        return "Address unavailable"

# ── Formatting helpers ──────────────────────────────────────────────────────────

def confidence_bar(conf: int) -> Text:
    bars = ["░░░", "▓░░", "▓▓░", "▓▓▓"]
    colors = ["bad", "warn", "warn", "good"]
    c = max(0, min(3, int(conf)))
    t = Text(bars[c])
    t.stylize(colors[c])
    return t

def fmt_time(iso: str) -> str:
    try:
        dt = datetime.fromisoformat(iso.replace("Z", "+00:00"))
        local = dt.astimezone()
        return local.strftime("%b %d  %H:%M:%S")
    except Exception:
        return iso

def age_str(iso: str) -> Text:
    try:
        dt = datetime.fromisoformat(iso.replace("Z", "+00:00"))
        seconds = (datetime.now(timezone.utc) - dt).total_seconds()
        if seconds < 120:
            return Text(f"{int(seconds)}s ago", style="good")
        elif seconds < 3600:
            return Text(f"{int(seconds//60)}m ago", style="warn")
        elif seconds < 86400:
            return Text(f"{int(seconds//3600)}h ago", style="bad")
        else:
            return Text(f"{int(seconds//86400)}d ago", style="bad")
    except Exception:
        return Text("unknown", style="muted")

def float_val(v) -> float:
    if isinstance(v, Decimal):
        return float(v)
    return float(v) if v is not None else 0.0

# ── Live dashboard ──────────────────────────────────────────────────────────────

# ANSI codes — mirrors menu.sh exactly, immune to terminal width
_RST  = "[0m"
_BOLD = "[1m"
_DIM  = "[2m"
_GRN  = "[0;32m"
_BLD_GRN = "[1;32m"
_YEL  = "[1;33m"
_RED  = "[0;31m"
_CYN  = "[0;36m"
_BLU  = "[0;34m"
_WHT  = "[0;37m"

def _age(iso: str) -> tuple[str, str]:
    """Returns (text, color_code)."""
    try:
        dt = datetime.fromisoformat(iso.replace("Z", "+00:00"))
        s  = (datetime.now(timezone.utc) - dt).total_seconds()
        if s < 120:   return f"{int(s)}s ago",          _BLD_GRN
        if s < 3600:  return f"{int(s//60)}m ago",      _GRN
        if s < 86400: return f"{int(s//3600)}h ago",    _YEL
        return        f"{int(s//86400)}d ago",           _RED
    except Exception:
        return "unknown", _DIM

def _conf(c: int) -> str:
    bars  = ["░░░", "▓░░", "▓▓░", "▓▓▓"]
    cols  = [_RED, _YEL, _YEL, _BLD_GRN]
    c = max(0, min(3, int(c)))
    return f"{cols[c]}{bars[c]}{_RST}"

def _dot(color_name: str) -> str:
    cmap = {
        "cyan":         "[0;36m", "bright_cyan":   "[0;96m",
        "green":        "[0;32m", "bright_green":  "[0;92m",
        "yellow":       "[1;33m", "bright_yellow": "[1;93m",
        "blue":         "[0;34m", "bright_blue":   "[0;94m",
        "magenta":      "[0;35m", "bright_magenta":"[0;95m",
        "red":          "[0;31m", "bright_red":    "[0;91m",
        "white":        "[0;37m",
    }
    col = cmap.get(color_name, "[0;36m")
    return f"{col}●{_RST}"

def _print_tracker(record: Optional[dict], meta: dict):
    color = meta.get("color", "cyan")
    label = meta.get("label", meta["device_name"])
    emoji = meta.get("emoji", "📍")
    dot   = _dot(color)

    print(f"\n  {dot}  {_BOLD}{emoji} {label}{_RST}")
    print(f"  {_DIM}{'─'*38}{_RST}")

    if record is None:
        print(f"  {_DIM}  waiting for first ping...{_RST}")
        return

    lat  = float_val(record.get("latitude"))
    lon  = float_val(record.get("longitude"))
    conf = int(record.get("confidence", 0))
    ts   = record.get("timestamp_iso", "")
    addr = reverse_geocode(lat, lon)
    age_txt, age_col = _age(ts)

    print(f"  {_DIM}  location  {_RST}{_BOLD}{lat:.6f}, {lon:.6f}{_RST}")
    print(f"  {_DIM}  address   {_RST}{addr}")
    print(f"  {_DIM}  signal    {_RST}{_conf(conf)}")
    print(f"  {_DIM}  last seen {_RST}{age_col}{age_txt}{_RST}")
    print(f"  {_DIM}  time      {_RST}{_DIM}{fmt_time(ts)}{_RST}")
    src = str(record.get("source", "") or "")
    if "google" in src.lower():
        src_label = f"{_GRN}Google FMDN{_RST}"
    else:
        src_label = f"{_CYN}Apple Find My{_RST}"
    print(f"  {_DIM}  network   {_RST}{src_label}")
    print(f"  {_DIM}  maps      {_RST}{_CYN}https://maps.google.com/?q={lat},{lon}{_RST}")


def live_dashboard(table, trackers: list[dict], all_devices: list[str]):
    """Plain-text live dashboard — immune to terminal width changes."""
    import sys, select, os

    all_metas = {t["device_name"]: t for t in trackers}
    for d in all_devices:
        if d not in all_metas:
            all_metas[d] = tracker_meta(d, trackers)

    metas_list  = list(all_metas.values())
    PER_PAGE    = 2
    total_pages = max(1, -(-len(metas_list) // PER_PAGE))
    page        = 0
    records: dict[str, Optional[dict]] = {}
    last_refresh = 0

    def draw():
        os.system("clear")

        # ── Header ──────────────────────────────────────────────────────────
        now = datetime.now().strftime("%H:%M:%S")
        pg_str = f"  page {page+1}/{total_pages}" if total_pages > 1 else ""
        print(f"\n  {_BOLD}🛰  bleeper{_RST}  {_DIM}·{_RST}  {_DIM}live{pg_str}  ·  {now}{_RST}\n")

        # ── Tracker cards ────────────────────────────────────────────────────
        page_metas = metas_list[page * PER_PAGE : (page+1) * PER_PAGE]
        for meta in page_metas:
            _print_tracker(records.get(meta["device_name"]), meta)

        # ── Recent history strip ─────────────────────────────────────────────
        print(f"  {_DIM}{'─'*38}{_RST}")
        print(f"  {_BOLD}Recent pings{_RST}")
        print(f"  {_DIM}{'─'*38}{_RST}")

        all_hist: list[tuple[str, dict]] = []
        for name, meta in all_metas.items():
            for r in fetch_history(table, name, limit=4):
                all_hist.append((name, meta, r))
        all_hist.sort(key=lambda x: x[2].get("sort_key", ""), reverse=True)

        for name, meta, r in all_hist[:8]:
            color = meta.get("color", "cyan")
            label = meta.get("label", name)
            dot   = _dot(color)
            lat   = float_val(r.get("latitude"))
            lon   = float_val(r.get("longitude"))
            ts    = r.get("timestamp_iso", "")
            age_txt, age_col = _age(ts)
            src = str(r.get("source", "") or "")
            src_tag = f"{_GRN}[G]{_RST}" if "google" in src.lower() else f"{_CYN}[A]{_RST}"
            print(f"  {dot}  {src_tag}  {_DIM}{fmt_time(ts)}{_RST}  {label:<14}  {lat:.5f}, {lon:.5f}  {age_col}{age_txt}{_RST}")

        # ── Nav ──────────────────────────────────────────────────────────────
        print(f"  {_DIM}{'─'*38}{_RST}")
        nav = []
        if total_pages > 1:
            nav.append(f"  {_CYN}[N]{_RST} next" if page < total_pages-1 else f"  {_DIM}[N]{_RST}")
            nav.append(f"  {_CYN}[P]{_RST} prev" if page > 0             else f"  {_DIM}[P]{_RST}")
        nav += [f"  {_CYN}[H]{_RST} history", f"  {_CYN}[R]{_RST} refresh", f"  {_CYN}[Q]{_RST} quit"]
        print("".join(nav))
        print(f"  {_DIM}> {_RST}", end="", flush=True)

    while True:
        now = time.time()
        if now - last_refresh >= LIVE_REFRESH:
            for name in all_metas:
                records[name] = fetch_latest(table, name)
            last_refresh = now
        draw()

        # Wait up to LIVE_REFRESH seconds for input, redraw on timeout
        rlist, _, _ = select.select([sys.stdin], [], [], LIVE_REFRESH)
        if rlist:
            raw = sys.stdin.readline().strip().lower()
            if raw == "q":
                break
            elif raw == "h":
                history_view(table, trackers, all_devices)
                last_refresh = 0  # force redraw on return
            elif raw == "r":
                last_refresh = 0
            elif raw in ("n", ">"):
                if page < total_pages - 1:
                    page += 1
            elif raw in ("p", "<"):
                if page > 0:
                    page -= 1

# ── History view ────────────────────────────────────────────────────────────────

def history_view(table, trackers: list[dict], all_devices: list[str]):
    """Paginated history browser — grouped and raw views with full drill-down."""
    all_metas = {t["device_name"]: t for t in trackers}
    for d in all_devices:
        if d not in all_metas:
            all_metas[d] = tracker_meta(d, trackers)

    # ── Device picker ───────────────────────────────────────────────────────────
    import os as _os2; _os2.system("clear")
    print(f"\n  {_BOLD}Select a tracker{_RST}\n")
    names = list(all_metas.keys())
    for i, name in enumerate(names, 1):
        meta  = all_metas[name]
        color = meta.get("color", "cyan")
        label = meta.get("label", name)
        emoji = meta.get("emoji", "📍")
        dot   = _dot(color)
        print(f"  {_CYN}[{i}]{_RST}  {dot}  {label}  {_DIM}({name}){_RST}")

    print()
    try:
        choice = int(input(f"  {_DIM}> {_RST}").strip() or "1")
    except ValueError:
        choice = 1
    device_name = names[max(0, min(choice - 1, len(names) - 1))]
    meta        = all_metas[device_name]
    color       = meta.get("color", "white")
    label       = meta.get("label", device_name)

    # ── Fetch + normalise ───────────────────────────────────────────────────────
    records = fetch_history(table, device_name, limit=500)
    if not records:
        console.print(f"\n[muted]No records found for {label}.[/muted]")
        input("\nPress Enter to return to menu...")
        return

    pts = []
    for r in records:
        pts.append({
            "latitude":      float_val(r.get("latitude")),
            "longitude":     float_val(r.get("longitude")),
            "timestamp":     r.get("timestamp_iso", ""),
            "timestamp_iso": r.get("timestamp_iso", ""),
            "confidence":    int(r.get("confidence", 0)),
            "_raw":          r,
        })
    pts.sort(key=lambda x: x["timestamp"])
    stays = cluster_points(pts)

    # Safety: if clustering returned nothing (shouldn't happen) treat each pt as its own stay
    if not stays and pts:
        stays = [{"anchor_lat": p["latitude"], "anchor_lon": p["longitude"],
                  "first_ts": p["timestamp"], "last_ts": p["timestamp"],
                  "count": 1, "points": [p]} for p in pts]

    view_mode = "grouped"
    page      = 0

    while True:
        console.clear()

        if view_mode == "grouped":
            _grouped_page(meta, color, label, stays, pts, page)
            console.print(
                "[muted]  [N] next   [P] prev   "
                "[D] expand location   [R] raw view   [Q] back[/muted]"
            )
            key = input("  [>] ").strip().lower()
            page_size   = HISTORY_PAGE
            page_stays  = list(reversed(stays))[page*page_size : (page+1)*page_size]
            if key == "n" and (page+1)*page_size < len(stays):
                page += 1
            elif key == "p" and page > 0:
                page -= 1
            elif key == "d":
                _grouped_expand(page_stays, meta, color)
            elif key == "r":
                view_mode = "raw"; page = 0
            elif key == "q":
                return

        else:
            _raw_page(meta, color, label, pts, page)
            console.print(
                "[muted]  [N] next   [P] prev   "
                "[D] expand ping   [G] grouped view   [Q] back[/muted]"
            )
            key = input("  [>] ").strip().lower()
            page_size  = HISTORY_PAGE
            page_pts   = list(reversed(pts))[page*page_size : (page+1)*page_size]
            if key == "n" and (page+1)*page_size < len(pts):
                page += 1
            elif key == "p" and page > 0:
                page -= 1
            elif key == "d":
                _raw_expand(page_pts, meta, color, page_offset=page*page_size)
            elif key == "g":
                view_mode = "grouped"; page = 0
            elif key == "q":
                return


# ── Grouped page ────────────────────────────────────────────────────────────────

def _grouped_page(meta, color, label, stays, pts, page):
    page_size   = HISTORY_PAGE
    items       = list(reversed(stays))
    page_items  = items[page*page_size : (page+1)*page_size]
    total_pages = max(1, -(-len(stays) // page_size))

    t = Table(
        title=(
            f"{meta.get('emoji','📍')} {label}  ·  "
            f"{len(stays)} location(s)  ·  {len(pts)} total pings  "
            f"(page {page+1}/{total_pages})"
        ),
        box=box.ROUNDED, expand=True,
        header_style=f"bold {color}", border_style=color,
    )
    t.add_column("#",          width=5,  justify="right", style="muted")
    t.add_column("Time range", width=36)
    t.add_column("~Coords",    width=26)
    t.add_column("Address",    min_width=24)
    t.add_column("Pings",      width=7,  justify="right")
    t.add_column("Confidence", width=10)
    t.add_column("Age",        width=10)

    for i, stay in enumerate(page_items, page*page_size + 1):
        clat  = stay["anchor_lat"]
        clon  = stay["anchor_lon"]
        count = stay["count"]
        ts1   = stay["first_ts"]
        ts2   = stay["last_ts"]
        addr  = reverse_geocode(clat, clon)

        # Average confidence across pings
        avg_conf = sum(p.get("confidence", 0) for p in stay["points"]) / count

        if count == 1:
            time_str = fmt_time(ts2)
            ping_txt = Text("1", style="muted")
        else:
            time_str = fmt_time(ts1) + "\n→ " + fmt_time(ts2)
            ping_txt = Text(str(count), style="bright_cyan bold")

        t.add_row(
            str(i),
            time_str,
            f"~{clat:.5f}, {clon:.5f}",
            addr,
            ping_txt,
            confidence_bar(int(avg_conf)),
            age_str(ts2),
        )

    console.print(t)
    console.print()


# ── Grouped expand: stay → ping list ────────────────────────────────────────────

def _grouped_expand(page_stays, meta, color):
    console.print(f"\n[muted]Enter location # to expand (1–{len(page_stays)}):[/muted]")
    try:
        idx  = int(input("  [>] ").strip()) - 1
        stay = page_stays[idx]
    except (ValueError, IndexError):
        return

    clat  = stay["anchor_lat"]
    clon  = stay["anchor_lon"]
    count = stay["count"]
    addr  = reverse_geocode(clat, clon)

    while True:
        console.clear()
        console.print(Panel(
            f"[{color}]~{clat:.5f}, {clon:.5f}[/{color}]\n"
            f"[muted]{addr}[/muted]\n"
            f"[bright_cyan]{count} ping{'s' if count > 1 else ''}[/bright_cyan]  ·  "
            f"[muted]{fmt_time(stay['first_ts'])} → {fmt_time(stay['last_ts'])}[/muted]",
            title=f"[{color}]Location — ping list[/{color}]",
            border_style=color,
        ))

        pings = list(enumerate(reversed(stay["points"]), 1))

        t = Table(box=box.SIMPLE_HEAD, expand=True, header_style=f"bold {color}")
        t.add_column("#",          width=5,  justify="right", style="muted")
        t.add_column("Timestamp",  width=22)
        t.add_column("Latitude",   width=13)
        t.add_column("Longitude",  width=14)
        t.add_column("Confidence", width=10)
        t.add_column("Age",        width=12)

        for i, pt in pings:
            t.add_row(
                str(i),
                fmt_time(pt.get("timestamp", pt.get("timestamp_iso", ""))),
                f"{pt['latitude']:.6f}",
                f"{pt['longitude']:.6f}",
                confidence_bar(pt.get("confidence", 0)),
                age_str(pt.get("timestamp", pt.get("timestamp_iso", ""))),
            )

        console.print(t)
        console.print()
        console.print("  [key][[D][/key] expand ping  [key][[Q][/key] back")

        key = input("  [>] ").strip().lower()
        if key == "d":
            _ping_expand([pt for _, pt in pings], meta, color)
        elif key == "q":
            return


# ── Ping full detail (from grouped drill-down) ───────────────────────────────────

def _ping_expand(page_pings, meta, color):
    console.print(f"\n[muted]Enter ping # to inspect (1–{len(page_pings)}):[/muted]")
    try:
        idx = int(input("  [>] ").strip()) - 1
        if idx < 0 or idx >= len(page_pings):
            raise IndexError
        pt  = page_pings[idx]
    except (ValueError, IndexError):
        console.print("[muted]Invalid number.[/muted]")
        input("  Press Enter to continue...")
        return
    _show_ping_detail(pt, meta, color)


# ── Raw page ────────────────────────────────────────────────────────────────────

def _raw_page(meta, color, label, pts, page):
    page_size   = HISTORY_PAGE
    items       = list(reversed(pts))
    page_items  = items[page*page_size : (page+1)*page_size]
    total_pages = max(1, -(-len(pts) // page_size))

    t = Table(
        title=(
            f"{meta.get('emoji','📍')} {label}  ·  raw pings  "
            f"(page {page+1}/{total_pages})"
        ),
        box=box.ROUNDED, expand=True,
        header_style=f"bold {color}", border_style=color,
    )
    t.add_column("#",          width=5,  justify="right", style="muted")
    t.add_column("Timestamp",  width=22)
    t.add_column("Latitude",   width=13)
    t.add_column("Longitude",  width=14)
    t.add_column("Address",    min_width=26)
    t.add_column("Confidence", width=10)
    t.add_column("Status",     width=8)
    t.add_column("Age",        width=10)

    for i, pt in enumerate(page_items, page*page_size + 1):
        r    = pt.get("_raw", {})
        addr = reverse_geocode(pt["latitude"], pt["longitude"])
        t.add_row(
            str(i),
            fmt_time(pt["timestamp"]),
            f"{pt['latitude']:.6f}",
            f"{pt['longitude']:.6f}",
            addr,
            confidence_bar(pt["confidence"]),
            str(r.get("status", "") or ""),
            age_str(pt["timestamp"]),
        )

    console.print(t)
    console.print()


# ── Raw expand: full ping detail ─────────────────────────────────────────────────

def _raw_expand(page_pts, meta, color, page_offset=0):
    n = len(page_pts)
    lo, hi = page_offset + 1, page_offset + n
    console.print(f"\n[muted]Enter ping # to inspect ({lo}–{hi}):[/muted]")
    try:
        num = int(input("  [>] ").strip())
        idx = num - page_offset - 1   # convert displayed number → list index
        if idx < 0 or idx >= n:
            raise IndexError
        pt  = page_pts[idx]
    except (ValueError, IndexError):
        console.print("[muted]Invalid number.[/muted]")
        input("  Press Enter to continue...")
        return
    _show_ping_detail(pt, meta, color)


# ── Full ping detail view (shared by both drill-downs) ───────────────────────────

def _show_ping_detail(pt, meta, color):
    r    = pt.get("_raw", pt)
    lat  = pt["latitude"]
    lon  = pt["longitude"]
    addr = reverse_geocode(lat, lon)

    console.clear()

    grid = Table.grid(padding=(0, 3))
    grid.add_column(style=f"bold {color}", width=22)
    grid.add_column()

    def row(k, v):
        if isinstance(v, Text):
            grid.add_row(k, v)
        else:
            grid.add_row(k, str(v) if v is not None else "[muted]—[/muted]")

    row("Device",          meta.get("label", r.get("device_name", "")))
    row("Address",         addr)
    row("Latitude",        f"{lat:.8f}")
    row("Longitude",       f"{lon:.8f}")
    row("Coordinates",     f"{lat:.6f}, {lon:.6f}")
    row("Confidence",      confidence_bar(int(pt.get("confidence", 0))))
    row("Status",          r.get("status"))
    row("Status code",     r.get("status_code"))
    row("Timestamp (local)",fmt_time(pt.get("timestamp", "")))
    row("Timestamp (ISO)", r.get("timestamp_iso"))
    row("Timestamp (raw)", r.get("timestamp_raw"))
    row("Timestamp (unix)",r.get("timestamp_unix"))
    row("Poll time",       r.get("poll_time"))
    row("Ingested at",     r.get("ingested_at"))
    row("Adv key (hex)",   r.get("adv_key_hex"))
    row("Payload length",  r.get("payload_length"))
    row("Decrypted length",r.get("decrypted_length"))
    row("Record ID",       r.get("record_id"))
    row("Description",     r.get("description") or None)
    raw_b64 = r.get("raw_payload_b64", "") or ""
    row("Raw payload",     (raw_b64[:48] + "…") if len(raw_b64) > 48 else (raw_b64 or None))
    row("Google Maps",     f"https://maps.google.com/?q={lat},{lon}")
    row("OpenStreetMap",   f"https://www.openstreetmap.org/?mlat={lat}&mlon={lon}")

    console.print(Panel(
        grid,
        title=f"[{color}]Ping detail — {fmt_time(pt.get('timestamp',''))}[/{color}]",
        border_style=color,
    ))
    input("\nPress Enter to go back...")


# ── Main menu ───────────────────────────────────────────────────────────────────

def main_menu(table, trackers: list[dict], all_devices: list[str]):
    while True:
        import os as _os
        _os.system("clear")
        # Header — matches menu.sh exactly
        print(f"\n  {_BOLD}╔══════════════════════════════════════════════════════╗{_RST}")
        print(f"  {_BOLD}║  🛰  bleeper  viewer                                 ║{_RST}")
        print(f"  {_BOLD}║  Apple Find My · Google FMDN → AWS tracker           ║{_RST}")
        print(f"  {_BOLD}╚══════════════════════════════════════════════════════╝{_RST}")
        print()
        print(f"  {_CYN}[1]{_RST}  Live dashboard")
        print(f"  {_CYN}[2]{_RST}  History browser")
        print(f"  {_CYN}[3]{_RST}  Live map  {_DIM}(opens in browser){_RST}")
        print(f"  {_CYN}[Q]{_RST}  Quit")
        print()
        print(f"  {_DIM}> {_RST}", end="")

        key = input("").strip().lower()
        if key in ("1", "live"):
            live_dashboard(table, trackers, all_devices)
        elif key in ("2", "history"):
            history_view(table, trackers, all_devices)
        elif key == "3":
            import subprocess, webbrowser
            print(f"\n  {_BLU}--{_RST}     Starting map server...")
            subprocess.Popen(
                ["python3", "viewer/map/server.py"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            time.sleep(1)
            webbrowser.open("http://localhost:7474")
            print(f"  {_GRN}ok{_RST}    Map opened at http://localhost:7474")
            input("\n  Press Enter to return to menu...")
        elif key in ("q", "quit"):
            print(f"\n  {_DIM}bye{_RST}\n")
            sys.exit(0)


# ── Entry point ─────────────────────────────────────────────────────────────────

def main():
    load_env()

    parser = argparse.ArgumentParser(description="Bleeper terminal viewer")
    parser.add_argument("--live",    action="store_true", help="Jump to live dashboard")
    parser.add_argument("--history", action="store_true", help="Jump to history browser")
    args = parser.parse_args()

    trackers = load_trackers()

    try:
        table = get_table()
        all_devices = fetch_all_device_names(table)
    except Exception as e:
        console.print(f"[bad]✗ Could not connect to DynamoDB: {e}[/bad]")
        console.print("[muted]Check your .env and AWS credentials.[/muted]")
        sys.exit(1)

    if not all_devices:
        console.print("[warn]⚠  No location data found in DynamoDB yet.[/warn]")
        console.print("[muted]Start the poller and wait for a location report.[/muted]\n")
        sys.exit(0)

    if args.live:
        live_dashboard(table, trackers, all_devices)
    elif args.history:
        history_view(table, trackers, all_devices)
    else:
        main_menu(table, trackers, all_devices)


if __name__ == "__main__":
    main()