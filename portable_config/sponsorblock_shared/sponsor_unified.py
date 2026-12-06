#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Unified SponsorBlock query helper for YouTube (sponsor.ajay.app) & Bilibili (bsbsb.top)."""

import argparse
import hashlib
import json
import re
import sys
import urllib.parse
import urllib.request

for stream in (sys.stdout, sys.stderr):
    if hasattr(stream, "reconfigure"):
        try:
            stream.reconfigure(encoding="utf-8")
        except Exception:
            pass

CATEGORY_CONFIG = {
    "sponsor": {"name": "商業贊助廣告", "color": "#00D482", "default_skip": True},
    "selfpromo": {"name": "節目宣傳/自促銷", "color": "#FEA62A", "default_skip": False},
    "interaction": {"name": "三連/求訂閱關注", "color": "#00D2F3", "default_skip": False},
    "intro": {"name": "片頭/開場動畫", "color": "#5C7CFA", "default_skip": False},
    "outro": {"name": "片尾/幕後致謝", "color": "#5C7CFA", "default_skip": False},
    "preview": {"name": "預告/前情提要", "color": "#FFDE59", "default_skip": False},
    "filler": {"name": "無效轉場/廢話", "color": "#A0A0A0", "default_skip": False},
    "music_offtopic": {"name": "非音樂片段", "color": "#FF9F43", "default_skip": False},
    "poi_highlight": {"name": "高能精彩看點", "color": "#9B51E0", "default_skip": False},
}
DEFAULT_CAT = {"name": "自訂片段", "color": "#A0A0A0", "default_skip": False}
CATEGORIES_PARAM = urllib.parse.quote(json.dumps(list(CATEGORY_CONFIG.keys())))


def fetch_segments(api_base, ua, vid, case_insensitive=False, cid=None):
    if not vid:
        return []
    prefix = hashlib.sha256(vid.encode("utf-8")).hexdigest()[:4]
    url = f"{api_base}/api/skipSegments/{prefix}?categories={CATEGORIES_PARAM}"
    req = urllib.request.Request(url, headers={"User-Agent": ua})
    cid_str = str(cid).strip() if cid else ""
    try:
        with urllib.request.urlopen(req, timeout=6) as resp:
            data = json.loads(resp.read().decode("utf-8"))
        for item in data:
            item_vid = item.get("videoID", "")
            matched = item_vid.lower() == vid.lower() if case_insensitive else item_vid == vid
            if not matched:
                continue
            out = []
            for s in item.get("segments", []):
                if cid_str:
                    seg_cid = str(s.get("cid") or "").strip()
                    if seg_cid and seg_cid != cid_str:
                        continue
                cat = s.get("category", "sponsor")
                cfg = CATEGORY_CONFIG.get(cat, DEFAULT_CAT)
                seg_range = s.get("segment", [0, 0])
                if len(seg_range) == 1:
                    seg_range = [seg_range[0], seg_range[0]]
                action = s.get("actionType", "skip")
                if seg_range[1] >= seg_range[0]:
                    out.append({
                        "uuid": s.get("UUID", ""),
                        "category": cat,
                        "name": cfg["name"],
                        "color": cfg["color"],
                        "action": action,
                        "skip": (cat == "sponsor") and (action not in ("poi", "full")),
                        "start": round(float(seg_range[0]), 3),
                        "end": round(float(seg_range[1]), 3),
                    })
            return out
    except Exception:
        pass
    return []


def main():
    p = argparse.ArgumentParser(description="Unified SponsorBlock for MPV")
    p.add_argument("--url", default="")
    p.add_argument("--yt-id", default="")
    p.add_argument("--bvid", default="")
    p.add_argument("--cid", default="")
    args = p.parse_args()

    url, yt_id, bvid, cid = args.url or "", args.yt_id or "", args.bvid or "", args.cid or ""
    if not yt_id and not bvid and url:
        m = re.search(r"([Bb][Vv][0-9A-Za-z]+)", url)
        bvid = m.group(1) if m else ""
        m = re.search(r"(?:v=|youtu\.be/|/embed/|/v/)([a-zA-Z0-9_-]{11})", url)
        yt_id = m.group(1) if m else ""
        if not cid:
            m = re.search(r"[?&]cid=(\d+)", url)
            cid = m.group(1) if m else ""

    result = {"status": "empty", "service": None, "video_id": None, "segments": []}
    if bvid:
        segs = fetch_segments("https://bsb.prts.cc", "mpv-bilibili-sponsorblock/1.0", bvid, True, cid)
        result.update(status="ok" if segs else "empty", service="bilibili", video_id=bvid, segments=segs)
        if cid:
            result["cid"] = cid
    elif yt_id:
        segs = fetch_segments("https://sponsor.ajay.app", "mpv-youtube-sponsorblock/1.0", yt_id)
        result.update(status="ok" if segs else "empty", service="youtube", video_id=yt_id, segments=segs)

    print(json.dumps(result, ensure_ascii=False))


if __name__ == "__main__":
    main()
