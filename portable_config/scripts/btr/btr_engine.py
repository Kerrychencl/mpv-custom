# Bilibili Thread Ripper (BTR) Engine for MPV
# High-concurrency chunk streaming proxy and CDN mirror optimizer
import collections
import http.client
import http.server
import json
import os
import queue
import re
import socketserver
import ssl
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor, as_completed

MAINLAND_HOSTS = [
    "upos-sz-mirrorali.bilivideo.com",
    "upos-sz-mirrorcos.bilivideo.com",
    "upos-sz-mirrorhw.bilivideo.com",
    "upos-sz-mirrorbos.bilivideo.com",
    "upos-sz-mirror08c.bilivideo.com",
    "upos-sz-mirrorbd.bilivideo.com",
    "upos-sz-mirror14b.bilivideo.com",
    "upos-sz-estgoss.bilivideo.com",
    "upos-sz-mirrorcoso1.bilivideo.com",
]
OVERSEAS_HOSTS = [
    "upos-sz-mirroraliov.bilivideo.com",
    "upos-sz-mirrorcosov.bilivideo.com",
    "cn-hk-eq-01-03.bilivideo.com",
    "cn-hk-eq-01-01.bilivideo.com",
    "upos-hz-mirrorakam.akamaized.net",
]
LIVE_HOSTS = [
    "d1--cn-gotcha204.bilivideo.com",
    "d1--cn-gotcha208.bilivideo.com",
    "d1--ov-gotcha208.bilivideo.com",
    "d1--ov-gotcha208b.bilivideo.com",
]
ALLOWED_DOMAINS = (
    "bilivideo.com", "bilivideo.cn", "bilivideo.net", "akamaized.net",
    "bilibili.com", "hdslb.com", "szbdyd.com", "xycdn.com",
    "mountaintoys.cn", "nexusedgeio.com", "ahdohpiechei.com",
    "smtcdns.net", "smtcdns.com",
)
PROXY_WRAP_RE = re.compile(r"^(https?:)//[\w.-]+\.smtcdns\.(?:net|com)/([\w-]+\.bilivideo\.(?:com|cn|net))(/.*)$", re.I)
P2P_HOST_RE = re.compile(r"(?:^|\.)(?:mcdn\.bilivideo\.(?:com|cn|net)|szbdyd\.com|mountaintoys\.cn|nexusedgeio\.com|ahdohpiechei\.com)$", re.I)
DEFAULT_HEADERS = {
    "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36",
    "Referer": "https://www.bilibili.com",
    "Origin": "https://www.bilibili.com",
}
CLIENT_DROP_ERRS = (ConnectionResetError, BrokenPipeError, ConnectionAbortedError, OSError)

def is_allowed_upstream_url(url: str) -> bool:
    try:
        p = urllib.parse.urlparse(url)
        host = (p.hostname or "").lower()
        return p.scheme in ("http", "https") and bool(host) and any(host == d or host.endswith("." + d) for d in ALLOWED_DOMAINS)
    except Exception:
        return False

class HTTPConnectionPool:
    def __init__(self, maxsize_per_host=32, timeout=3.5):
        self.maxsize, self.timeout = maxsize_per_host, timeout
        self.pools, self.lock = {}, threading.Lock()
        self.ssl_context = ssl.create_default_context()

    def get_connection(self, scheme: str, host: str, port: int = None, timeout: float = None):
        port = port or (443 if scheme == "https" else 80)
        req_timeout = self.timeout if timeout is None else timeout
        key = (scheme, host, port)
        with self.lock:
            q = self.pools.setdefault(key, queue.LifoQueue(maxsize=self.maxsize))
        try:
            conn = q.get_nowait()
        except queue.Empty:
            conn = (http.client.HTTPSConnection(host, port, timeout=req_timeout, context=self.ssl_context)
                    if scheme == "https" else http.client.HTTPConnection(host, port, timeout=req_timeout))
        conn.timeout = req_timeout
        if conn.sock is not None:
            try:
                conn.sock.settimeout(req_timeout)
            except Exception:
                pass
        return conn, key

    def release_connection(self, key, conn, close=False):
        if not close:
            with self.lock:
                q = self.pools.get(key)
            if q is not None:
                try:
                    q.put_nowait(conn)
                    return
                except queue.Full:
                    pass
        try:
            conn.close()
        except Exception:
            pass

http_pool = HTTPConnectionPool(maxsize_per_host=32, timeout=3.5)
probe_cache, probe_cache_lock = {}, threading.Lock()
FILE_INFO_CACHE_TTL, FILE_INFO_CACHE_MAX_ENTRIES = 600.0, 128
file_info_cache, file_info_cache_lock = collections.OrderedDict(), threading.Lock()
HEADER_CACHE_MAX_ENTRIES, HEADER_CACHE_BYTES = 16, 256 * 1024
header_cache, header_cache_lock = collections.OrderedDict(), threading.Lock()

def get_cached_header(url: str):
    try:
        key = urllib.parse.urlparse(url).path
    except Exception:
        key = url
    with header_cache_lock:
        entry = header_cache.get(key)
        if entry:
            if time.time() - entry["ts"] < FILE_INFO_CACHE_TTL:
                header_cache.move_to_end(key)
                return entry["data"]
            del header_cache[key]
    return None

def put_cached_header(url: str, data: bytes):
    if not data or len(data) > HEADER_CACHE_BYTES:
        return
    try:
        key = urllib.parse.urlparse(url).path
    except Exception:
        key = url
    with header_cache_lock:
        if len(header_cache) >= HEADER_CACHE_MAX_ENTRIES:
            header_cache.popitem(last=False)
        header_cache[key] = {"data": data, "ts": time.time()}

class ByteRangeCache:
    """Thread-safe non-overlapping LRU byte-range cache (up to 256 MB) for fast seek-back recovery."""
    def __init__(self, limit_bytes: int = 256 * 1024 * 1024):
        self.limit = max(0, int(limit_bytes))
        self.lock = threading.Lock()
        self.files = {}  # key -> {"total": int, "pieces": list of [start, end, bytes, used]}
        self.size = 0
        self.clock = 0

    def _drop_locked(self, key):
        f = self.files.pop(key, None)
        if f:
            for p in f["pieces"]:
                self.size -= len(p[2])

    def _evict_locked(self):
        while self.size > self.limit and self.files:
            oldest_tick, owner_key, oldest_idx = None, None, -1
            for k, f in self.files.items():
                for idx, p in enumerate(f["pieces"]):
                    if oldest_tick is None or p[3] < oldest_tick:
                        oldest_tick, owner_key, oldest_idx = p[3], k, idx
            if owner_key is None:
                return
            pieces = self.files[owner_key]["pieces"]
            removed = pieces.pop(oldest_idx)
            self.size -= len(removed[2])
            if not pieces:
                self.files.pop(owner_key, None)

    def get(self, key: str, start: int, end: int):
        need = end - start + 1
        if self.limit <= 0 or end < start or need > self.limit:
            return None
        with self.lock:
            f = self.files.get(key)
            if not f or end >= f["total"]:
                return None
            slices, at = [], start
            for p in f["pieces"]:
                if p[1] < at:
                    continue
                if p[0] > at:
                    return None
                to = min(p[1], end)
                slices.append((p, at, to))
                at = to + 1
                if at > end:
                    break
            if at <= end:
                return None
            out = bytearray(need)
            self.clock += 1
            for p, s, e in slices:
                out[s - start : e - start + 1] = p[2][s - p[0] : e - p[0] + 1]
                p[3] = self.clock
            return bytes(out)

    def put(self, key: str, start: int, data: bytes, total: int):
        n = len(data)
        if self.limit <= 0 or n == 0 or n > self.limit or total <= 0 or (start + n - 1) >= total:
            return
        end = start + n - 1
        with self.lock:
            f = self.files.get(key)
            if f and f["total"] != total:
                self._drop_locked(key)
                f = None
            if not f:
                f = {"total": total, "pieces": []}
                self.files[key] = f
            self.clock += 1
            gaps, at = [], start
            for p in f["pieces"]:
                if p[1] < at:
                    continue
                if p[0] > end:
                    break
                if p[0] > at:
                    gaps.append((at, p[0] - 1))
                at = max(at, p[1] + 1)
                if at > end:
                    break
            if at <= end:
                gaps.append((at, end))
            if not gaps:
                return
            for gs, ge in gaps:
                seg = data[gs - start : ge - start + 1]
                f["pieces"].append([gs, ge, seg, self.clock])
                self.size += len(seg)
            f["pieces"].sort(key=lambda x: x[0])
            self._evict_locked()

range_cache = ByteRangeCache()

def address_of(url: str) -> str:
    try:
        p = urllib.parse.urlparse(url)
        return (p.path or "") + (f"?{p.query}" if p.query else "")
    except Exception:
        return url or ""

class NodeHealthTracker:
    def __init__(self):
        self.lock = threading.Lock()
        self.hosts = {h: self._default_entry() for h in MAINLAND_HOSTS + OVERSEAS_HOSTS + LIVE_HOSTS}
        self.good_nodes = set()
        self.good_addresses = collections.OrderedDict()

    @staticmethod
    def _default_entry(latency_ms=150.0, speed_mbps=20.0, fail_count=0, cooldown=0.0, probed=False):
        return {
            "ewma_latency_ms": latency_ms, "ewma_speed_mbps": speed_mbps,
            "fail_count": fail_count, "cooldown_until": cooldown, "probed": probed,
        }

    def is_healthy(self, host: str) -> bool:
        with self.lock:
            info = self.hosts.get(host)
            return True if not info else time.time() >= info.get("cooldown_until", 0.0)

    def record_probe(self, host: str, latency_ms: float):
        with self.lock:
            info = self.hosts.get(host)
            if not info:
                self.hosts[host] = self._default_entry(latency_ms=latency_ms, probed=True)
                return
            info["fail_count"], info["cooldown_until"] = 0, 0.0
            if not info.get("probed") or info["ewma_latency_ms"] >= 9000.0:
                info["ewma_latency_ms"] = latency_ms
            else:
                info["ewma_latency_ms"] = 0.5 * latency_ms + 0.5 * info["ewma_latency_ms"]
            info["probed"] = True

    def record_probe_failure(self, host: str):
        with self.lock:
            now = time.time()
            info = self.hosts.get(host)
            if not info:
                self.hosts[host] = self._default_entry(latency_ms=9999.0, speed_mbps=1.0, fail_count=2, cooldown=now + 60.0, probed=True)
                return
            info["fail_count"] = max(info["fail_count"] + 1, 2)
            info["ewma_latency_ms"], info["cooldown_until"], info["probed"] = 9999.0, now + 60.0, True

    def record_success(self, host: str, latency_ms: float = None, speed_mbps: float = None, url: str = None):
        with self.lock:
            info = self.hosts.get(host)
            if not info:
                info = self._default_entry(latency_ms=latency_ms or 150.0, speed_mbps=speed_mbps or 20.0, probed=True)
                self.hosts[host] = info
            info["fail_count"], info["cooldown_until"] = 0, 0.0
            self.good_nodes.add(host)
            if url:
                addr = address_of(url)
                self.good_addresses[addr] = True
                self.good_addresses.move_to_end(addr)
                while len(self.good_addresses) > 64:
                    self.good_addresses.popitem(last=False)
            if latency_ms is not None and latency_ms > 0:
                info["ewma_latency_ms"] = (latency_ms if (not info.get("probed") or info["ewma_latency_ms"] >= 9000.0)
                                           else 0.3 * latency_ms + 0.7 * info["ewma_latency_ms"])
            if speed_mbps is not None and speed_mbps > 0:
                info["ewma_speed_mbps"] = 0.3 * speed_mbps + 0.7 * info["ewma_speed_mbps"]
            info["probed"] = True

    def record_failure(self, host: str, status_code: int = None, url: str = None):
        with self.lock:
            if status_code is not None and 400 <= status_code < 500:
                addr = address_of(url) if url else ""
                if host in self.good_nodes and (not addr or addr not in self.good_addresses):
                    return
            info = self.hosts.get(host)
            if not info:
                self.hosts[host] = self._default_entry(latency_ms=500.0, speed_mbps=5.0, fail_count=1)
                return
            info["fail_count"] += 1
            info["ewma_latency_ms"] = max(info["ewma_latency_ms"] * 1.5, 500.0)
            if info["fail_count"] >= 2:
                info["cooldown_until"] = time.time() + 60.0

    def record_hedge_loser(self, host: str, latency_ms: float = None):
        with self.lock:
            info = self.hosts.get(host)
            if not info:
                self.hosts[host] = self._default_entry(latency_ms=latency_ms or 300.0, speed_mbps=15.0)
                return
            if latency_ms is not None and latency_ms > 0:
                info["ewma_latency_ms"] = 0.3 * latency_ms + 0.7 * info["ewma_latency_ms"]
            else:
                info["ewma_latency_ms"] *= 1.15

    def select_healthy_hosts(self, target_host: str, cdn_mode: str = "mainland", count: int = 4) -> list:
        with self.lock:
            now = time.time()
            if cdn_mode == "auto" and not target_host:
                pool = OVERSEAS_HOSTS + MAINLAND_HOSTS
            elif (target_host and target_host in OVERSEAS_HOSTS) or cdn_mode == "overseas":
                pool = OVERSEAS_HOSTS + MAINLAND_HOSTS[:2]
            elif (target_host and target_host in LIVE_HOSTS) or cdn_mode == "live":
                pool = LIVE_HOSTS
            else:
                pool = MAINLAND_HOSTS + OVERSEAS_HOSTS[:2]

            candidates = list(dict.fromkeys(([target_host] if target_host else []) + pool))
            healthy = [h for h in candidates if now >= self.hosts.get(h, {}).get("cooldown_until", 0.0)] or candidates
            sort_key = lambda h: (0 if self.hosts.get(h, {}).get("probed") else 1, self.hosts.get(h, {}).get("ewma_latency_ms", 999.0))
            if target_host and cdn_mode != "auto" and target_host in healthy and now >= self.hosts.get(target_host, {}).get("cooldown_until", 0.0):
                rest = sorted((h for h in healthy if h != target_host), key=sort_key)
                return ([target_host] + rest)[:count]
            return sorted(healthy, key=sort_key)[:count]

    def get_healthy_hosts_list(self) -> list:
        with self.lock:
            now = time.time()
            return sorted(
                (h for h, info in self.hosts.items() if now >= info.get("cooldown_until", 0.0)),
                key=lambda h: self.hosts[h].get("ewma_latency_ms", 999.0),
            )

health_tracker = NodeHealthTracker()

class DynamicThreadController:
    def __init__(self, requested_threads: int, auto_threads: bool = True, is_audio: bool = False):
        self.requested_threads, self.is_audio = requested_threads, is_audio
        self.auto_threads = auto_threads and not is_audio
        if is_audio:
            self.current_concurrency = self.max_concurrency = min(requested_threads, 4)
        elif self.auto_threads:
            self.max_concurrency = min(requested_threads, 24)
            self.current_concurrency = min(4, self.max_concurrency)
        else:
            self.current_concurrency = self.max_concurrency = requested_threads
        self.lock = threading.Lock()
        self.metrics_window = collections.deque(maxlen=10)
        self.completed_chunks = 0

    def record_chunk(self, ttfb: float, is_error: bool):
        if not self.auto_threads:
            return
        with self.lock:
            self.metrics_window.append((ttfb, is_error))
            self.completed_chunks += 1
            min_c = min(4, self.max_concurrency)
            if is_error:
                self.current_concurrency = max(min_c, self.current_concurrency // 2)
                return
            if self.completed_chunks % 2 == 0 and self.metrics_window:
                has_err = any(e for _, e in self.metrics_window)
                avg_ttfb = sum(t for t, _ in self.metrics_window) / len(self.metrics_window)
                if avg_ttfb < 0.8 and not has_err:
                    self.current_concurrency = min(self.max_concurrency, self.current_concurrency + 2)
                elif avg_ttfb > 1.8 or has_err:
                    self.current_concurrency = max(min_c, self.current_concurrency // 2)

    def get_concurrency(self) -> int:
        with self.lock:
            return self.current_concurrency

class EngineStats:
    def __init__(self):
        self.lock = threading.Lock()
        self.active_threads, self.target_concurrency, self.auto_threads = 0, 4, True
        self.speed_history = collections.deque(maxlen=60)

    def inc_active_threads(self):
        with self.lock:
            self.active_threads += 1

    def dec_active_threads(self):
        with self.lock:
            self.active_threads = max(0, self.active_threads - 1)

    def set_target_concurrency(self, val: int):
        with self.lock:
            self.target_concurrency = val

    def set_auto_threads(self, val: bool):
        with self.lock:
            self.auto_threads = val

    def record_bytes(self, nbytes: int):
        with self.lock:
            self.speed_history.append((time.time(), nbytes))

    def get_speed_mbps(self) -> float:
        now = time.time()
        with self.lock:
            while self.speed_history and now - self.speed_history[0][0] > 3.0:
                self.speed_history.popleft()
            if not self.speed_history:
                return 0.0
            total = sum(b for _, b in self.speed_history)
            return round((total * 8.0) / (max(0.5, now - self.speed_history[0][0]) * 1e6), 2)

    def get_status(self, healthy_nodes: list) -> dict:
        with self.lock:
            active, target_c, auto_t = self.active_threads, self.target_concurrency, self.auto_threads
        return {
            "active_threads": active, "target_concurrency": target_c,
            "speed_mbps": self.get_speed_mbps(), "healthy_nodes": healthy_nodes, "auto_threads": auto_t,
        }

engine_stats = EngineStats()

def get_adaptive_chunk_size(c_idx: int) -> int:
    return 256 * 1024 if c_idx < 4 else (512 * 1024 if c_idx < 12 else 1024 * 1024)

def is_live_url(url: str) -> bool:
    try:
        p = urllib.parse.urlparse(url)
        host, path = (p.hostname or "").lower(), p.path.lower()
        return ("live-bvc" in host or "gotcha" in host or "/live" in path or "live.bilibili.com" in host
                or ("mcdn" in host and ("/live" in path or "bvc" in path)))
    except Exception:
        return False

def unwrap_proxy_url(url: str) -> str:
    m = PROXY_WRAP_RE.match(url or "")
    return f"{m.group(1)}//{m.group(2)}{m.group(3)}" if m else url

def is_p2p_host(host: str) -> bool:
    h = (host or "").lower()
    if not h:
        return False
    return bool(P2P_HOST_RE.search(h)) or ("302" in h.split(".", 1)[0])

def is_relay_url(url: str) -> bool:
    try:
        p = urllib.parse.urlparse(url)
        if is_p2p_host(p.hostname or "") or p.path.startswith('/v1/resource/'):
            return True
        return urllib.parse.parse_qs(p.query).get('os', [''])[0].lower() == 'mcdn'
    except Exception:
        return False

def swap_node(raw_url: str, target_host: str) -> str:
    if not raw_url:
        return raw_url
    raw_url = unwrap_proxy_url(raw_url)
    try:
        p = urllib.parse.urlparse(raw_url)
        if p.hostname in ("127.0.0.1", "localhost"):
            return raw_url
        if is_live_url(raw_url):
            live_host = target_host if target_host in LIVE_HOSTS else LIVE_HOSTS[0]
            qs = {k: v for k, v in urllib.parse.parse_qs(p.query).items() if k not in ("os", "p2p_type", "backup_url", "p2p")}
            return urllib.parse.urlunparse(("https", live_host, p.path, p.params, urllib.parse.urlencode(qs, doseq=True), p.fragment))
        if not target_host or is_relay_url(raw_url):
            return raw_url
        if "akamaized.net" in target_host.lower() and "hdnts=" not in raw_url:
            target_host = OVERSEAS_HOSTS[0]
        clean_host = target_host.lower().split(":", 1)[0]
        return urllib.parse.urlunparse((p.scheme or "https", clean_host, p.path, p.params, p.query, p.fragment))
    except Exception:
        return raw_url

def probe_node(host: str, timeout: float = 1.2) -> dict:
    t0, status, latency = time.perf_counter(), "error", 9999.0
    try:
        with urllib.request.urlopen(urllib.request.Request(f"https://{host}/", headers=DEFAULT_HEADERS), timeout=timeout):
            latency, status = (time.perf_counter() - t0) * 1000.0, "ok"
    except urllib.error.HTTPError as e:
        latency = (time.perf_counter() - t0) * 1000.0
        status = "ok" if (e.code in (200, 403, 404, 405, 959) or e.code < 500) else f"http_{e.code}"
    except Exception as e:
        status = f"error: {type(e).__name__}"
    if status == "ok":
        health_tracker.record_probe(host, latency)
    else:
        health_tracker.record_probe_failure(host)
    return {"host": host, "latency_ms": round(latency, 1), "status": status}

def _run_probes(hosts, timeout=1.2):
    results = []
    with ThreadPoolExecutor(max_workers=max(1, len(hosts))) as pool:
        for f in as_completed(pool.submit(probe_node, h, timeout) for h in hosts):
            try:
                res = f.result()
                results.append(res)
                with probe_cache_lock:
                    probe_cache[res["host"]] = {"latency_ms": res["latency_ms"], "status": res["status"], "ts": time.time()}
            except Exception:
                pass
    return results

def prewarm_probe():
    try:
        _run_probes(OVERSEAS_HOSTS[:4] + MAINLAND_HOSTS[:3], 1.2)
    except Exception:
        pass

def resolve_host_from_mode(cdn_mode: str) -> str:
    mode = cdn_mode.split(',')[0].split(';')[0].strip()
    if mode == "auto":
        healthy = health_tracker.select_healthy_hosts("", "auto", count=1)
        return healthy[0] if healthy else OVERSEAS_HOSTS[0]
    if mode in MAINLAND_HOSTS or mode in OVERSEAS_HOSTS:
        return mode
    return OVERSEAS_HOSTS[0] if mode == "overseas" else MAINLAND_HOSTS[0]

def probe_upstream_metadata(target_url: str, target_host: str, cdn_mode: str = "auto"):
    try:
        cache_key = urllib.parse.urlparse(target_url).path
    except Exception:
        cache_key = target_url
    with file_info_cache_lock:
        entry = file_info_cache.get(cache_key)
        if entry:
            if time.time() - entry["ts"] < FILE_INFO_CACHE_TTL:
                file_info_cache.move_to_end(cache_key)
                return {"total_size": entry["total_size"], "content_type": entry["content_type"]}
            del file_info_cache[cache_key]

    clean_mode = cdn_mode.split(',')[0].split(';')[0].strip()
    candidates = health_tracker.select_healthy_hosts("" if clean_mode == "auto" else target_host, clean_mode, count=4)
    done = threading.Event()
    total_size, content_type = None, "video/mp4"

    def probe_one(host):
        if done.is_set():
            return None, None
        req = urllib.request.Request(swap_node(target_url, host), headers={**DEFAULT_HEADERS, "Range": "bytes=0-0"})
        t0 = time.perf_counter()
        err_status = None
        try:
            with urllib.request.urlopen(req, timeout=1.8) as resp:
                ct = resp.headers.get("Content-Type", "video/mp4")
                m = re.match(r"bytes\s+\d+-\d+/(\d+)", resp.headers.get("Content-Range") or "")
                if m:
                    health_tracker.record_success(host, latency_ms=(time.perf_counter() - t0) * 1000.0, url=target_url)
                    return int(m.group(1)), ct
        except urllib.error.HTTPError as e:
            err_status = e.code
        except Exception:
            pass
        if not done.is_set():
            health_tracker.record_failure(host, status_code=err_status, url=target_url)
        return None, None

    first = candidates[:2]
    if len(first) > 1:
        pool = ThreadPoolExecutor(max_workers=len(first))
        try:
            for f in as_completed(pool.submit(probe_one, h) for h in first):
                ts, ct = f.result()
                if ts is not None:
                    total_size, content_type = ts, ct
                    done.set()
                    break
        finally:
            pool.shutdown(wait=False, cancel_futures=True)
    elif first:
        ts, ct = probe_one(first[0])
        if ts is not None:
            total_size, content_type = ts, ct

    if total_size is None:
        for host in candidates[2:]:
            ts, ct = probe_one(host)
            if ts is not None:
                total_size, content_type = ts, ct
                break

    if total_size is not None:
        with file_info_cache_lock:
            if len(file_info_cache) >= FILE_INFO_CACHE_MAX_ENTRIES:
                file_info_cache.popitem(last=False)
            file_info_cache[cache_key] = {"total_size": total_size, "content_type": content_type, "ts": time.time()}
        return {"total_size": total_size, "content_type": content_type}
    return None

def open_pooled_range(url: str, range_hdr: str, timeout: float = None, retry_stale: bool = False, abort_fn=None):
    """Send a pooled HTTP Range GET following up to 3 whitelisted redirects.
    Returns (conn, pool_key, resp, t_req_start, ttfb) or (None, None, None, 0.0, None)."""
    cur_url = url
    for _ in range(3):
        if abort_fn and abort_fn():
            return None, None, None, 0.0, None
        p = urllib.parse.urlparse(cur_url)
        pq = (p.path or "/") + (f"?{p.query}" if p.query else "")
        hdrs = {**DEFAULT_HEADERS, "Range": range_hdr, "Connection": "keep-alive"}
        conn, key = http_pool.get_connection(p.scheme or "https", p.hostname, p.port, timeout=timeout)
        t0 = time.perf_counter()
        try:
            try:
                conn.request("GET", pq, headers=hdrs)
                resp = conn.getresponse()
            except (http.client.RemoteDisconnected, http.client.BadStatusLine, ConnectionResetError, BrokenPipeError):
                if not retry_stale:
                    raise
                http_pool.release_connection(key, conn, close=True)
                conn, key = http_pool.get_connection(p.scheme or "https", p.hostname, p.port, timeout=timeout)
                t0 = time.perf_counter()
                conn.request("GET", pq, headers=hdrs)
                resp = conn.getresponse()
            ttfb = time.perf_counter() - t0
            if resp.status in (301, 302, 307, 308):
                loc = resp.getheader("Location") or (resp.headers.get("Location") if resp.headers else None)
                try:
                    resp.read()
                    drained = True
                except Exception:
                    drained = False
                http_pool.release_connection(key, conn, close=not drained)
                if loc:
                    nxt = urllib.parse.urljoin(cur_url, loc)
                    if is_allowed_upstream_url(nxt):
                        cur_url = nxt
                        continue
                return None, None, None, t0, ttfb
            return conn, key, resp, t0, ttfb
        except Exception:
            http_pool.release_connection(key, conn, close=True)
            return None, None, None, t0, None
    return None, None, None, 0.0, None

class BTRStreamingHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format, *args):
        if os.environ.get("BTR_DEBUG") == "1":
            sys.stderr.write(f"[btr_engine] {format % args}\n")

    def _send_body(self, code: int, body: bytes, content_type: str):
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _validate_stream_url(self, query):
        raw_urls = query.get("url", [])
        if not raw_urls:
            self.send_response(400); self.end_headers()
            return None
        if not is_allowed_upstream_url(raw_urls[0]):
            self.send_response(403); self.end_headers()
            return None
        return raw_urls[0]

    def do_HEAD(self):
        parsed = urllib.parse.urlparse(self.path)
        path, query = parsed.path, urllib.parse.parse_qs(parsed.query)
        if path == "/ping":
            self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers()
        elif path == "/status":
            self.send_response(200); self.send_header("Content-Type", "application/json; charset=utf-8"); self.end_headers()
        elif path == "/stream":
            target_url = self._validate_stream_url(query)
            if not target_url:
                return
            cdn_mode = query.get("cdn", ["mainland"])[0]
            meta = probe_upstream_metadata(target_url, resolve_host_from_mode(cdn_mode), cdn_mode)
            self.send_response(200)
            if meta:
                self.send_header("Content-Type", meta["content_type"])
                self.send_header("Content-Length", str(meta["total_size"]))
            self.send_header("Accept-Ranges", "bytes")
            self.end_headers()
        else:
            self.send_response(404); self.end_headers()

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        path, query = parsed.path, urllib.parse.parse_qs(parsed.query)
        if path == "/shutdown":
            self._send_body(200, b"OK", "text/plain")
            threading.Thread(target=self.server.shutdown, daemon=True).start()
        elif path == "/ping":
            self._send_body(200, b"OK", "text/plain")
        elif path == "/status":
            data = json.dumps(engine_stats.get_status(health_tracker.get_healthy_hosts_list()), ensure_ascii=False).encode("utf-8")
            self._send_body(200, data, "application/json; charset=utf-8")
        elif path == "/probe":
            allowed = set(MAINLAND_HOSTS + OVERSEAS_HOSTS + LIVE_HOSTS)
            raw = query.get("hosts", [])
            hosts = [h.strip() for h in raw[0].split(",") if h.strip() in allowed] if raw else []
            results = _run_probes(hosts or (MAINLAND_HOSTS + OVERSEAS_HOSTS), 1.2)
            results.sort(key=lambda x: (0 if x["status"] == "ok" else 1, x["latency_ms"]))
            self._send_body(200, json.dumps(results, ensure_ascii=False).encode("utf-8"), "application/json; charset=utf-8")
        elif path == "/stream":
            self.handle_stream(query)
        else:
            self.send_response(404); self.end_headers()

    def handle_stream(self, query):
        target_url = self._validate_stream_url(query)
        if not target_url:
            return
        cdn_mode = query.get("cdn", ["mainland"])[0]
        target_host = resolve_host_from_mode(cdn_mode)
        qget = lambda k, d: query.get(k, [d])[0].split(',')[0].split(';')[0].strip()
        try:
            threads = max(1, min(64, int(qget("threads", "32"))))
        except Exception:
            threads = 32
        auto_threads = qget("auto_threads", "1").lower() not in ("0", "false", "no", "off")
        is_thumb = qget("thumb", "0") == "1" or threads <= 1

        range_header = self.headers.get("Range")
        req_start, req_end, has_range = 0, None, False
        if range_header:
            m = re.match(r"bytes=(\d+)-(\d*)", range_header.strip())
            if m:
                has_range, req_start = True, int(m.group(1))
                if m.group(2):
                    req_end = int(m.group(2))

        meta = probe_upstream_metadata(target_url, target_host, cdn_mode)
        if not meta or not meta.get("total_size"):
            return self.stream_direct_passthrough(swap_node(target_url, target_host), range_header)

        total_size, content_type = meta["total_size"], meta["content_type"]
        if req_start >= total_size:
            try:
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{total_size}")
                self.send_header("Content-Length", "0")
                self.end_headers()
            except CLIENT_DROP_ERRS:
                pass
            return
        if req_end is None or req_end >= total_size:
            req_end = total_size - 1
        content_len = max(0, req_end - req_start + 1)

        try:
            self.send_response(206 if has_range else 200)
            if has_range:
                self.send_header("Content-Range", f"bytes {req_start}-{req_end}/{total_size}")
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(content_len))
            self.send_header("Accept-Ranges", "bytes")
            self.end_headers()
        except CLIENT_DROP_ERRS:
            return

        clean_mode = qget("cdn", "mainland")
        active_hosts = health_tracker.select_healthy_hosts("" if clean_mode == "auto" else target_host, clean_mode, count=4)
        is_audio_or_small = (total_size <= 20 * 1024 * 1024) or ("audio" in content_type.lower())
        if is_audio_or_small:
            threads = prefetch_window = min(threads, 4)
        else:
            prefetch_window = min(max(threads, 4), 32)

        range_cache_key = urllib.parse.urlparse(target_url).path or target_url

        # Small ranges / thumbnailer seeks bypass the chunk thread pool
        if content_len <= 256 * 1024 or is_thumb:
            can_cache_small = content_len <= 256 * 1024
            if can_cache_small:
                cached_small = range_cache.get(range_cache_key, req_start, req_end)
                if cached_small is not None:
                    try:
                        self.wfile.write(cached_small)
                        engine_stats.record_bytes(len(cached_small))
                    except CLIENT_DROP_ERRS:
                        self.close_connection = True
                    return
            for host in active_hosts[:3]:
                conn, key, resp, _, ttfb = open_pooled_range(swap_node(target_url, host), f"bytes={req_start}-{req_end}", timeout=2.0)
                if not resp:
                    health_tracker.record_failure(host, url=target_url)
                    continue
                bytes_sent = 0
                small_buf = bytearray() if can_cache_small else None
                try:
                    if resp.status in (200, 206):
                        while chunk := resp.read(64 * 1024):
                            self.wfile.write(chunk)
                            if small_buf is not None:
                                small_buf.extend(chunk)
                            bytes_sent += len(chunk)
                            engine_stats.record_bytes(len(chunk))
                        http_pool.release_connection(key, conn, close=False)
                        health_tracker.record_success(host, latency_ms=(ttfb or 0.0) * 1000.0, url=target_url)
                        if small_buf is not None and bytes_sent == content_len:
                            range_cache.put(range_cache_key, req_start, bytes(small_buf), total_size)
                        if bytes_sent < content_len:
                            self.close_connection = True
                        return
                    resp.read()
                except CLIENT_DROP_ERRS:
                    self.close_connection = True
                    http_pool.release_connection(key, conn, close=True)
                    return
                except Exception:
                    if bytes_sent > 0:
                        self.close_connection = True
                        http_pool.release_connection(key, conn, close=True)
                        return
                http_pool.release_connection(key, conn, close=True)
                health_tracker.record_failure(host, status_code=resp.status, url=target_url)
            self.close_connection = True
            return

        controller = DynamicThreadController(requested_threads=threads, auto_threads=auto_threads, is_audio=is_audio_or_small)
        engine_stats.set_auto_threads(controller.auto_threads)
        engine_stats.set_target_concurrency(controller.get_concurrency())

        chunks, cur, c_idx = [], req_start, 0
        while cur <= req_end:
            cend = min(cur + get_adaptive_chunk_size(c_idx) - 1, req_end)
            chunks.append((c_idx, cur, cend))
            cur, c_idx = cend + 1, c_idx + 1

        downloaded, completed, in_flight = {}, set(), {}
        active_tasks = next_to_submit = consumer_idx = 0
        # Instant 0ms header serve from RAM cache when reopening a stream (e.g. fast demuxer reset)
        if req_start == 0 and chunks:
            cached_hdr = get_cached_header(target_url)
            if cached_hdr and len(cached_hdr) == (chunks[0][2] - chunks[0][1] + 1):
                completed.add(0)
                downloaded[0] = cached_hdr
                next_to_submit = 1
        lock = threading.Lock()
        cond = threading.Condition(lock)
        stop = threading.Event()

        def next_batch():
            nonlocal next_to_submit, active_tasks
            batch, target_c = [], controller.get_concurrency()
            engine_stats.set_target_concurrency(target_c)
            while not stop.is_set() and next_to_submit < len(chunks):
                if (next_to_submit - consumer_idx) >= prefetch_window or active_tasks >= target_c:
                    break
                ci, cs, ce = chunks[next_to_submit]
                next_to_submit += 1
                active_tasks += 1
                in_flight[ci] = in_flight.get(ci, 0) + 1
                batch.append((ci, cs, ce))
            return batch

        def fetch_chunk(ci, cs, ce, preferred_host=None, is_hedged=False):
            stats_inc = False
            expected = ce - cs + 1
            abort_check = lambda: stop.is_set() or (ci in completed)
            try:
                with lock:
                    if abort_check():
                        return
                cached_chunk = range_cache.get(range_cache_key, cs, ce)
                if cached_chunk is not None:
                    with cond:
                        if ci not in completed:
                            completed.add(ci)
                            downloaded[ci] = cached_chunk
                            engine_stats.record_bytes(len(cached_chunk))
                            cond.notify_all()
                    return
                engine_stats.inc_active_threads()
                stats_inc = True
                if preferred_host:
                    hosts = [preferred_host] + [h for h in active_hosts if h != preferred_host]
                else:
                    idx0 = ci % len(active_hosts)
                    hosts = active_hosts[idx0:] + active_hosts[:idx0]

                for _ in range(2):
                    for host in hosts:
                        if abort_check():
                            return
                        conn, key, resp, t0, ttfb = open_pooled_range(swap_node(target_url, host), f"bytes={cs}-{ce}", retry_stale=True, abort_fn=abort_check)
                        if not resp:
                            if not abort_check():
                                health_tracker.record_failure(host, url=target_url)
                                controller.record_chunk(ttfb=3.5, is_error=True)
                            continue
                        try:
                            if resp.status == 206 or (resp.status == 200 and cs == 0 and (total_size <= 0 or expected >= total_size)):
                                buf = bytearray()
                                while not abort_check():
                                    piece = resp.read(128 * 1024)
                                    if not piece:
                                        break
                                    buf.extend(piece)
                                    engine_stats.record_bytes(len(piece))
                                    if len(buf) > expected:
                                        break
                                if stop.is_set():
                                    http_pool.release_connection(key, conn, close=True)
                                    return
                                if len(buf) == expected:
                                    http_pool.release_connection(key, conn, close=False)
                                    speed = (expected * 8.0) / (max(0.001, time.perf_counter() - t0) * 1e6)
                                    with cond:
                                        is_winner = ci not in completed
                                        if is_winner:
                                            completed.add(ci)
                                            data_bytes = bytes(buf)
                                            downloaded[ci] = data_bytes
                                            if ci == 0 and cs == 0 and len(data_bytes) <= HEADER_CACHE_BYTES:
                                                put_cached_header(target_url, data_bytes)
                                            cond.notify_all()
                                    if is_winner:
                                        range_cache.put(range_cache_key, cs, data_bytes, total_size)
                                        health_tracker.record_success(host, latency_ms=ttfb * 1000.0, speed_mbps=speed, url=target_url)
                                        controller.record_chunk(ttfb=ttfb, is_error=False)
                                    else:
                                        health_tracker.record_hedge_loser(host, latency_ms=ttfb * 1000.0)
                                    return
                            else:
                                try:
                                    resp.read()
                                except Exception:
                                    pass
                            http_pool.release_connection(key, conn, close=True)
                            if not abort_check():
                                health_tracker.record_failure(host, status_code=resp.status, url=target_url)
                                controller.record_chunk(ttfb=ttfb or 3.5, is_error=True)
                        except Exception:
                            http_pool.release_connection(key, conn, close=True)
                            if not abort_check():
                                health_tracker.record_failure(host, url=target_url)
                                controller.record_chunk(ttfb=3.5, is_error=True)
            finally:
                if stats_inc:
                    engine_stats.dec_active_threads()
                with cond:
                    nonlocal active_tasks
                    active_tasks -= 1
                    in_flight[ci] = in_flight.get(ci, 1) - 1
                    if in_flight[ci] <= 0:
                        in_flight.pop(ci, None)
                        if ci not in completed and ci not in downloaded:
                            downloaded[ci] = None
                            cond.notify_all()
                    batch = next_batch()
                for item in batch:
                    executor.submit(fetch_chunk, *item)

        max_workers = min(threads, 4) if is_audio_or_small else (min(threads, 24) if controller.auto_threads else threads)
        executor = ThreadPoolExecutor(max_workers=max(4, max_workers))
        with cond:
            init_batch = next_batch()
        for item in init_batch:
            executor.submit(fetch_chunk, *item)

        stream_complete = False
        try:
            for ci, cs, ce in chunks:
                with cond:
                    consumer_idx = ci
                    batch = next_batch()
                for item in batch:
                    executor.submit(fetch_chunk, *item)

                threshold, wait_start, hedged = (0.8 if ci < 4 else 1.5), time.perf_counter(), False
                with cond:
                    while ci not in downloaded and not stop.is_set():
                        elapsed = time.perf_counter() - wait_start
                        cond.wait(timeout=max(0.01, threshold - elapsed) if not hedged else 0.1)
                        if ci in downloaded or stop.is_set():
                            break
                        if not hedged and (time.perf_counter() - wait_start) >= threshold:
                            hedged = True
                            primary = active_hosts[ci % len(active_hosts)]
                            backup = next((h for h in active_hosts if h != primary), None) or \
                                     next((h for h in health_tracker.get_healthy_hosts_list() if h != primary), primary)
                            active_tasks += 1
                            in_flight[ci] = in_flight.get(ci, 0) + 1
                            executor.submit(fetch_chunk, ci, cs, ce, backup, True)
                    if stop.is_set():
                        break
                    chunk_data = downloaded.pop(ci, None)

                if chunk_data is None:
                    break
                self.wfile.write(chunk_data)
                with cond:
                    batch = next_batch()
                for item in batch:
                    executor.submit(fetch_chunk, *item)
            else:
                stream_complete = True
        except CLIENT_DROP_ERRS:
            pass
        finally:
            if not stream_complete:
                self.close_connection = True
            stop.set()
            with cond:
                cond.notify_all()
            executor.shutdown(wait=False, cancel_futures=True)

    def stream_direct_passthrough(self, stream_url, range_header):
        headers = {**DEFAULT_HEADERS, **({"Range": range_header} if range_header else {})}
        headers_sent = False
        stream_complete = False
        try:
            with urllib.request.urlopen(urllib.request.Request(stream_url, headers=headers), timeout=8) as resp:
                self.send_response(resp.status)
                for k, v in resp.headers.items():
                    if k.lower() in ("content-type", "content-length", "content-range", "accept-ranges"):
                        self.send_header(k, v)
                self.end_headers()
                headers_sent = True
                while chunk := resp.read(128 * 1024):
                    self.wfile.write(chunk)
                    engine_stats.record_bytes(len(chunk))
                stream_complete = True
        except Exception:
            if not headers_sent:
                try:
                    self.send_response(502)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                except Exception:
                    pass
        finally:
            if not stream_complete:
                self.close_connection = True

class ReusableThreadingServer(socketserver.ThreadingMixIn, socketserver.TCPServer):
    allow_reuse_address = True
    daemon_threads = True

    def handle_error(self, request, client_address):
        exc_type, exc_val, _ = sys.exc_info()
        if exc_type in (ConnectionResetError, BrokenPipeError, ConnectionAbortedError):
            return
        if isinstance(exc_val, OSError) and getattr(exc_val, 'winerror', None) in (10054, 10053):
            return
        super().handle_error(request, client_address)

def _watch_parent_pid(parent_pid: int, port_file: str):
    import ctypes
    SYNCHRONIZE, WAIT_TIMEOUT = 0x00100000, 0x00000102
    def bail():
        try:
            os.remove(port_file)
        except Exception:
            pass
        os._exit(0)
    while True:
        time.sleep(1.5)
        try:
            handle = ctypes.windll.kernel32.OpenProcess(SYNCHRONIZE, False, parent_pid)
            if not handle:
                bail()
            res = ctypes.windll.kernel32.WaitForSingleObject(handle, 0)
            ctypes.windll.kernel32.CloseHandle(handle)
            if res != WAIT_TIMEOUT:
                bail()
        except Exception:
            bail()

def run_server(port=0, parent_pid=None):
    server = ReusableThreadingServer(("127.0.0.1", port), BTRStreamingHandler)
    actual_port = server.server_address[1]
    temp_dir = os.environ.get("TEMP") or os.environ.get("TMP") or "."
    port_file = os.path.join(temp_dir, f"mpv_btr_port_{parent_pid}.txt" if parent_pid else "mpv_btr_port.txt")
    with open(port_file, "w", encoding="utf-8") as f:
        f.write(str(actual_port))
    print(f"BTR Engine listening on 127.0.0.1:{actual_port}", flush=True)
    threading.Thread(target=prewarm_probe, daemon=True).start()
    if parent_pid:
        threading.Thread(target=_watch_parent_pid, args=(parent_pid, port_file), daemon=True).start()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
        try:
            os.remove(port_file)
        except Exception:
            pass

if __name__ == "__main__":
    port_arg, pid_arg = 0, None
    for i, a in enumerate(sys.argv):
        if a == "--port" and i + 1 < len(sys.argv):
            port_arg = int(sys.argv[i + 1])
        elif a == "--parent-pid" and i + 1 < len(sys.argv):
            pid_arg = int(sys.argv[i + 1])
    run_server(port=port_arg, parent_pid=pid_arg)
