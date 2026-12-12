#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Danmaku2ASS (streamlined for MPV: Bilibili/Bilibili2/ASS/DanDanPlay/Niconico + Pakku + Filters + CID fetch)."""
import argparse
import gzip
import io
import json
import logging
import math
import os
import random
import re
import sys
import tempfile
import urllib.request
import xml.dom.minidom
import zlib

NICO_COLORS = {
    'red': 0xff0000, 'pink': 0xff8080, 'orange': 0xffcc00, 'yellow': 0xffff00,
    'green': 0x00ff00, 'cyan': 0x00ffff, 'blue': 0x0000ff, 'purple': 0xc000ff,
    'black': 0x000000, 'niconicowhite': 0xcccc99, 'white2': 0xcccc99,
    'truered': 0xcc0033, 'red2': 0xcc0033, 'passionorange': 0xff6600, 'orange2': 0xff6600,
    'madyellow': 0x999900, 'yellow2': 0x999900, 'elementalgreen': 0x00cc66, 'green2': 0x00cc66,
    'marineblue': 0x33ffcc, 'blue2': 0x33ffcc, 'nobleviolet': 0x6633cc, 'purple2': 0x6633cc,
}

# --- pakku.js duplicate danmaku merging ---
def pakku_normalize(text):
    stripped = re.sub(r'^[\s.。,，/?？!！…~～@^、+=\-_♂♀]+|[\s.。,，/?？!！…~～@^、+=\-_♂♀]+$', '', text)
    target = re.sub(r'(.)\1{2,}', r'\1\1', stripped or text.strip())
    out = []
    for ch in target:
        code = ord(ch)
        if 0xFF01 <= code <= 0xFF5E:
            code -= 0xFEE0
        elif code == 0x3000:
            code = 0x20
        out.append(chr(code))
    return ''.join(out).lower()

def apply_pakku(comments, step_window=3.0, max_duration=6.0):
    collapsed, recent = [], {}
    for c in comments:
        item = list(c)
        if len(item) < 10:
            item.append(1)
        if len(item) < 11:
            item.append(item[6])
        t, norm = item[0], pakku_normalize(item[3])
        if not norm:
            collapsed.append(item)
            continue
        if norm in recent:
            pidx, last_t, first_t = recent[norm]
            if (t - last_t <= step_window) and (t - first_t <= max_duration):
                curr = collapsed[pidx]
                curr[9] += 1
                count, orig_fs = curr[9], curr[10]
                scaled_fs = orig_fs * min(1.0 + math.log10(count) * 0.95, 3.8)
                curr[6] = curr[7] = scaled_fs
                curr[8] = max(curr[8], (len(curr[3]) + len(f'({count})') * 0.58) * scaled_fs)
                recent[norm] = (pidx, t, first_t)
                continue
        collapsed.append(item)
        recent[norm] = (len(collapsed) - 1, t, t)
    return collapsed

# --- Format Probing & Parsers ---
def ProbeCommentFormat(f):
    f.seek(0)
    try:
        head = f.read(1024)
        if head:
            lh = head.lower()
            if '[script info]' in lh or 'dialogue:' in lh or '[v4+ styles]' in lh:
                return 'ASS'
            if '<d p=' in lh or '<i>' in lh or '<chatserver>' in lh or 'chat.bilibili.com' in lh:
                return 'Bilibili2' if 'xml version="2.0"' in lh else 'Bilibili'
        f.seek(0)
        ch = f.read(1)
        if ch == '[':
            hdr = f.read(8)
            if hdr == '{"ping":':
                return 'NiconicoYtdlpJson'
            if hdr == '{"id": "':
                return 'NiconicoYtdlpJson2'
        elif ch == '{':
            if f.read(14).strip().startswith('"count":'):
                return 'DanDanPlay'
        elif ch == '<':
            ch2 = f.read(1)
            if ch2 == '?':
                hdr = f.read(38)
                if hdr == 'xml version="1.0" encoding="UTF-8"?><p':
                    return 'Niconico'
                if hdr in ('xml version="1.0" encoding="UTF-8"?><i', 'xml version="1.0" encoding="utf-8"?><i', 'xml version="1.0" encoding="Utf-8"?>\n<'):
                    return 'Bilibili'
                if hdr == 'xml version="2.0" encoding="UTF-8"?><i':
                    return 'Bilibili2'
                if hdr == 'xml version="1.0" encoding="UTF-8"?>\n<' and f.read(20) == '!-- BoonSutazioData=':
                    return 'Niconico'
            elif ch2 == 'p':
                return 'Niconico'
    except EOFError:
        return None
    finally:
        f.seek(0)
    return None

def _parse_nico_styles(cmds, fontsize):
    pos, color, size = 0, 0xffffff, fontsize
    for cmd in cmds:
        if cmd == 'ue':
            pos = 1
        elif cmd == 'shita':
            pos = 2
        elif cmd == 'big':
            size = fontsize * 1.44
        elif cmd == 'small':
            size = fontsize * 0.64
        elif cmd in NICO_COLORS:
            color = NICO_COLORS[cmd]
    return pos, color, size

def _make_comment(timeline, timestamp, no, text, pos, color, size):
    return (timeline, timestamp, no, text, pos, color, size, (text.count('\n') + 1) * size, CalculateLength(text) * size)

def ReadCommentsNiconicoYtdlpJson(f, fontsize):
    for d in json.load(f):
        if len(d) != 1:
            logging.warning('Rare json: %s', d)
            continue
        (key, v), = d.items()
        if key != 'chat':
            continue
        c = v['content']
        if c.startswith('/'):
            logging.warning('Advanced comment: %s', c)
        pos, color, size = _parse_nico_styles(v.get('mail', '').split(), fontsize)
        yield _make_comment(max(v['vpos'], 0) * 0.01, v['date'], v['no'], c, pos, color, size)

def ReadCommentsNiconicoYtdlpJson2(f, fontsize):
    for v in json.load(f):
        pos, color, size = _parse_nico_styles(v['commands'], fontsize)
        yield _make_comment(max(v['vposMs'], 0) * 0.001, v['postedAt'], v['no'], v['body'], pos, color, size)

def ReadCommentsNiconico(f, fontsize):
    for node in xml.dom.minidom.parse(f).getElementsByTagName('chat'):
        try:
            c = str(node.childNodes[0].wholeText)
            if c.startswith('/'):
                continue
            pos, color, size = _parse_nico_styles(str(node.getAttribute('mail')).split(), fontsize)
            yield _make_comment(max(int(node.getAttribute('vpos')), 0) * 0.01, int(node.getAttribute('date')), int(node.getAttribute('no')), c, pos, color, size)
        except (AssertionError, AttributeError, IndexError, TypeError, ValueError):
            logging.warning('Invalid comment: %s', node.toxml())

def _read_bilibili(f, fontsize, v2=False):
    mode_map = {'1': 0, '4': 2, '5': 1, '6': 3}
    for i, node in enumerate(xml.dom.minidom.parse(f).getElementsByTagName('d')):
        try:
            p = str(node.getAttribute('p')).split(',')
            if v2:
                assert len(p) >= 7 and p[3] in ('1', '4', '5', '6', '7', '8')
                t, mode, sz, col, ts = float(p[2]) / 1000.0, p[3], int(p[4]), int(p[5]), int(p[6])
            else:
                assert len(p) >= 5 and p[1] in ('1', '4', '5', '6', '7', '8')
                t, mode, sz, col, ts = float(p[0]), p[1], int(p[2]), int(p[3]), int(p[4])
            if node.childNodes.length <= 0:
                continue
            raw = str(node.childNodes[0].wholeText)
            if mode in mode_map:
                yield _make_comment(t, ts, i, raw.replace('/n', '\n'), mode_map[mode], col, sz * fontsize / 25.0)
            elif mode == '7':
                yield (t, ts, i, raw, 'bilipos', col, sz, 0, 0)
        except (AssertionError, AttributeError, IndexError, TypeError, ValueError):
            logging.warning('Invalid comment: %s', node.toxml())

def ReadCommentsBilibili(f, fontsize):
    return _read_bilibili(f, fontsize, v2=False)

def ReadCommentsBilibili2(f, fontsize):
    return _read_bilibili(f, fontsize, v2=True)

def ReadCommentDanDanPlay(f, fontsize):
    for i, item in enumerate(json.load(f)['comments']):
        try:
            t_s, pos_s, col_s, _ = item['p'].split(',')
            yield _make_comment(float(t_s), item['cid'], i, item['m'], {1: 0, 4: 1, 5: 2}[int(pos_s)], int(col_s), fontsize)
        except Exception:
            logging.warning('Invalid comment: %r', item)

def ReadCommentsAss(f, fontsize):
    tag_re = re.compile(r'\{[^\}]*\}')
    badge_re = re.compile(r'^\(\d+\)\s*|\s*\(\d+\)$')
    color_re = re.compile(r'\\[1c]c?&H([0-9a-fA-F]+)&')
    fs_re = re.compile(r'\\fs(\d+)')
    lines = f.read().splitlines() if hasattr(f, 'read') else f
    idx = 0
    for line in lines:
        if isinstance(line, bytes):
            line = line.decode('utf-8', errors='ignore')
        line = line.strip()
        if not line.startswith('Dialogue:'):
            continue
        try:
            fields = line[9:].strip().split(',', 9)
            if len(fields) < 10:
                continue
            parts = fields[1].strip().split(':')
            if len(parts) < 2:
                continue
            timeline = (float(parts[0]) if len(parts) == 3 else 0.0) * 3600.0 + float(parts[-2]) * 60.0 + float(parts[-1])
            lstyle, raw = fields[3].strip().lower(), fields[9].strip()
            if 'top' in lstyle or r'\an8' in raw or r'\a6' in raw:
                pos = 1
            elif 'btm' in lstyle or 'bottom' in lstyle or r'\an2' in raw or r'\a2' in raw:
                pos = 2
            else:
                pos = 0
            color = 0xffffff
            cm = color_re.search(raw)
            if cm:
                v = int(cm.group(1), 16)
                color = ((v & 0xff) << 16) | (v & 0xff00) | ((v >> 16) & 0xff)
            fm = fs_re.search(raw)
            size = float(fm.group(1)) if fm else fontsize
            clean = re.sub(r'\\+[hH]', ' ', tag_re.sub('', raw).replace(r'\N', '\n').replace(r'\n', '\n'))
            clean = badge_re.sub('', clean.strip()).strip()
            if not clean:
                continue
            idx += 1
            yield _make_comment(timeline, int(timeline), idx, clean, pos, color, size)
        except Exception:
            continue

CommentFormatMap = {
    'ASS': ReadCommentsAss,
    'Niconico': ReadCommentsNiconico,
    'NiconicoYtdlpJson': ReadCommentsNiconicoYtdlpJson,
    'NiconicoYtdlpJson2': ReadCommentsNiconicoYtdlpJson2,
    'Bilibili': ReadCommentsBilibili,
    'Bilibili2': ReadCommentsBilibili2,
    'DanDanPlay': ReadCommentDanDanPlay,
}

# --- Positioned comments & Flash 3D rotation ---
class safe_list(list):
    def get(self, index, default=None):
        return self[index] if 0 <= index < len(self) else default

def GetZoomFactor(src, dst):
    if getattr(GetZoomFactor, '_key', None) == (src, dst):
        return GetZoomFactor._val
    try:
        sa, ta = src[0] / src[1], dst[0] / dst[1]
        if ta < sa:
            res = (dst[0] / src[0], 0, (dst[1] - dst[0] / sa) / 2)
        elif ta > sa:
            res = (dst[1] / src[1], (dst[0] - dst[1] * sa) / 2, 0)
        else:
            res = (dst[0] / src[0], 0, 0)
    except ZeroDivisionError:
        res = (1, 0, 0)
    GetZoomFactor._key, GetZoomFactor._val = (src, dst), res
    return res

def ConvertFlashRotation(rotY, rotZ, X, Y, width, height):
    wrap = lambda d: 180 - ((180 - d) % 360)
    rotY, rotZ = wrap(rotY), wrap(rotZ)
    if rotY in (90, -90):
        rotY -= 1
    if rotY == 0 or rotZ == 0:
        outX, outY, outZ = 0, -rotY, -rotZ
        rotY, rotZ = math.radians(rotY), math.radians(rotZ)
    else:
        rotY, rotZ = math.radians(rotY), math.radians(rotZ)
        outY = math.degrees(math.atan2(-math.sin(rotY) * math.cos(rotZ), math.cos(rotY)))
        outZ = math.degrees(math.atan2(-math.cos(rotY) * math.sin(rotZ), math.cos(rotZ)))
        outX = math.degrees(math.asin(math.sin(rotY) * math.sin(rotZ)))
    cy, cz, sz = math.cos(rotY), math.cos(rotZ), math.sin(rotZ)
    trX = (X * cz + Y * sz) / cy + (1 - cz / cy) * width / 2 - sz / cy * height / 2
    trY = Y * cz - X * sz + sz * width / 2 + (1 - cz) * height / 2
    trZ = (trX - width / 2) * math.sin(rotY)
    FOV = width * math.tan(2 * math.pi / 9.0) / 2
    try:
        scaleXY = FOV / (FOV + trZ)
    except ZeroDivisionError:
        scaleXY = 1
    trX = (trX - width / 2) * scaleXY + width / 2
    trY = (trY - height / 2) * scaleXY + height / 2
    if scaleXY < 0:
        scaleXY = -scaleXY
        outX += 180
        outY += 180
    return (trX, trY, wrap(outX), wrap(outY), wrap(outZ), scaleXY * 100, scaleXY * 100)

def WriteCommentBilibiliPositioned(f, c, width, height, styleid):
    bili_size = (672, 438)
    zf = GetZoomFactor(bili_size, (width, height))

    def get_pos(val, is_h):
        ih = int(is_h)
        if not isinstance(val, (int, float)):
            try:
                val = int(val)
            except ValueError:
                val = float(val)
        if isinstance(val, float) and val <= 1:
            return bili_size[ih] * zf[0] * val + zf[ih + 1]
        return zf[0] * val + zf[ih + 1]

    try:
        a = safe_list(json.loads(c[3]))
        text = ASSEscape(str(a[4]).replace('/n', '\n'))
        fx, fy = get_pos(a.get(0, 0), False), get_pos(a.get(1, 0), True)
        tx, ty = get_pos(a.get(7, a.get(0, 0)), False), get_pos(a.get(8, a.get(1, 0)), True)
        alpha = safe_list(str(a.get(2, '1')).split('-'))
        fa = 255 - round(float(alpha.get(0, 1)) * 255)
        ta = 255 - round(float(alpha.get(1, alpha.get(0, 1))) * 255)
        rz, ry = int(a.get(5, 0)), int(a.get(6, 0))
        lifetime = float(a.get(3, 4500))
        duration, delay = int(a.get(9, lifetime * 1000)), int(a.get(10, 0))
        fr = ConvertFlashRotation(ry, rz, fx, fy, width, height)
        tr = ConvertFlashRotation(ry, rz, tx, ty, width, height)

        styles = ['\\org(%d, %d)' % (width / 2, height / 2)]
        if fr[0:2] == tr[0:2]:
            styles.append('\\pos(%.0f, %.0f)' % fr[0:2])
        else:
            styles.append('\\move(%.0f, %.0f, %.0f, %.0f, %.0f, %.0f)' % (fr[0:2] + tr[0:2] + (delay, delay + duration)))
        styles.append('\\frx%.0f\\fry%.0f\\frz%.0f\\fscx%.0f\\fscy%.0f' % fr[2:7])
        if (fx, fy) != (tx, ty):
            styles.append('\\t(%d, %d, \\frx%.0f\\fry%.0f\\frz%.0f\\fscx%.0f\\fscy%.0f)' % ((delay, delay + duration) + tr[2:7]))
        if a.get(12):
            styles.append('\\fn%s' % ASSEscape(a.get(12)))
        styles.append('\\fs%.0f' % (c[6] * zf[0]))
        if c[5] != 0xffffff:
            styles.append('\\c&H%s&' % ConvertColor(c[5]))
            if c[5] == 0x000000:
                styles.append('\\3c&HFFFFFF&')
        if fa == ta:
            styles.append('\\alpha&H%02X' % fa)
        elif (fa, ta) == (255, 0):
            styles.append('\\fad(%.0f,0)' % (lifetime * 1000))
        elif (fa, ta) == (0, 255):
            styles.append('\\fad(0, %.0f)' % (lifetime * 1000))
        else:
            styles.append('\\fade(%d, %d, %d, 0, %.0f, %.0f, %.0f)' % (fa, ta, ta, lifetime * 1000, lifetime * 1000, lifetime * 1000))
        if a.get(11, 'true') == 'false':
            styles.append('\\bord0')
        f.write('Dialogue: -1,%s,%s,%s,,0,0,0,,{%s}%s\n' % (ConvertTimestamp(c[0]), ConvertTimestamp(c[0] + lifetime), styleid, ''.join(styles), text))
    except (IndexError, ValueError):
        logging.warning('Invalid comment: %r', c[3] if len(c) > 3 else c)

# --- Layout, Filtering, ASS Output ---
def _write_meta_json(meta_out, raw_count, filtered_comments, final_comments, rendered_count, duration_marquee, duration_hint=0.0, bin_count=120):
    if not meta_out:
        return
    bcount = max(10, min(240, int(bin_count or 120)))
    max_t = 0.0
    for c in filtered_comments:
        t = float(c[0])
        if t > max_t:
            max_t = t
    if duration_hint and duration_hint > 0:
        dur = float(duration_hint)
        dur_src = 'video'
    else:
        dur = max(max_t, 1.0)
        dur_src = 'danmaku'
    bin_sec = dur / bcount
    bins = [0] * bcount
    for c in filtered_comments:
        t = float(c[0])
        if t >= 0.0:
            idx = int(t / bin_sec)
            if idx >= bcount:
                idx = bcount - 1
            bins[idx] += 1
    max_bin = max(bins) if bins else 0

    items = []
    for c in sorted(final_comments, key=lambda x: (float(x[0]), x[2])):
        txt = ' '.join(str(c[3]).splitlines()).strip()
        if not txt:
            continue
        col = int(c[5]) & 0xFFFFFF if isinstance(c[5], int) else 0xFFFFFF
        mode = int(c[4]) if isinstance(c[4], int) else 4
        cnt = int(c[9]) if len(c) > 9 and c[9] else 1
        items.append([round(float(c[0]), 2), txt, f'{col:06X}', mode, cnt])

    payload = {
        'raw_count': int(raw_count),
        'filtered_count': len(filtered_comments),
        'total_count': len(items),
        'rendered_count': int(rendered_count),
        'duration': round(dur, 2),
        'duration_source': dur_src,
        'bin_count': bcount,
        'bin_sec': round(bin_sec, 4),
        'max_bin': int(max_bin),
        'bins': bins,
        'window_sec': round(float(duration_marquee), 2),
        'items': items,
    }
    meta_dir = os.path.dirname(os.path.abspath(meta_out))
    if meta_dir:
        os.makedirs(meta_dir, exist_ok=True)
    tmp_path = meta_out + '.tmp'
    with open(tmp_path, 'w', encoding='utf-8') as mf:
        json.dump(payload, mf, ensure_ascii=False, separators=(',', ':'))
    os.replace(tmp_path, meta_out)

def ProcessComments(comments, f, width, height, bottomReserved, fontface, fontsize, alpha, duration_marquee, duration_still, filters_regex, reduced, progress_callback, bold=1, outline_type='zhongmu', enable_pakku=True, stats_out=None):
    styleid = 'Danmaku2ASS_%04x' % random.randint(0, 0xffff)
    WriteASSHead(f, width, height, fontface, fontsize, alpha, styleid, bold, outline_type)
    raw_count = len(comments)

    active = [r for r in (filters_regex or []) if r]
    combined, fallback = None, []
    if active:
        mergeable = []
        for r in active:
            if '(?' in r.pattern or re.search(r'\\[1-9]', r.pattern):
                fallback.append(r)
            else:
                mergeable.append('(?:' + r.pattern + ')')
        if mergeable:
            try:
                combined = re.compile('|'.join(mergeable), re.IGNORECASE)
            except Exception:
                fallback = active
    if combined or fallback:
        comments = [
            c for c in comments
            if not (isinstance(c[4], int) and ((combined and combined.search(c[3])) or any(fr.search(c[3]) for fr in fallback)))
        ]

    filtered_comments = comments
    if enable_pakku:
        comments = apply_pakku(comments)
    final_comments = comments
    if reduced:
        rendered_count = _process_anti_overlap(comments, f, width, height, bottomReserved, fontsize, duration_marquee, duration_still, styleid, progress_callback)
        if stats_out is not None:
            stats_out.update({'raw_count': raw_count, 'filtered_comments': filtered_comments, 'final_comments': final_comments, 'rendered_count': rendered_count})
        if progress_callback:
            progress_callback(len(comments), len(comments))
        return
    rows = [[None] * (height - bottomReserved + 1) for _ in range(4)]
    rendered_count = 0
    for idx, c in enumerate(comments):
        if progress_callback and idx % 1000 == 0:
            progress_callback(idx, len(comments))
        if isinstance(c[4], int):
            row, rowmax = 0, height - bottomReserved - c[7]
            while row <= rowmax:
                free = TestFreeRows(rows, c, row, width, height, bottomReserved, duration_marquee, duration_still)
                if free >= c[7]:
                    MarkCommentRow(rows, c, row)
                    WriteComment(f, c, row, width, height, bottomReserved, fontsize, duration_marquee, duration_still, styleid)
                    rendered_count += 1
                    break
                row += free or 1
            else:
                if not reduced:
                    row = FindAlternativeRow(rows, c, height, bottomReserved)
                    MarkCommentRow(rows, c, row)
                    WriteComment(f, c, row, width, height, bottomReserved, fontsize, duration_marquee, duration_still, styleid)
                    rendered_count += 1
        elif c[4] == 'bilipos':
            WriteCommentBilibiliPositioned(f, c, width, height, styleid)
            rendered_count += 1
        else:
            logging.warning('Invalid comment: %r', c[3])
    if stats_out is not None:
        stats_out.update({'raw_count': raw_count, 'filtered_comments': filtered_comments, 'final_comments': final_comments, 'rendered_count': rendered_count})
    if progress_callback:
        progress_callback(len(comments), len(comments))

def _process_anti_overlap(comments, f, width, height, bottomReserved, fontsize, duration_marquee, duration_still, styleid, progress_callback):
    usable_h = height - bottomReserved
    if usable_h <= 0:
        return 0
    gap_y = max(6, math.ceil(fontsize * 0.14))
    gap_x = max(32.0, fontsize * 0.8)
    step = max(1, math.ceil(fontsize) + gap_y)
    max_delay_marquee = min(1.5, duration_marquee * 0.2)
    max_delay_still = min(0.8, duration_still * 0.2)
    bucket_sec = 1.5
    duration_max = max(duration_marquee, duration_still)

    regular, bilipos = [], []
    for c in comments:
        if isinstance(c[4], int):
            regular.append(c)
        elif c[4] == 'bilipos':
            bilipos.append(c)
        else:
            logging.warning('Invalid comment: %r', c[3])

    regular.sort(key=lambda c: (int(c[0] // bucket_sec), -(c[9] if len(c) > 9 else 1), c[0], c[2]))

    active = [[], [], [], []]
    scheduled = []
    last_bucket = None
    total = len(comments)

    for idx, c in enumerate(regular):
        if progress_callback and idx % 1000 == 0:
            progress_callback(idx, total)
        pos = c[4]
        if pos < 0 or pos >= 4:
            logging.warning('Invalid comment: %r', c[3])
            continue
        t0 = c[0]
        bucket = int(t0 // bucket_sec)
        if bucket != last_bucket:
            cutoff = bucket * bucket_sec - duration_max - 0.5
            for p_idx in range(4):
                if active[p_idx]:
                    active[p_idx] = [a for a in active[p_idx] if a[0] >= cutoff]
            last_bucket = bucket

        h_raw = math.ceil(c[7])
        h_occ = h_raw + gap_y
        rowmax = usable_h - h_raw
        if rowmax < 0:
            if h_raw <= height:
                rowmax = 0
            else:
                continue

        is_still = pos in (1, 2)
        max_delay = max_delay_still if is_still else max_delay_marquee
        t_limit = t0 + max_delay
        w_c = c[8]
        placed_list = active[pos]

        best_row, best_t = None, None
        for row in range(0, rowmax + 1, step):
            row_end = row + h_occ
            intervals = []
            for a in placed_list:
                if a[1] < row_end and a[2] > row:
                    if is_still:
                        delta = duration_still
                    else:
                        w_max = a[3] if a[3] >= w_c else w_c
                        denom = width + w_max
                        delta = (duration_marquee * (w_max + gap_x) / denom) if denom > 0 else duration_marquee
                    a_t = a[0]
                    if a_t + delta <= t0 or a_t - delta >= t_limit:
                        continue
                    intervals.append((a_t - delta, a_t + delta))

            if not intervals:
                best_row, best_t = row, t0
                break

            intervals.sort(key=lambda iv: iv[0])
            t_cur = t0
            for lo, hi in intervals:
                if lo >= t_cur:
                    break
                if hi > t_cur:
                    t_cur = hi + 1e-4
                    if t_cur > t_limit:
                        t_cur = None
                        break
            if t_cur is not None:
                if t_cur == t0:
                    best_row, best_t = row, t0
                    break
                if best_t is None or t_cur < best_t:
                    best_row, best_t = row, t_cur

        if best_row is not None:
            active[pos].append((best_t, best_row, best_row + h_occ, w_c))
            scheduled.append((best_t, best_row, c))

    scheduled.sort(key=lambda item: (item[0], item[1]))
    for t_actual, row, c in scheduled:
        WriteComment(f, c, row, width, height, bottomReserved, fontsize, duration_marquee, duration_still, styleid, start_time=t_actual)
    for c in bilipos:
        WriteCommentBilibiliPositioned(f, c, width, height, styleid)
    return len(scheduled) + len(bilipos)

def TestFreeRows(rows, c, row, width, height, bottomReserved, duration_marquee, duration_still):
    res, rowmax, target = 0, height - bottomReserved, None
    if c[4] in (1, 2):
        while row < rowmax and res < c[7]:
            if target != rows[c[4]][row]:
                target = rows[c[4]][row]
                if target and target[0] + duration_still > c[0]:
                    break
            row += 1; res += 1
    else:
        try:
            thresh = c[0] - duration_marquee * (1 - width / (c[8] + width))
        except ZeroDivisionError:
            thresh = c[0] - duration_marquee
        while row < rowmax and res < c[7]:
            if target != rows[c[4]][row]:
                target = rows[c[4]][row]
                try:
                    if target and (target[0] > thresh or target[0] + target[8] * duration_marquee / (target[8] + width) > c[0]):
                        break
                except ZeroDivisionError:
                    pass
            row += 1; res += 1
    return res

def FindAlternativeRow(rows, c, height, bottomReserved):
    res = 0
    for row in range(height - bottomReserved - math.ceil(c[7])):
        if not rows[c[4]][row]:
            return row
        if rows[c[4]][row][0] < rows[c[4]][res][0]:
            res = row
    return res

def MarkCommentRow(rows, c, row):
    try:
        for i in range(row, row + math.ceil(c[7])):
            rows[c[4]][i] = c
    except IndexError:
        pass

def WriteASSHead(f, width, height, fontface, fontsize, alpha, styleid, bold=1, outline_type='zhongmu'):
    if outline_type == 'miaobian':
        outline, shadow = max(fontsize / 32.0, 1.2), 0.0
    elif outline_type == 'shadow':
        outline, shadow = max(fontsize / 40.0, 0.8), max(fontsize / 16.0, 2.8)
    else:
        outline, shadow = max(fontsize / 16.0, 2.8), 0.0
    a_hex = 255 - round(alpha * 255)
    f.write(
        f"[Script Info]\n; Script generated by Danmaku2ASS\nScriptType: v4.00+\n"
        f"PlayResX: {width}\nPlayResY: {height}\nAspect Ratio: {width}:{height}\n"
        f"Collisions: Normal\nWrapStyle: 2\nScaledBorderAndShadow: yes\nYCbCr Matrix: TV.601\n\n"
        f"[V4+ Styles]\nFormat: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\n"
        f"Style: {styleid}, {fontface}, {fontsize:.0f}, &H{a_hex:02X}FFFFFF, &H{a_hex:02X}FFFFFF, &H{a_hex:02X}000000, &H{a_hex:02X}000000, {bold}, 0, 0, 0, 100, 100, 0.00, 0.00, 1, {outline:.1f}, {shadow:.1f}, 7, 0, 0, 0, 0\n\n"
        f"[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n"
    )

def WriteComment(f, c, row, width, height, bottomReserved, fontsize, duration_marquee, duration_still, styleid, start_time=None):
    text = ASSEscape(c[3])
    count = c[9] if len(c) > 9 else 1
    if count > 1:
        text = '{\\fs%d}(%d){\\fs%d}%s' % (max(10, int(c[6] * 0.58)), count, int(c[6]), text)
    styles = []
    if c[4] == 1:
        styles.append('\\an8\\pos(%d, %d)' % (width / 2, row))
        duration = duration_still
    elif c[4] == 2:
        styles.append('\\an2\\pos(%d, %d)' % (width / 2, ConvertType2(row, height, bottomReserved)))
        duration = duration_still
    elif c[4] == 3:
        styles.append('\\move(%d, %d, %d, %d)' % (-math.ceil(c[8]), row, width, row))
        duration = duration_marquee
    else:
        styles.append('\\move(%d, %d, %d, %d)' % (width, row, -math.ceil(c[8]), row))
        duration = duration_marquee
    if not (-1 < c[6] - fontsize < 1):
        styles.append('\\fs%.0f' % c[6])
    if c[5] != 0xffffff:
        styles.append('\\c&H%s&' % ConvertColor(c[5]))
        if c[5] == 0x000000:
            styles.append('\\3c&HFFFFFF&')
    t0 = c[0] if start_time is None else start_time
    f.write('Dialogue: 2,%s,%s,%s,,0000,0000,0000,,{%s}%s\n' % (ConvertTimestamp(t0), ConvertTimestamp(t0 + duration), styleid, ''.join(styles), text))

def ASSEscape(s):
    s = re.sub(r'\\+[hH]', ' ', str(s)).replace('\\', '\\\u200b').replace('{', '\\{').replace('}', '\\}')
    def pad(line):
        if not line:
            return ' '
        if line[0] in (' ', '\t'):
            line = '\u200b' + line
        if line[-1] in (' ', '\t'):
            line = line + '\u200b'
        return line
    return '\\N'.join(pad(line) for line in s.split('\n'))

def CalculateLength(s):
    return max(map(len, s.split('\n')))

def ConvertTimestamp(ts):
    ts = round(ts * 100.0)
    h, m = divmod(ts, 360000)
    m, s = divmod(m, 6000)
    s, cs = divmod(s, 100)
    return '%d:%02d:%02d.%02d' % (int(h), int(m), int(s), int(cs))

def ConvertColor(RGB, width=1280, height=576):
    if RGB == 0x000000:
        return '000000'
    if RGB == 0xffffff:
        return 'FFFFFF'
    R, G, B = (RGB >> 16) & 0xff, (RGB >> 8) & 0xff, RGB & 0xff
    if width < 1280 and height < 576:
        return '%02X%02X%02X' % (B, G, R)
    clip = lambda x: 255 if x > 255 else (0 if x < 0 else round(x))
    return '%02X%02X%02X' % (
        clip(R * 0.00956384088080656 + G * 0.03217254540203729 + B * 0.95826361371715607),
        clip(R * -0.10493933142075390 + G * 1.17231478191855154 + B * -0.06737545049779757),
        clip(R * 0.91348912373987645 + G * 0.07858536372532510 + B * 0.00792551253479842),
    )

def ConvertType2(row, height, bottomReserved):
    return height - bottomReserved - row

def ConvertToFile(f_or_path, *args, **kwargs):
    if isinstance(f_or_path, bytes):
        f_or_path = f_or_path.decode('utf-8', 'replace')
    return open(f_or_path, *args, **kwargs) if isinstance(f_or_path, str) else f_or_path

def FilterBadChars(f):
    return io.StringIO(re.sub('[\x00-\x08\x0b\x0c\x0e-\x1f]', '\ufffd', f.read()))

def _load_filter_rules(comment_filter, filter_file):
    rules = [re.compile(r'\[.*?\]|［.*?］|[\[\]［］]', re.IGNORECASE)]
    def add_pat(pat, literal=False):
        try:
            rules.append(re.compile(re.escape(pat) if literal else pat, re.IGNORECASE))
        except Exception:
            if not literal:
                rules.append(re.compile(re.escape(pat), re.IGNORECASE))
    if comment_filter:
        try:
            rules.append(re.compile(comment_filter, re.IGNORECASE))
        except Exception:
            pass
    if not (filter_file and os.path.exists(filter_file)):
        return rules
    try:
        with open(filter_file, 'r', encoding='utf-8', errors='ignore') as f:
            content = f.read().strip()
        if not content:
            return rules
        parsed = False
        if content[0] in '[{':
            try:
                data = json.loads(content)
                parsed = True
                items = data if isinstance(data, list) else (data.get('rules') or data.get('data') or [] if isinstance(data, dict) else [])
                for item in items:
                    if isinstance(item, dict):
                        if item.get('opened', True) is False or item.get('type', 0) == 2:
                            continue
                        txt = item.get('filter') or item.get('keyword') or item.get('rule') or item.get('text')
                        if txt:
                            add_pat(txt, literal=(item.get('type', 0) != 1))
                    elif isinstance(item, str) and item.strip():
                        add_pat(item.strip(), literal=True)
                if isinstance(data, dict):
                    for kw in data.get('text', []):
                        if isinstance(kw, str) and kw.strip():
                            add_pat(kw.strip(), literal=True)
                    for reg in data.get('regex', []):
                        if isinstance(reg, str) and reg.strip():
                            try:
                                rules.append(re.compile(reg.strip(), re.IGNORECASE))
                            except Exception:
                                pass
            except Exception:
                parsed = False
        if not parsed:
            for line in content.splitlines():
                line = line.strip()
                if line and not line.startswith('#'):
                    add_pat(line, literal=False)
    except Exception:
        pass
    return rules

def GetCommentProcessor(input_file):
    return CommentFormatMap.get(ProbeCommentFormat(input_file))

def ReadComments(input_files, input_format, font_size=25.0, progress_callback=None):
    if isinstance(input_files, bytes):
        input_files = [input_files.decode('utf-8', 'replace')]
    elif isinstance(input_files, str):
        input_files = [input_files]
    else:
        input_files = list(input_files)
    comments = []
    for idx, src in enumerate(input_files):
        if progress_callback:
            progress_callback(idx, len(input_files))
        with ConvertToFile(src, 'r', encoding='utf-8', errors='replace') as f:
            str_io = io.StringIO(f.read())
            if input_format == 'autodetect':
                proc = GetCommentProcessor(str_io)
                if not proc:
                    low = str(src).lower()
                    proc = CommentFormatMap.get('ASS' if low.endswith('.ass') else ('Bilibili' if low.endswith('.xml') else ''))
                if not proc:
                    raise ValueError(f'Failed to detect comment file format: {src}')
            else:
                proc = CommentFormatMap.get(input_format)
                if not proc:
                    raise ValueError(f'Unknown comment file format: {input_format}')
            comments.extend(proc(FilterBadChars(str_io), font_size))
    if progress_callback:
        progress_callback(len(input_files), len(input_files))
    comments.sort()
    return comments

def Danmaku2ASS(input_files, input_format, output_file, stage_width, stage_height, reserve_blank=0, font_face='sans-serif', font_size=25.0, text_opacity=1.0, duration_marquee=5.0, duration_still=5.0, comment_filter=None, comment_filters_file=None, is_reduce_comments=False, progress_callback=None, bold=1, outline_type='zhongmu', enable_pakku=True, meta_out=None, duration_hint=0.0, bin_count=120):
    filters_regex = _load_filter_rules(comment_filter, comment_filters_file)
    comments = ReadComments(input_files, input_format, font_size)
    stats_out = {} if meta_out else None
    fo = ConvertToFile(output_file, 'w', encoding='utf-8-sig', errors='replace', newline='\r\n') if output_file else sys.stdout
    try:
        ProcessComments(comments, fo, stage_width, stage_height, reserve_blank, font_face, font_size, text_opacity, duration_marquee, duration_still, filters_regex, is_reduce_comments, progress_callback, bold, outline_type, enable_pakku, stats_out=stats_out)
    finally:
        if output_file and fo != output_file and fo is not None:
            fo.close()
    if meta_out and stats_out:
        _write_meta_json(meta_out, stats_out['raw_count'], stats_out['filtered_comments'], stats_out['final_comments'], stats_out['rendered_count'], duration_marquee, duration_hint=duration_hint, bin_count=bin_count)

def fetch_bilibili_cid_xml(cid, save_xml_path=None, cookie_file=None):
    headers = {
        'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36',
        'Referer': 'https://www.bilibili.com',
        'Accept-Encoding': 'deflate, gzip',
    }
    if cookie_file and os.path.exists(cookie_file):
        cookie_hdr = None
        try:
            from http.cookiejar import MozillaCookieJar
            cj = MozillaCookieJar(cookie_file)
            cj.load(ignore_discard=True, ignore_expires=True)
            pairs = [f"{c.name}={c.value}" for c in cj if "bilibili.com" in c.domain]
            if pairs:
                cookie_hdr = "; ".join(pairs)
        except Exception:
            pass
        if not cookie_hdr:
            try:
                with open(cookie_file, 'r', encoding='utf-8', errors='ignore') as f:
                    s = f.read().strip()
                if s and not s.startswith('#'):
                    cookie_hdr = s
            except Exception:
                pass
        if cookie_hdr:
            headers['Cookie'] = cookie_hdr
    try:
        req = urllib.request.Request(f"https://comment.bilibili.com/{cid}.xml", headers=headers)
        with urllib.request.urlopen(req, timeout=12) as resp:
            raw = resp.read()
        decomp = raw
        for fn in (lambda b: zlib.decompress(b, -zlib.MAX_WBITS), zlib.decompress, gzip.decompress):
            try:
                decomp = fn(raw)
                break
            except Exception:
                pass
    except Exception as e:
        sys.stderr.write(f"Failed to fetch danmaku for CID {cid}: {e}\n")
        return None
    if save_xml_path and decomp:
        os.makedirs(os.path.dirname(os.path.abspath(save_xml_path)), exist_ok=True)
        with open(save_xml_path, 'wb') as f:
            f.write(decomp)
    return decomp

def main():
    logging.basicConfig(format='%(levelname)s: %(message)s')
    if len(sys.argv) == 1:
        sys.argv.append('--help')
    p = argparse.ArgumentParser()
    p.add_argument('-f', '--format', default='autodetect', help=f"Input format (autodetect|{'|'.join(CommentFormatMap)})")
    p.add_argument('-o', '--output', help='Output file')
    p.add_argument('-s', '--size', required=True, help='Stage size WIDTHxHEIGHT')
    p.add_argument('-fn', '--font', default='sans-serif', help='Font face')
    p.add_argument('-fs', '--fontsize', type=float, default=25.0, help='Default font size')
    p.add_argument('-a', '--alpha', type=float, default=1.0, help='Text opacity')
    p.add_argument('-dm', '--duration-marquee', type=float, default=5.0, help='Scrolling comment duration')
    p.add_argument('-ds', '--duration-still', type=float, default=5.0, help='Still comment duration')
    p.add_argument('-fl', '--filter', help='Regex to filter comments')
    p.add_argument('-flf', '--filter-file', help='Filter rules file (JSON or regex lines)')
    p.add_argument('-p', '--protect', type=int, default=0, help='Reserve blank on bottom')
    p.add_argument('-r', '--reduce', action='store_true', help='Reduce comments if stage is full')
    p.add_argument('--bold', type=int, default=1, help='Bold font (1 or 0)')
    p.add_argument('--outline-type', default='zhongmu', choices=['zhongmu', 'miaobian', 'shadow'], help='Outline type')
    p.add_argument('--pakku', action='store_true', default=True, help='Enable pakku duplicate merging')
    p.add_argument('--no-pakku', dest='pakku', action='store_false', help='Disable pakku duplicate merging')
    p.add_argument('--cid', help='Bilibili CID to fetch online')
    p.add_argument('--save-xml', help='Save downloaded CID XML path')
    p.add_argument('--cookies', help='Cookie file for CID fetching')
    p.add_argument('--meta-out', help='Write compact danmaku metadata/heatmap JSON to path')
    p.add_argument('--duration', type=float, default=0.0, help='Optional video duration in seconds for heatmap bins')
    p.add_argument('--bins', type=int, default=120, help='Number of heatmap density bins')
    p.add_argument('file', nargs='*', help='Comment file(s) to process')
    args = p.parse_args()

    if args.cid:
        if not args.file:
            target_xml = args.save_xml or os.path.join(tempfile.gettempdir(), f'bilibili_cid_{args.cid}.xml')
            res = fetch_bilibili_cid_xml(args.cid, target_xml, args.cookies)
            if not res or not os.path.exists(target_xml) or os.path.getsize(target_xml) == 0:
                sys.exit(1)
            args.file = [target_xml]
    elif not args.file:
        p.error('the following arguments are required: FILE or --cid')

    try:
        width, height = (int(x) for x in str(args.size).split('x', 1))
    except ValueError:
        raise ValueError(f'Invalid stage size: {args.size!r}')
    Danmaku2ASS(args.file, args.format, args.output, width, height, args.protect, args.font, args.fontsize, args.alpha, args.duration_marquee, args.duration_still, args.filter, args.filter_file, args.reduce, None, args.bold, args.outline_type, args.pakku, meta_out=args.meta_out, duration_hint=args.duration, bin_count=args.bins)

if __name__ == '__main__':
    main()
