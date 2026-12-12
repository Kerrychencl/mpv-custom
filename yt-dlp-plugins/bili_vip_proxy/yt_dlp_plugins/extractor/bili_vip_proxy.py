"""yt-dlp extractor plugin: Bilibili VIP quality proxy (mxd.indevs.in).

- Only hooks BiliBiliIE (bilibili.com/video/BV... and av...); zero impact on YouTube, Bangumi, or other sites.
- Fast-path: if the video has no >1080P quality (max accept_quality <= 80) or the current cookie
  already unlocked the highest available quality, returns immediately with zero extra requests.
- Preserves full yt-dlp format list (all resolutions, codecs, Hi-Res FLAC, Dolby Audio),
  subtitles, chapters, and mpv quality-menu.lua integration.
"""

from __future__ import annotations

import json
import os
import re
import time
import urllib.error
import urllib.request
from pathlib import Path

from yt_dlp.extractor.bilibili import BiliBiliIE

DEFAULT_API_HOST = 'http://mxd.indevs.in'
HOMEPAGE_URL = 'http://mxd.indevs.in/hd2a'
SCRIPT_VERSION = '0.0.8'
DEFAULT_UA = (
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
    'AppleWebKit/537.36 (KHTML, like Gecko) '
    'Chrome/131.0.0.0 Safari/537.36'
)
CACHE_TTL_SECONDS = 900
HTTP_TIMEOUT = 10
HOME_CHECK_TIMEOUT = 4

_PCDN_HINTS = ('.mcdn.', 'szbdyd.com', '.pcdn.')
_BVID_RE = re.compile(r'bilibili\.com/video/(BV[0-9A-Za-z]+)', re.IGNORECASE)
_AID_RE = re.compile(r'bilibili\.com/video/av(\d+)', re.IGNORECASE)
_CID_URL_RE = re.compile(r'/upgcxcode/[^/]+/[^/]+/(\d+)/')


def _mpv_root() -> Path:
    # <mpv_root>/yt-dlp-plugins/bili_vip_proxy/yt_dlp_plugins/extractor/bili_vip_proxy.py
    return Path(__file__).resolve().parents[4]


def _cache_file() -> Path:
    return _mpv_root() / 'portable_config' / 'cache' / 'bili_vip_proxy_cache.json'


def _dedicated_cookie_file() -> Path:
    return _mpv_root() / 'portable_config' / 'bili_vip_cookie.txt'


def _default_cookie_file() -> Path:
    return _mpv_root() / 'portable_config' / 'cookies.txt'


def _http_json(
    url: str,
    method: str = 'GET',
    payload: dict | None = None,
    headers: dict[str, str] | None = None,
    timeout: int = HTTP_TIMEOUT,
) -> dict | None:
    req_headers = {'User-Agent': DEFAULT_UA}
    if headers:
        req_headers.update(headers)
    data = None
    if payload is not None:
        data = json.dumps(payload, ensure_ascii=False).encode('utf-8')
        req_headers.setdefault('Content-Type', 'application/json')

    req = urllib.request.Request(url, data=data, headers=req_headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode('utf-8', errors='replace').strip()
            if not raw:
                return None
            return json.loads(raw)
    except (urllib.error.URLError, TimeoutError, ValueError, OSError):
        return None


def _load_cache() -> dict:
    path = _cache_file()
    try:
        if path.is_file():
            data = json.loads(path.read_text(encoding='utf-8'))
            if isinstance(data, dict):
                return data
    except (OSError, ValueError):
        pass
    return {}


def _save_cache(data: dict) -> None:
    path = _cache_file()
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp = path.with_suffix('.tmp')
        tmp.write_text(json.dumps(data, ensure_ascii=False), encoding='utf-8')
        os.replace(tmp, path)
    except OSError:
        pass


def _parse_cookie_file(path: Path) -> str:
    if not path.is_file():
        return ''
    try:
        text = path.read_text(encoding='utf-8-sig', errors='ignore')
    except OSError:
        return ''

    pairs: dict[str, str] = {}
    raw_lines: list[str] = []
    for line in text.splitlines():
        s = line.strip()
        if not s:
            continue
        if s.startswith('#HttpOnly_'):
            s = s[len('#HttpOnly_'):]
        elif s.startswith('#'):
            continue
        parts = s.split('\t')
        if len(parts) >= 7:
            domain = parts[0].lower()
            if 'bilibili.com' in domain:
                pairs[parts[5]] = parts[6]
        else:
            raw_lines.append(s)

    if pairs:
        return '; '.join(f'{k}={v}' for k, v in pairs.items())

    raw = '; '.join(raw_lines)
    if 'SESSDATA=' in raw:
        return raw
    return ''


def _cookie_from_jar(cookiejar) -> str:
    if not cookiejar:
        return ''
    pairs: dict[str, str] = {}
    for c in cookiejar:
        domain = (getattr(c, 'domain', '') or '').lower()
        if 'bilibili.com' in domain:
            name = getattr(c, 'name', '')
            value = getattr(c, 'value', '')
            if name and value is not None:
                pairs[name] = value
    if not pairs:
        return ''
    return '; '.join(f'{k}={v}' for k, v in pairs.items())


def _extract_csrf(cookie_str: str) -> str:
    m = re.search(r'(?:^|;\s*)bili_jct=([^;\s]+)', cookie_str)
    return m.group(1) if m else ''


def _resolve_api_host(cache: dict) -> str:
    now = time.time()
    cached_host = cache.get('api_host')
    if cached_host and now < cache.get('host_expire', 0):
        return cached_host

    host = DEFAULT_API_HOST
    info = _http_json(f'{HOMEPAGE_URL}/assets/home.txt', method='GET', timeout=HOME_CHECK_TIMEOUT)
    if isinstance(info, dict) and isinstance(info.get('home'), str) and info['home'].startswith(('http://', 'https://')):
        host = info['home'].rstrip('/')

    cache['api_host'] = host
    cache['host_expire'] = now + CACHE_TTL_SECONDS
    return host


def _prefer_non_pcdn(streams: list | None) -> None:
    if not isinstance(streams, list):
        return
    for item in streams:
        if not isinstance(item, dict):
            continue
        base_key = 'baseUrl' if 'baseUrl' in item else 'base_url'
        base = item.get(base_key) or ''
        if not base or not any(h in base for h in _PCDN_HINTS):
            continue
        backups = item.get('backupUrl') or item.get('backup_url') or []
        for alt in backups:
            if isinstance(alt, str) and alt and not any(h in alt for h in _PCDN_HINTS):
                item[base_key] = alt
                break


def _clean_dash_urls(play_info: dict) -> None:
    dash = play_info.get('dash')
    if not isinstance(dash, dict):
        return
    _prefer_non_pcdn(dash.get('video'))
    _prefer_non_pcdn(dash.get('audio'))
    dolby = dash.get('dolby')
    if isinstance(dolby, dict):
        _prefer_non_pcdn(dolby.get('audio'))
    flac = dash.get('flac')
    if isinstance(flac, dict) and isinstance(flac.get('audio'), dict):
        _prefer_non_pcdn([flac['audio']])


class BiliBiliVipProxyIE(BiliBiliIE, plugin_name='bili_vip_proxy'):
    def _real_extract(self, url):
        self._vip_ctx = {
            'url': url,
            'bvid': None,
            'aid': None,
            'cid': None,
            'proxied_cids': set(),
        }
        m_bv = _BVID_RE.search(url)
        if m_bv:
            self._vip_ctx['bvid'] = m_bv.group(1)
        m_av = _AID_RE.search(url)
        if m_av:
            self._vip_ctx['aid'] = m_av.group(1)
        return super()._real_extract(url)

    def _download_playinfo(self, bvid, cid, headers=None, query=None, fatal=True):
        ctx = getattr(self, '_vip_ctx', None)
        if isinstance(ctx, dict):
            if bvid:
                ctx['bvid'] = bvid
            if cid:
                ctx['cid'] = str(cid)
        return super()._download_playinfo(bvid, cid, headers=headers, query=query, fatal=fatal)

    def _get_proxy_cookie(self) -> str:
        for candidate in (_dedicated_cookie_file(),):
            cookie = _parse_cookie_file(candidate)
            if cookie and 'SESSDATA=' in cookie and 'bili_jct=' in cookie:
                return cookie
        jar_cookie = _cookie_from_jar(getattr(self, 'cookiejar', None))
        if jar_cookie and 'SESSDATA=' in jar_cookie and 'bili_jct=' in jar_cookie:
            return jar_cookie
        return _parse_cookie_file(_default_cookie_file())

    def _get_proxy_session(self) -> tuple[str, dict] | tuple[None, None]:
        cookie = self._get_proxy_cookie()
        if not cookie or 'SESSDATA=' not in cookie or 'bili_jct=' not in cookie:
            return None, None

        csrf = _extract_csrf(cookie)
        if not csrf:
            return None, None

        cache = _load_cache()
        api_host = _resolve_api_host(cache)
        now = time.time()

        cached_ui = cache.get('ui')
        if (
            isinstance(cached_ui, dict)
            and cached_ui.get('csrf') == csrf
            and now < cache.get('ui_expire', 0)
        ):
            if cached_ui.get('vip') == 1:
                return None, None
            return api_host, cached_ui

        nav = _http_json(
            'https://api.bilibili.com/x/web-interface/nav',
            method='GET',
            headers={
                'Referer': 'https://www.bilibili.com/',
                'Cookie': cookie,
            },
        )
        if not nav or nav.get('code') != 0:
            return None, None
        ndata = nav.get('data') or {}
        if not ndata.get('isLogin'):
            return None, None

        vip_flag = 0 if ndata.get('vipStatus', 0) == 0 else 1
        money = int(float(ndata.get('money') or 0))
        if money < 1:
            money = 0
        level = (ndata.get('level_info') or {}).get('current_level') or 0

        ui = {
            'ua': DEFAULT_UA,
            'mid': str(ndata.get('mid', '')),
            'vip': vip_flag,
            'level': level,
            'money': money,
            'cookie': cookie,
            'csrf': csrf,
            'region': ndata.get('ip_region') or '',
            'name': ndata.get('uname') or '',
            'face': ndata.get('face') or '',
        }

        if vip_flag == 1:
            cache['ui'] = ui
            cache['ui_expire'] = now + CACHE_TTL_SECONDS
            _save_cache(cache)
            return None, None

        reg = _http_json(f'{api_host}/api/bzusta', method='POST', payload={'ui': ui})
        if not reg or reg.get('code') != 0:
            msg = (reg or {}).get('message', '無法連線')
            self.report_warning(f'[bili_vip_proxy] 外部解析伺服器註冊失敗 ({msg})，維持預設畫質')
            return None, None

        if reg.get('version') and reg.get('version') != SCRIPT_VERSION:
            self.to_screen(f'[bili_vip_proxy] 伺服器版本已更新為 {reg["version"]}')

        cache['ui'] = ui
        cache['ui_expire'] = now + CACHE_TTL_SECONDS
        _save_cache(cache)
        return api_host, ui

    def _infer_cid(self, play_info: dict) -> str | None:
        ctx = getattr(self, '_vip_ctx', None)
        if isinstance(ctx, dict) and ctx.get('cid'):
            return ctx['cid']
        dash = play_info.get('dash') or {}
        for stream in (dash.get('video') or []) + (dash.get('audio') or []):
            u = stream.get('baseUrl') or stream.get('base_url') or ''
            m = _CID_URL_RE.search(u)
            if m:
                return m.group(1)
        return None

    def extract_formats(self, play_info):
        if not isinstance(play_info, dict):
            return super().extract_formats(play_info)

        # Fast-path: skip proxy if video has no >1080P or we already have the highest quality
        accept_q = [q for q in (play_info.get('accept_quality') or []) if isinstance(q, int)]
        max_avail = max(accept_q) if accept_q else 0
        dash_videos = (play_info.get('dash') or {}).get('video') or []
        max_got = max((v.get('id') or 0 for v in dash_videos if isinstance(v, dict)), default=0)

        if max_avail <= 80 or max_got >= max_avail:
            _clean_dash_urls(play_info)
            return super().extract_formats(play_info)

        ctx = getattr(self, '_vip_ctx', None) or {}
        bvid = ctx.get('bvid')
        aid = ctx.get('aid')
        cid = self._infer_cid(play_info)
        proxied = ctx.get('proxied_cids')

        if (bvid or aid) and cid and (not isinstance(proxied, set) or cid not in proxied):
            if isinstance(proxied, set):
                proxied.add(cid)

            api_host, ui = self._get_proxy_session()
            if api_host and ui:
                id_param = f'bvid={bvid}' if bvid else f'avid={aid}'
                if bvid and aid:
                    id_param = f'avid={aid}&bvid={bvid}'
                play_api = (
                    f'https://api.bilibili.com/x/player/wbi/playurl'
                    f'?{id_param}&cid={cid}&qn=127&fnver=0&fnval=4048&fourk=1'
                )
                self.to_screen(f'[bili_vip_proxy] 偵測到高於 1080P 畫質 (上限代碼 {max_avail})，正在請求外部解析...')
                res = _http_json(
                    f'{api_host}/api/bzview2',
                    method='POST',
                    payload={'ui': ui, 'url': play_api},
                )
                if isinstance(res, dict) and res.get('code') == 0 and isinstance(res.get('data'), dict) and res['data'].get('dash'):
                    vip_data = res['data']
                    _clean_dash_urls(vip_data)
                    return super().extract_formats(vip_data)
                if isinstance(res, dict) and res.get('code') == 9:
                    self.report_warning('[bili_vip_proxy] 外部解析次數已達上限，維持預設畫質')
                else:
                    self.report_warning('[bili_vip_proxy] 外部解析未取得高畫質片源，維持預設畫質')

        _clean_dash_urls(play_info)
        return super().extract_formats(play_info)
