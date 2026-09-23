"""
poller/cluster.py
Clusters chronologically-ordered location points into "stays".

Rules:
  - Points within RADIUS_M metres of the group anchor are added to the group.
  - No time-gap limit — same spot across many hours stays one group.
  - Breaking the radius starts a fresh group; earlier groups never re-merge.
"""

from __future__ import annotations
import math
from typing import TypedDict


RADIUS_M = 150.0   # metres


class Stay(TypedDict):
    anchor_lat:  float
    anchor_lon:  float
    first_ts:    str
    last_ts:     str
    count:       int
    points:      list[dict]


def haversine_m(lat1: float, lon1: float, lat2: float, lon2: float) -> float:
    R = 6_371_000
    phi1, phi2 = math.radians(lat1), math.radians(lat2)
    dphi = math.radians(lat2 - lat1)
    dlam = math.radians(lon2 - lon1)
    a = math.sin(dphi/2)**2 + math.cos(phi1)*math.cos(phi2)*math.sin(dlam/2)**2
    return R * 2 * math.asin(math.sqrt(a))


def centroid(points: list[dict]) -> tuple[float, float]:
    lats = [p["latitude"]  for p in points]
    lons = [p["longitude"] for p in points]
    return sum(lats)/len(lats), sum(lons)/len(lons)


def _ts(pt: dict) -> str:
    return pt.get("timestamp") or pt.get("timestamp_iso") or ""


def cluster_points(points: list[dict]) -> list[Stay]:
    if not points:
        return []

    stays: list[Stay] = []
    group      = [points[0]]
    anchor_lat = points[0]["latitude"]
    anchor_lon = points[0]["longitude"]

    for pt in points[1:]:
        dist = haversine_m(anchor_lat, anchor_lon, pt["latitude"], pt["longitude"])
        if dist <= RADIUS_M:
            group.append(pt)
        else:
            clat, clon = centroid(group)
            stays.append(_make_stay(group, clat, clon))
            group      = [pt]
            anchor_lat = pt["latitude"]
            anchor_lon = pt["longitude"]

    clat, clon = centroid(group)
    stays.append(_make_stay(group, clat, clon))
    return stays


def _make_stay(group: list[dict], clat: float, clon: float) -> Stay:
    return Stay(
        anchor_lat = clat,
        anchor_lon = clon,
        first_ts   = _ts(group[0]),
        last_ts    = _ts(group[-1]),
        count      = len(group),
        points     = group,
    )
