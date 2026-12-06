#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""High-speed seekbar sprite-sheet thumbnail extractor for Bilibili & YouTube (.pack BGRA + .idx)."""

import http.cookiejar
import json
import math
import os
import re
import struct
import subprocess
import sys
import time
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor, as_completed
from io import BytesIO

try:
    from PIL import Image, ImageStat
except ImportError:
    Image = None
    ImageStat = None

USER_AGENT = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
    "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
)


def build_opener(cookie_file=None, referer=None):
    cj = http.cookiejar.MozillaCookieJar()
    if cookie_file and os.path.isfile(cookie_file):
        try:
            cj.load(cookie_file, ignore_discard=True, ignore_expires=True)
        except Exception:
            pass
    opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(cj))
    headers = [("User-Agent", USER_AGENT)]
    if referer:
        headers.append(("Referer", referer))
    opener.addheaders = headers
    return opener


def fetch_bytes(opener, url, timeout=8, retries=2):
    if url.startswith("//"):
        url = "https:" + url
    for attempt in range(retries + 1):
        try:
            with opener.open(urllib.request.Request(url), timeout=timeout) as resp:
                return resp.read()
        except Exception:
            if attempt < retries:
                time.sleep(0.2 * (attempt + 1))
            else:
                raise


def fetch_json(opener, url, timeout=8):
    return json.loads(fetch_bytes(opener, url, timeout=timeout).decode("utf-8", errors="replace"))


def load_cached_ytdl_json(path):
    if not path or not os.path.isfile(path):
        return None
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            data = json.load(f)
        try:
            os.remove(path)
        except Exception:
            pass
        return data
    except Exception:
        return None


def download_sheets(opener, urls):
    sheets = {}
    with ThreadPoolExecutor(max_workers=min(8, len(urls))) as ex:
        futs = {ex.submit(fetch_bytes, opener, u, 8, 2): idx for idx, u in enumerate(urls)}
        for fut in as_completed(futs):
            try:
                sheets[futs[fut]] = Image.open(BytesIO(fut.result())).convert("RGB")
            except Exception:
                pass
    return sheets


def compute_out_size(cell_w, cell_h):
    if cell_w >= 160 and cell_h >= 90:
        return 160, int(round(160.0 * cell_h / cell_w))
    return cell_w, cell_h


def is_blank_tile(cell):
    if not cell:
        return True
    try:
        extrema = cell.getextrema()
        if not extrema or max(e[1] for e in extrema) < 10:
            return True
        if ImageStat:
            mean = ImageStat.Stat(cell).mean
            if sum(mean) / len(mean) < 1.0:
                return True
    except Exception:
        pass
    return False


def cell_to_bgra(cell, out_w, out_h):
    if cell.mode != "RGB":
        cell = cell.convert("RGB")
    cw, ch = cell.size
    if cw <= 0 or ch <= 0:
        return b"\x00" * (out_w * out_h * 4)
    if (cw, ch) != (out_w, out_h):
        cell = cell.resize((out_w, out_h), getattr(Image, "Resampling", Image).BILINEAR)
    r, g, b = cell.split()
    a = Image.new("L", (out_w, out_h), 255)
    return Image.merge("RGBA", (b, g, r, a)).tobytes()


def write_pack(out_prefix, times, frames, out_w, out_h):
    if not times or not frames or len(times) != len(frames) or out_w <= 0 or out_h <= 0:
        return False
    tmp_pack, tmp_idx = out_prefix + ".pack.tmp", out_prefix + ".idx.tmp"
    final_pack, final_idx = out_prefix + ".pack", out_prefix + ".idx"
    with open(tmp_pack, "wb") as fp:
        for fr in frames:
            fp.write(fr)
    with open(tmp_idx, "w", encoding="utf-8") as fi:
        fi.write(f"{out_w} {out_h}\n")
        for t in times:
            fi.write(f"{t:.3f}\n")
    for dst in (final_pack, final_idx):
        try:
            if os.path.exists(dst):
                os.remove(dst)
        except Exception:
            pass
    os.replace(tmp_pack, final_pack)
    os.replace(tmp_idx, final_idx)
    return True


def slice_and_write_pack(sheets, cols, rows, cell_w, cell_h, total_count, time_at, video_dur, out_prefix):
    if not sheets or cell_w <= 0 or cell_h <= 0 or cols <= 0 or rows <= 0:
        return False
    out_w, out_h = compute_out_size(cell_w, cell_h)
    per_sheet = cols * rows
    times, frames, blanks = [], [], []
    last_valid = None

    for i in range(total_count):
        s_idx = i // per_sheet
        t_val = time_at(i)
        if s_idx not in sheets:
            if last_valid is not None:
                times.append(t_val)
                frames.append(last_valid)
                blanks.append(True)
            continue

        sheet_img = sheets[s_idx]
        in_sheet = i % per_sheet
        x0 = (in_sheet % cols) * cell_w
        y0 = (in_sheet // cols) * cell_h
        if x0 + cell_w > sheet_img.width or y0 + cell_h > sheet_img.height:
            if last_valid is not None:
                times.append(t_val)
                frames.append(last_valid)
                blanks.append(False)
            continue

        cell = sheet_img.crop((x0, y0, x0 + cell_w, y0 + cell_h))
        blank = is_blank_tile(cell)
        bgra = cell_to_bgra(cell, out_w, out_h)
        last_valid = bgra
        times.append(t_val)
        frames.append(bgra)
        blanks.append(blank)

    while frames and blanks and blanks[-1]:
        frames.pop()
        times.pop()
        blanks.pop()

    if not frames:
        return False
    if video_dur > 15.0 and (times[-1] / video_dur) < 0.70 and (video_dur - times[-1]) > 20.0:
        return False
    return write_pack(out_prefix, times, frames, out_w, out_h)


# --- 1. Bilibili Videoshot Extractor ---
def extract_bilibili(url, out_prefix, cookie_file=None, cached_info=None, duration=0.0):
    opener = build_opener(cookie_file, referer="https://www.bilibili.com/")
    video_dur = float(duration or 0.0)
    if isinstance(cached_info, dict):
        if video_dur <= 0:
            video_dur = float(cached_info.get("duration") or 0.0)
        if "bilibili.com" in str(cached_info.get("webpage_url") or ""):
            url = str(cached_info["webpage_url"])

    if "b23.tv/" in url:
        try:
            with opener.open(urllib.request.Request(url, method="HEAD"), timeout=6) as resp:
                url = resp.geturl()
        except Exception:
            pass

    bvid = (re.search(r"(BV[0-9A-Za-z]{10})", url) or [None, None])[1]
    aid = (re.search(r"av(\d+)", url, re.I) or [None, None])[1]
    ep_id = (re.search(r"ep(\d+)", url, re.I) or [None, None])[1]
    page_num = int((re.search(r"[?&]p=(\d+)", url) or [None, 1])[1])
    cid = cached_info.get("cid") if isinstance(cached_info, dict) else None
    if not bvid and isinstance(cached_info, dict):
        m = re.match(r"^(BV[0-9A-Za-z]{10})", str(cached_info.get("id") or ""))
        if m:
            bvid = m.group(1)

    if not cid or (not bvid and not aid):
        try:
            if bvid or aid:
                q = f"bvid={bvid}" if bvid else f"aid={aid}"
                vdata = (fetch_json(opener, f"https://api.bilibili.com/x/web-interface/view?{q}") or {}).get("data")
                if vdata:
                    if video_dur <= 0:
                        video_dur = float(vdata.get("duration") or 0.0)
                    bvid, aid, cid = vdata.get("bvid") or bvid, vdata.get("aid") or aid, vdata.get("cid") or cid
                    pages = vdata.get("pages") or []
                    if 1 < page_num <= len(pages):
                        cid = pages[page_num - 1].get("cid") or cid
            elif ep_id:
                res = (fetch_json(opener, f"https://api.bilibili.com/pgc/view/web/season?ep_id={ep_id}") or {}).get("result") or {}
                for ep in res.get("episodes", []):
                    if str(ep.get("id")) == str(ep_id):
                        bvid, aid, cid = ep.get("bvid"), ep.get("aid"), ep.get("cid")
                        if video_dur <= 0:
                            ep_dur = float(ep.get("duration") or 0.0)
                            video_dur = ep_dur / 1000.0 if ep_dur > 10000.0 else ep_dur
                        break
        except Exception:
            pass

    params = ["index=1"] + [f"{k}={v}" for k, v in (("bvid", bvid), ("aid", aid), ("cid", cid)) if v]
    if len(params) == 1:
        return False

    vs = fetch_json(opener, "https://api.bilibili.com/x/player/videoshot?" + "&".join(params))
    data = vs.get("data") if vs.get("code") == 0 else None
    if not data:
        return False

    img_urls, indices = data.get("image") or [], data.get("index") or []
    if not indices and data.get("pvdata"):
        try:
            pv_bytes = fetch_bytes(opener, data["pvdata"], timeout=6)
            if pv_bytes and len(pv_bytes) >= 2:
                indices = list(struct.unpack(f">{len(pv_bytes) // 2}H", pv_bytes))
        except Exception:
            pass
    if not img_urls:
        return False

    sheets = download_sheets(opener, img_urls)
    if not sheets:
        return False

    cols, rows = int(data.get("img_x_len") or 10), int(data.get("img_y_len") or 10)
    cell_w, cell_h = int(data.get("img_x_size") or 0), int(data.get("img_y_size") or 0)
    first = next(iter(sheets.values()))
    if cell_w <= 0 or cell_h <= 0:
        cell_w = (first.width // cols) if cols > 0 else 0
        cell_h = (first.height // rows) if rows > 0 else 0
        cell_w, cell_h = cell_w or 160, cell_h or 90

    total = min(len(indices) if indices else len(img_urls) * cols * rows, len(img_urls) * cols * rows)
    time_at = lambda i: float(indices[i]) if i < len(indices) else float(i * 2)
    return slice_and_write_pack(sheets, cols, rows, cell_w, cell_h, total, time_at, video_dur, out_prefix)


# --- 2. YouTube Storyboard Extractor ---
def select_best_level(candidates):
    if not candidates:
        return None
    for lo, hi in ((120, 240), (70, 119)):
        matches = [c for c in candidates if lo <= c["cell_w"] <= hi and c["num_sheets"] <= 35]
        if matches:
            return matches[-1]
    candidates.sort(key=lambda c: (abs(c["num_sheets"] - 20), -c["cell_w"]))
    return candidates[0]


def parse_youtube_storyboard_spec(spec_str, duration=0.0):
    if not spec_str or "|" not in spec_str:
        return None
    base_url, *levels = spec_str.split("|")
    candidates = []
    for idx, lvl in enumerate(levels):
        p = lvl.split("#")
        if len(p) < 8:
            continue
        cw, ch, count, cols, rows, interval_ms = (int(p[k]) for k in range(6))
        if cols * rows <= 0 or count <= 0:
            continue
        candidates.append({
            "level_idx": idx, "cell_w": cw, "cell_h": ch, "total_count": count,
            "cols": cols, "rows": rows, "interval_ms": interval_ms,
            "name_pat": p[6], "sigh": p[7], "num_sheets": int(math.ceil(count / float(cols * rows))),
        })
    best = select_best_level(candidates)
    if not best:
        return None

    interval = (best["interval_ms"] / 1000.0) if best["interval_ms"] > 0 else ((duration / float(best["total_count"])) if duration > 0 else 2.0)
    total = min(best["total_count"], int(math.ceil(duration / interval))) if (duration > 0 and interval > 0) else best["total_count"]
    sigh_q = urllib.parse.quote(best["sigh"])
    urls = []
    for m in range(best["num_sheets"]):
        u = base_url.replace("$L", str(best["level_idx"])).replace("$N", best["name_pat"].replace("$M", str(m)))
        urls.append(f"{u}{'&' if '?' in u else '?'}sigh={sigh_q}")
    return {"cell_w": best["cell_w"], "cell_h": best["cell_h"], "total_count": total,
            "cols": best["cols"], "rows": best["rows"], "interval_sec": interval, "urls": urls}


def parse_ytdl_storyboard_info(info):
    if not isinstance(info, dict):
        return None
    candidates = []
    for f in info.get("formats") or []:
        frags = f.get("fragments")
        is_sb = frags and (
            (f.get("vcodec") == "none" and f.get("acodec") == "none" and f.get("columns") and f.get("rows"))
            or str(f.get("format_id", "")).startswith("sb")
            or f.get("format_note") == "storyboard"
        )
        if not is_sb:
            continue
        urls = [fr["url"] for fr in frags if fr.get("url")]
        if urls:
            candidates.append({
                "cell_w": int(f.get("width") or 0), "cell_h": int(f.get("height") or 0),
                "cols": int(f.get("columns") or 5), "rows": int(f.get("rows") or 5),
                "frags": frags, "urls": urls, "num_sheets": len(urls),
            })
    best = select_best_level(candidates)
    if not best:
        return None

    per_sheet = best["cols"] * best["rows"]
    dur = float(info.get("duration") or 0)
    frag_dur = float(best["frags"][0].get("duration") or 0) if best["frags"] else 0.0
    interval = (frag_dur / per_sheet) if frag_dur > 0 else ((dur / (len(best["urls"]) * per_sheet)) if dur > 0 else 2.0)
    total = int(math.ceil(dur / interval)) if (dur > 0 and interval > 0) else (len(best["urls"]) * per_sheet)
    return {"cell_w": best["cell_w"], "cell_h": best["cell_h"], "total_count": min(len(best["urls"]) * per_sheet, max(1, total)),
            "cols": best["cols"], "rows": best["rows"], "interval_sec": interval, "urls": best["urls"]}


def extract_youtube(url, out_prefix, cookie_file=None, ytdl_bin="yt-dlp", cached_info=None, duration=0.0):
    opener = build_opener(cookie_file, referer="https://www.youtube.com/")
    video_dur = float(duration or 0.0)
    sb = None
    if isinstance(cached_info, dict):
        if video_dur <= 0:
            video_dur = float(cached_info.get("duration") or 0.0)
        sb = parse_ytdl_storyboard_info(cached_info)

    if not sb:
        try:
            html = fetch_bytes(opener, url, timeout=6, retries=1).decode("utf-8", errors="replace")
            m_spec = re.search(r'"playerStoryboardSpecRenderer"\s*:\s*\{\s*"spec"\s*:\s*"([^"]+)"', html)
            m_dur = re.search(r'"lengthSeconds"\s*:\s*"(\d+)"', html)
            dur = float(m_dur.group(1)) if m_dur else video_dur
            if dur > 0 and video_dur <= 0:
                video_dur = dur
            if m_spec:
                sb = parse_youtube_storyboard_spec(m_spec.group(1).encode("utf-8").decode("unicode_escape"), dur)
        except Exception:
            pass

    if not sb:
        try:
            cmd = [ytdl_bin, "--dump-single-json", "--no-warnings", "--no-playlist", "--skip-download"]
            if cookie_file and os.path.isfile(cookie_file):
                cmd.extend(["--cookies", cookie_file])
            cmd.append(url)
            flags = 0x08000000 if sys.platform.startswith("win") else 0
            proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=15, creationflags=flags)
            if proc.returncode == 0 and proc.stdout:
                info = json.loads(proc.stdout.decode("utf-8", errors="replace"))
                if video_dur <= 0:
                    video_dur = float(info.get("duration") or 0.0)
                sb = parse_ytdl_storyboard_info(info)
        except Exception:
            pass

    if not sb or not sb.get("urls"):
        return False

    sheets = download_sheets(opener, sb["urls"])
    if not sheets:
        return False

    cols, rows = sb["cols"], sb["rows"]
    first = sheets.get(0) or next(iter(sheets.values()))
    cell_w = (first.width // cols) if cols > 0 else 0
    cell_h = (first.height // rows) if rows > 0 else 0
    if cell_w <= 0 or cell_h <= 0:
        cell_w, cell_h = sb.get("cell_w") or 160, sb.get("cell_h") or 90

    interval = sb["interval_sec"]
    return slice_and_write_pack(sheets, cols, rows, cell_w, cell_h, sb["total_count"], lambda i: i * interval, video_dur, out_prefix)


def main():
    if Image is None or len(sys.argv) < 5:
        sys.exit(1)
    url = sys.argv[1]
    out_prefix = sys.argv[4]
    cookie_file = sys.argv[5] if len(sys.argv) > 5 and sys.argv[5] else None
    ytdl_bin = sys.argv[6] if len(sys.argv) > 6 and sys.argv[6] else "yt-dlp"
    ytdl_json_file = sys.argv[7] if len(sys.argv) > 7 and sys.argv[7] else None
    duration = float(sys.argv[8]) if len(sys.argv) > 8 and sys.argv[8] else 0.0

    cached_info = load_cached_ytdl_json(ytdl_json_file)
    lower = url.lower()
    ok = False
    if "bilibili.com" in lower or "b23.tv" in lower:
        ok = extract_bilibili(url, out_prefix, cookie_file, cached_info, duration)
    elif "youtube.com" in lower or "youtu.be" in lower:
        ok = extract_youtube(url, out_prefix, cookie_file, ytdl_bin, cached_info, duration)
    sys.exit(0 if ok else 2)


if __name__ == "__main__":
    main()
