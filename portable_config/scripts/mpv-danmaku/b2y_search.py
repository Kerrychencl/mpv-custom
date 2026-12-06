#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""b2y_search.py - YouTube to Bilibili Danmaku Search & Matcher (B2Y)."""
import argparse, difflib, hashlib, http.cookiejar, json, os, re, subprocess, sys, time
import urllib.parse, urllib.request

for stream in (sys.stdout, sys.stderr):
    try:
        if hasattr(stream, 'reconfigure'):
            stream.reconfigure(encoding='utf-8')
    except Exception:
        pass

UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36'
FALLBACK_KEYS = ("7cd084941338484aae1ad9425b84077c", "4932caff0ff746eab6f01bf08b70ac45")
MIXIN_TAB = [
    46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35,
    27, 43, 5, 49, 33, 9, 42, 19, 29, 28, 14, 39, 12, 38, 41, 13,
]

def clean_youtube_title(title):
    if not title:
        return ""
    patterns = (
        r'【(?:4K|1080P|60FPS|官方|高清|完整版|自制|搬运|中字|熟肉|生肉|首播)[^】]*】',
        r'\[(?:4K|1080P|60FPS|Official|MV|HD|CC|Sub|Audio|Video)[^\]]*\]',
        r'\((?:4K|1080P|60FPS|Official|MV|HD|Video)[^\)]*\)',
        r'\s*[|\-_／]\s*[^|\-_／]{2,25}$',
        r'#\S+',
    )
    t = title
    for pat in patterns:
        t = re.sub(pat, '', t, flags=re.I)
    return re.sub(r'\s+', ' ', t).strip()

def parse_duration_str(dur_str):
    if not dur_str:
        return 0
    try:
        parts = [int(x) for x in str(dur_str).strip().split(':')]
        if len(parts) == 2:
            return parts[0] * 60 + parts[1]
        if len(parts) == 3:
            return parts[0] * 3600 + parts[1] * 60 + parts[2]
    except Exception:
        pass
    return 0

def calc_similarity(a, b):
    a_norm = re.sub(r'[^\w\u4e00-\u9fa5]', '', a.lower())
    b_norm = re.sub(r'[^\w\u4e00-\u9fa5]', '', b.lower())
    if not a_norm or not b_norm:
        return 0.0
    if min(len(a_norm), len(b_norm)) >= 4 and (a_norm in b_norm or b_norm in a_norm):
        return 0.95
    return difflib.SequenceMatcher(None, a_norm, b_norm).ratio()

def fetch_json(opener, url, referer, timeout=10):
    req = urllib.request.Request(url, headers={'User-Agent': UA, 'Referer': referer})
    with opener.open(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode('utf-8'))

def search_bilibili(keyword, opener, cookie_file=None):
    try:
        wbi = fetch_json(opener, 'https://api.bilibili.com/x/web-interface/nav', 'https://www.bilibili.com/', 8).get('data', {}).get('wbi_img', {})
        raw_key = wbi.get('img_url', '').rsplit('/', 1)[-1].split('.')[0] + wbi.get('sub_url', '').rsplit('/', 1)[-1].split('.')[0]
    except Exception:
        raw_key = ''
    if len(raw_key) < 64:
        raw_key = FALLBACK_KEYS[0] + FALLBACK_KEYS[1]
    mixin_key = ''.join(raw_key[i] for i in MIXIN_TAB)

    params = {'keyword': keyword, 'order': 'dm', 'wts': int(time.time())}
    strip_re = re.compile(r"[!'()*]")
    query_str = '&'.join(
        f"{urllib.parse.quote(k)}={urllib.parse.quote(strip_re.sub('', str(params[k])))}"
        for k in sorted(params)
    )
    w_rid = hashlib.md5((query_str + mixin_key).encode('utf-8')).hexdigest()
    url = f"https://api.bilibili.com/x/web-interface/wbi/search/all/v2?{query_str}&w_rid={w_rid}"
    data = fetch_json(opener, url, 'https://search.bilibili.com/', 10)

    candidates = []
    for sec in data.get('data', {}).get('result', []):
        if sec.get('result_type') != 'video':
            continue
        for v in sec.get('data', []):
            dur = v.get('duration', '')
            candidates.append({
                'bvid': v.get('bvid'),
                'title': re.sub(r'<[^>]+>', '', v.get('title', '')),
                'author': v.get('author'),
                'danmaku': int(v.get('danmaku') or 0),
                'duration': dur,
                'duration_sec': parse_duration_str(dur),
            })
    return candidates

def find_best_match(candidates, target_title, target_duration=0):
    best, best_score, best_sim = None, -1.0, 0.0
    for c in candidates:
        sim = calc_similarity(target_title, c['title'])
        score = sim * 100.0
        if target_duration > 0 and c['duration_sec'] > 0:
            diff = abs(target_duration - c['duration_sec'])
            score += 35.0 if diff <= 5 else (20.0 if diff <= 15 else (10.0 if diff <= 30 else (-25.0 if diff > 120 and sim < 0.8 else 0.0)))
        dm = c['danmaku']
        score += 15.0 if dm > 500 else (8.0 if dm > 50 else (3.0 if dm > 0 else 0.0))
        c['match_score'] = round(score, 1)
        if score > best_score:
            best, best_score, best_sim = c, score, sim
    return best if (best and best_sim >= 0.35 and best_score >= 45.0) else None

def download_bilibili_danmaku(bvid, ytdlp_cmd, work_dir, cookie_file=None):
    cmd = [ytdlp_cmd, f"https://www.bilibili.com/video/{bvid}", '--skip-download', '--write-subs', '--retries', '3', '-o', os.path.join(work_dir, f"{bvid}.%(ext)s")]
    if cookie_file and os.path.exists(cookie_file):
        cmd.extend(['--cookies', cookie_file])
    subprocess.run(cmd, capture_output=True, text=True, encoding='utf-8', errors='ignore')
    bvid_low = bvid.lower()
    xmls = [f for f in os.listdir(work_dir) if f.lower().endswith('.xml')]
    for pred in (lambda f: f.lower().startswith(bvid_low), lambda f: bvid_low in f.lower()):
        for f in xmls:
            if pred(f):
                return os.path.join(work_dir, f)
    return None

def main():
    p = argparse.ArgumentParser(description="B2Y Bilibili Danmaku Searcher for MPV")
    p.add_argument('--title', default='', help="YouTube / Media Title")
    p.add_argument('--duration', type=float, default=0.0, help="Video duration in seconds")
    p.add_argument('--bvid', default='', help="Direct Bilibili BVID or URL")
    p.add_argument('--cookies', default='', help="Path to cookies.txt")
    p.add_argument('--work-dir', required=True, help="Working directory to save xml")
    p.add_argument('--ytdlp', default='yt-dlp', help="Path to yt-dlp executable")
    p.add_argument('--search-only', action='store_true', help="Only return candidates list without downloading")
    args = p.parse_args()

    cj = http.cookiejar.MozillaCookieJar()
    if args.cookies and os.path.exists(args.cookies):
        try:
            cj.load(args.cookies, ignore_discard=True, ignore_expires=True)
        except Exception:
            pass
    opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(cj))

    target_bvid, target_info, candidates = None, None, []
    if args.bvid:
        m = re.search(r'\b([Bb][Vv]1[0-9A-Za-z]{9})\b', args.bvid) or re.search(r'\b([Aa][Vv]\d{5,})\b', args.bvid)
        if m:
            target_bvid = m.group(1)
            target_info = {'bvid': target_bvid, 'title': target_bvid, 'danmaku': 0}

    cleaned_kw = clean_youtube_title(args.title) if args.title else ""
    if not target_bvid and cleaned_kw:
        for kw in (cleaned_kw, args.title[:35] if args.title and cleaned_kw != args.title else None):
            if not kw:
                continue
            try:
                candidates = search_bilibili(kw, opener, args.cookies)
            except Exception:
                candidates = []
            if candidates:
                break
        if candidates:
            best = find_best_match(candidates, cleaned_kw, args.duration)
            if best:
                target_bvid, target_info = best['bvid'], best

    emit = lambda obj: print(json.dumps(obj, ensure_ascii=False))
    if args.search_only:
        return emit({'status': 'candidates', 'query': cleaned_kw or args.title, 'candidates': candidates[:6]})
    if not target_bvid:
        return emit({'status': 'not_found', 'query': cleaned_kw, 'candidates': [], 'message': '未在 B 站找到相符影片'})

    xml_path = download_bilibili_danmaku(target_bvid, args.ytdlp, args.work_dir, args.cookies)
    if not xml_path or not os.path.exists(xml_path):
        return emit({'status': 'download_failed', 'bvid': target_bvid, 'candidates': candidates[:6], 'message': '下載彈幕 XML 失敗'})

    info = target_info or {}
    emit({
        'status': 'ok',
        'bvid': target_bvid,
        'title': info.get('title', target_bvid),
        'author': info.get('author', ''),
        'danmaku': info.get('danmaku', 0),
        'duration': info.get('duration', ''),
        'xml_path': xml_path,
        'candidates': candidates[:6],
    })

if __name__ == '__main__':
    main()
