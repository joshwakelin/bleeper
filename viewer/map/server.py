#!/usr/bin/env python3
"""
viewer/map/server.py
Local HTTP server: serves Leaflet map + /api/trackers + /api/history/<device>?days=7
Auto-builds trackers.json from keys.json if missing.
"""

import json
import os
import sys
import threading
import time
import webbrowser
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from urllib.parse import urlparse, parse_qs

import boto3
import requests
import math as _math

# Try several locations for cluster.py
_here = os.path.dirname(os.path.abspath(__file__))
for _p in [
    os.path.join(_here, '..', '..', 'poller'),  # viewer/map/../../poller
    os.path.join(_here, '..', '..'),             # repo root
    os.path.join(_here, '..'),                   # viewer/
]:
    if os.path.isfile(os.path.join(_p, 'cluster.py')):
        sys.path.insert(0, os.path.abspath(_p))
        break

try:
    from cluster import cluster_points, RADIUS_M
    print(f"[bleeper] cluster.py loaded from {_p if '_p' in dir() else 'unknown'}")
except ImportError:
    RADIUS_M = 200.0
    def _hav(la1,lo1,la2,lo2):
        R=6_371_000; p1,p2=_math.radians(la1),_math.radians(la2)
        dp=_math.radians(la2-la1); dl=_math.radians(lo2-lo1)
        a=_math.sin(dp/2)**2+_math.cos(p1)*_math.cos(p2)*_math.sin(dl/2)**2
        return R*2*_math.asin(_math.sqrt(a))
    def _cen(pts): return sum(p['latitude'] for p in pts)/len(pts), sum(p['longitude'] for p in pts)/len(pts)
    def _ts(pt): return pt.get('timestamp') or pt.get('timestamp_iso') or ''
    def cluster_points(points):
        if not points: return []
        stays=[]; group=[points[0]]; alat=points[0]['latitude']; alon=points[0]['longitude']
        for pt in points[1:]:
            if _hav(alat,alon,pt['latitude'],pt['longitude'])<=RADIUS_M: group.append(pt)
            else:
                clat,clon=_cen(group)
                stays.append({'anchor_lat':clat,'anchor_lon':clon,'first_ts':_ts(group[0]),'last_ts':_ts(group[-1]),'count':len(group),'points':group})
                group=[pt]; alat=pt['latitude']; alon=pt['longitude']
        clat,clon=_cen(group)
        stays.append({'anchor_lat':clat,'anchor_lon':clon,'first_ts':_ts(group[0]),'last_ts':_ts(group[-1]),'count':len(group),'points':group})
        return stays

ROOT         = Path(__file__).parent.parent.parent
KEYS_FILE    = ROOT / "poller" / "keys.json"
TRACKER_FILE = Path(__file__).parent.parent / "trackers.json"
MAP_HTML     = Path(__file__).parent / "index.html"
PORT         = int(os.environ.get("MAP_PORT", 7474))

COLOR_MAP = {
    "red":            "#e74c3c", "bright_red":     "#ff4444",
    "green":          "#27ae60", "bright_green":   "#2ecc71",
    "yellow":         "#f39c12", "bright_yellow":  "#f1c40f",
    "blue":           "#2980b9", "bright_blue":    "#3498db",
    "magenta":        "#8e44ad", "bright_magenta": "#9b59b6",
    "cyan":           "#16a085", "bright_cyan":    "#1abc9c",
    "white":          "#ecf0f1",
}
COLORS = list(COLOR_MAP.keys())
EMOJIS = ["📍", "🔵", "🟢", "🟡", "🔴", "🟣", "⚡", "🌟", "💎"]


def load_env():
    env_file = ROOT / ".env"
    if env_file.exists():
        for line in env_file.read_text().splitlines():
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                os.environ.setdefault(k.strip(), v.strip())


def ensure_trackers_json():
    if not KEYS_FILE.exists():
        return
    try:
        keys = json.loads(KEYS_FILE.read_text())
        if not isinstance(keys, list):
            keys = [keys]
    except Exception:
        return

    existing = {}
    if TRACKER_FILE.exists():
        try:
            for t in json.loads(TRACKER_FILE.read_text()):
                existing[t["device_name"]] = t
        except Exception:
            pass

    trackers = []
    for i, k in enumerate(keys):
        name = k.get("name", f"device-{i+1}")
        trackers.append(existing.get(name, {
            "device_name": name,
            "label":       name.replace("-", " "),
            "color":       COLORS[i % len(COLORS)],
            "emoji":       EMOJIS[i % len(EMOJIS)],
        }))

    TRACKER_FILE.parent.mkdir(parents=True, exist_ok=True)
    TRACKER_FILE.write_text(json.dumps(trackers, indent=2))


def load_trackers() -> list[dict]:
    ensure_trackers_json()
    if not TRACKER_FILE.exists():
        return []
    return json.loads(TRACKER_FILE.read_text())


def get_table():
    region     = os.environ.get("AWS_REGION", "us-east-1")
    table_name = os.environ.get("DYNAMODB_TABLE", "findmy-locations")
    ddb        = boto3.resource("dynamodb", region_name=region)
    return ddb.Table(table_name)


def float_val(v) -> float:
    return float(v) if v is not None else 0.0


def reverse_geocode(lat: float, lon: float) -> str:
    try:
        resp = requests.get(
            "https://nominatim.openstreetmap.org/reverse",
            params={"lat": lat, "lon": lon, "format": "json", "zoom": 16},
            headers={"User-Agent": "bleeper/1.0"},
            timeout=5,
        )
        resp.raise_for_status()
        parts = [p.strip() for p in resp.json().get("display_name", "").split(",")]
        return ", ".join(parts[:3])
    except Exception:
        return ""


def fetch_tracker_data(table, trackers: list[dict]) -> list[dict]:
    results = []
    for t in trackers:
        device_name = t["device_name"]
        try:
            resp  = table.query(
                KeyConditionExpression=boto3.dynamodb.conditions.Key("device_name").eq(device_name),
                ScanIndexForward=False,
                Limit=1,
            )
            items = resp.get("Items", [])
            if not items:
                # Show tracker on map even with no DynamoDB data yet
                results.append({
                    "device_name": device_name,
                    "label":       t.get("label", device_name),
                    "color":       COLOR_MAP.get(t.get("color", "cyan"), "#1abc9c"),
                    "emoji":       t.get("emoji", "📍"),
                    "latitude":    None,
                    "longitude":   None,
                    "confidence":  0,
                    "timestamp":   None,
                    "poll_time":   None,
                    "address":     "No data yet",
                    "maps_url":    "",
                    "no_data":     True,
                })
                continue
            r   = items[0]
            lat = float_val(r.get("latitude"))
            lon = float_val(r.get("longitude"))
            results.append({
                "device_name": device_name,
                "label":       t.get("label", device_name),
                "color":       COLOR_MAP.get(t.get("color", "cyan"), "#1abc9c"),
                "emoji":       t.get("emoji", "📍"),
                "latitude":    lat,
                "longitude":   lon,
                "confidence":  int(r.get("confidence", 0)),
                "timestamp":   r.get("timestamp_iso", ""),
                "poll_time":   r.get("poll_time", ""),
                "source":      r.get("source", ""),
                "address":     reverse_geocode(lat, lon),
                "maps_url":    f"https://maps.google.com/?q={lat},{lon}",
            })
        except Exception as e:
            print(f"[warn] Could not fetch {device_name}: {e}")
    return results


def fetch_history_data(table, trackers_by_name: dict, device_name: str, days: float) -> list[dict]:
    """Fetch history points for a device within the last `days` days."""
    import time as _time
    cutoff_unix = _time.time() - (days * 86400)
    # sort_key is stored as "timestamp_unix" string e.g. "1719000000.000"
    cutoff_sort = f"{cutoff_unix:.3f}"
    print(f"[bleeper] history: device={device_name} days={days} cutoff_sort={cutoff_sort}")

    t = trackers_by_name.get(device_name, {"color": "cyan", "emoji": "📍", "label": device_name})

    try:
        resp = table.query(
            KeyConditionExpression=(
                boto3.dynamodb.conditions.Key("device_name").eq(device_name) &
                boto3.dynamodb.conditions.Key("sort_key").gte(cutoff_sort)
            ),
            ScanIndexForward=True,  # oldest first so polyline draws correctly
        )
        items = resp.get("Items", [])
        print(f"[bleeper] history: got {len(items)} items from DynamoDB")

        # DynamoDB paginates at 1MB — keep fetching
        while "LastEvaluatedKey" in resp:
            resp = table.query(
                KeyConditionExpression=(
                    boto3.dynamodb.conditions.Key("device_name").eq(device_name) &
                    boto3.dynamodb.conditions.Key("sort_key").gte(cutoff_sort)
                ),
                ScanIndexForward=True,
                ExclusiveStartKey=resp["LastEvaluatedKey"],
            )
            items.extend(resp.get("Items", []))

        points = []
        for r in items:
            lat = float_val(r.get("latitude"))
            lon = float_val(r.get("longitude"))
            if lat == 0.0 and lon == 0.0:
                continue
            points.append({
                "latitude":   lat,
                "longitude":  lon,
                "timestamp":  r.get("timestamp_iso", ""),
                "confidence": int(r.get("confidence", 0)),
                "source":     r.get("source", ""),
            })

        stays = cluster_points(points)
        # Safety: if clustering returned nothing, treat each point as its own stay
        if not stays and points:
            stays = [{'anchor_lat': p['latitude'], 'anchor_lon': p['longitude'],
                      'first_ts': p.get('timestamp',''), 'last_ts': p.get('timestamp',''),
                      'count': 1, 'points': [p]} for p in points]

        return {
            "device_name": device_name,
            "label":       t.get("label", device_name),
            "color":       COLOR_MAP.get(t.get("color", "cyan"), "#1abc9c"),
            "emoji":       t.get("emoji", "📍"),
            "points":      points,
            "count":       len(points),
            "stays":       stays,
            "stay_count":  len(stays),
            "cluster_radius_m": RADIUS_M,
        }
    except Exception as e:
        print(f"[warn] History fetch failed for {device_name}: {e}")
        return {"device_name": device_name, "points": [], "count": 0, "error": str(e)}


# ── Live data cache ─────────────────────────────────────────────────────────────
_cache_lock = threading.Lock()
_cache: dict = {"data": [], "updated_at": 0}


def cache_worker(table, trackers):
    while True:
        try:
            data = fetch_tracker_data(table, trackers)
            with _cache_lock:
                _cache["data"]       = data
                _cache["updated_at"] = time.time()
            print(f"[bleeper] refreshed {len(data)} tracker(s)")
        except Exception as e:
            print(f"[bleeper] cache error: {e}")
        time.sleep(30)


# ── HTTP handler ────────────────────────────────────────────────────────────────
def read_battery_status() -> dict:
    """Read battery status written by the serial monitor."""
    battery_file = ROOT / "logs" / "battery.json"
    if not battery_file.exists():
        return {}
    try:
        return json.loads(battery_file.read_text())
    except Exception:
        return {}


class Handler(BaseHTTPRequestHandler):

    def log_message(self, fmt, *args):
        pass

    def do_GET(self):
        parsed = urlparse(self.path)
        path   = parsed.path

        if path == "/api/trackers":
            self._serve_trackers()
        elif path == "/api/debug":
            self._serve_debug()
        elif path.startswith("/api/history/"):
            from urllib.parse import unquote
            device_name = unquote(path[len("/api/history/"):])
            qs   = parse_qs(parsed.query)
            days_str = qs.get("days", ["7"])[0]
            try:
                days = float(days_str)
            except ValueError:
                days = 7.0
            # "all" → 10 years
            if days_str == "all":
                days = 3650.0
            self._serve_history(device_name, days)
        elif path in ("/", "/index.html"):
            self._serve_html()
        else:
            self.send_error(404)

    def _serve_debug(self):
        """Returns diagnostic info — open /api/debug in browser to diagnose."""
        import traceback
        info = {}
        try:
            info["keys_file"]     = str(KEYS_FILE)
            info["keys_exists"]   = KEYS_FILE.exists()
            info["tracker_file"]  = str(TRACKER_FILE)
            info["tracker_exists"]= TRACKER_FILE.exists()
            info["root"]          = str(ROOT)
            info["map_html"]      = str(MAP_HTML)
            info["map_html_exists"] = MAP_HTML.exists()

            if KEYS_FILE.exists():
                keys = json.loads(KEYS_FILE.read_text())
                if not isinstance(keys, list): keys = [keys]
                info["key_names"] = [k.get("name") for k in keys]

            if TRACKER_FILE.exists():
                trackers = json.loads(TRACKER_FILE.read_text())
                info["tracker_names"] = [t.get("device_name") for t in trackers]

            info["aws_region"]      = os.environ.get("AWS_REGION", "not set")
            info["dynamodb_table"]  = os.environ.get("DYNAMODB_TABLE", "not set")
            info["aws_endpoint"]    = os.environ.get("AWS_ENDPOINT", "not set")[:40]

            with _cache_lock:
                info["cached_trackers"] = len(_cache["data"])
                info["cached_at"]       = _cache["updated_at"]
                info["tracker_data"]    = _cache["data"]

            # Try a raw DynamoDB scan to see what device_names exist
            if _table:
                try:
                    resp = _table.scan(
                        ProjectionExpression="device_name",
                        Limit=20,
                    )
                    info["dynamodb_device_names"] = list(set(
                        r.get("device_name","") for r in resp.get("Items", [])
                    ))
                except Exception as e:
                    info["dynamodb_scan_error"] = str(e)

        except Exception as e:
            info["error"] = str(e)
            info["traceback"] = traceback.format_exc()

        self._send_json(json.dumps(info, indent=2, default=str))

    def _send_json(self, payload: str):
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        self.wfile.write(payload.encode())

    def _serve_trackers(self):
        with _cache_lock:
            payload = json.dumps({"trackers": _cache["data"], "updated_at": _cache["updated_at"]})
        self._send_json(payload)

    def _serve_history(self, device_name: str, days: float):
        # Build trackers_by_name from cache
        with _cache_lock:
            trackers_by_name = {t["device_name"]: t for t in _cache["data"]}
        result = fetch_history_data(_table, trackers_by_name, device_name, days)
        self._send_json(json.dumps(result))

    def _serve_html(self):
        html = MAP_HTML.read_bytes()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.end_headers()
        self.wfile.write(html)


# Module-level table reference so handler can access it
_table = None


def main():
    global _table
    load_env()
    trackers = load_trackers()

    if not trackers:
        print("[bleeper] No devices found. Add a device from the main menu first.")
        sys.exit(1)

    try:
        _table = get_table()
    except Exception as e:
        print(f"[bleeper] Could not connect to DynamoDB: {e}")
        sys.exit(1)

    print("[bleeper] Fetching initial tracker data...")
    data = fetch_tracker_data(_table, trackers)
    with _cache_lock:
        _cache["data"]       = data
        _cache["updated_at"] = time.time()
    print(f"[bleeper] Loaded {len(data)} tracker(s)")

    t = threading.Thread(target=cache_worker, args=(_table, trackers), daemon=True)
    t.start()

    server = HTTPServer(("127.0.0.1", PORT), Handler)
    url    = f"http://localhost:{PORT}"
    print(f"[bleeper] Map server at {url}  (Ctrl+C to stop)")
    threading.Timer(0.5, lambda: webbrowser.open(url)).start()

    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\n[bleeper] Stopped.")
        server.shutdown()


if __name__ == "__main__":
    import traceback, sys
    try:
        main()
    except Exception as e:
        crash_msg = traceback.format_exc()
        print(f"[bleeper] CRASH: {e}", file=sys.stderr)
        print(crash_msg, file=sys.stderr)
        # Write crash to a file since stderr may not be visible
        try:
            import os
            os.makedirs("logs", exist_ok=True)
            with open("logs/map_crash.log", "w") as f:
                f.write(crash_msg)
            print("[bleeper] Crash log written to logs/map_crash.log", file=sys.stderr)
        except Exception:
            pass
        sys.exit(1)