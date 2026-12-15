-- Bilibili Thread Ripper (BTR) for MPV
-- 海外播放 B 站多線程分塊加速、CDN 鏡像重導向與直播防 PCDN 引擎
local mp = require 'mp'
local utils = require 'mp.utils'
local ok_ui, ui = pcall(require, 'ui_kit')
if not ok_ui then
    local base = debug.getinfo(1, 'S').source:match('^@(.+)[/\\]scripts[/\\]')
    if base then package.path = base .. '/script-modules/?.lua;' .. package.path end
    ui = require 'ui_kit'
end

local mpv_root = mp.command_native({"expand-path", "~~/"})
local settings_file = utils.join_path(mpv_root, "btr_settings.json")
local engine_script = utils.join_path(utils.join_path(mpv_root, "scripts"), "btr/btr_engine.py")
local py_cmd = ui.get_python()

local MAINLAND_HOSTS = {
    { id = "upos-sz-mirrorali.bilivideo.com", name = "大陸 阿里雲" },
    { id = "upos-sz-mirrorcos.bilivideo.com", name = "大陸 騰訊雲" },
    { id = "upos-sz-mirrorhw.bilivideo.com",  name = "大陸 華為雲" },
    { id = "upos-sz-mirrorbos.bilivideo.com", name = "大陸 百度雲" },
}
local OVERSEAS_HOSTS = {
    { id = "upos-sz-mirroraliov.bilivideo.com", name = "海外 阿里雲" },
    { id = "upos-sz-mirrorcosov.bilivideo.com", name = "海外 騰訊雲" },
    { id = "cn-hk-eq-01-03.bilivideo.com",      name = "海外 香港節點" },
    { id = "upos-hz-mirrorakam.akamaized.net",  name = "海外 Akamai" },
}
local ALL_NODES = {
    OVERSEAS_HOSTS[1], OVERSEAS_HOSTS[2], OVERSEAS_HOSTS[3], OVERSEAS_HOSTS[4],
    MAINLAND_HOSTS[3], MAINLAND_HOSTS[1], MAINLAND_HOSTS[2], MAINLAND_HOSTS[4],
}
local LIVE_HOSTS = {
    "d1--cn-gotcha204.bilivideo.com",
    "d1--cn-gotcha208.bilivideo.com",
    "d1--ov-gotcha208.bilivideo.com",
    "d1--ov-gotcha208b.bilivideo.com",
}

local DEFAULTS = {
    enabled = true, cdn_mode = "mainland", preferred_host = "upos-sz-mirrorali.bilivideo.com",
    engine_mode = "direct", threads = 24, auto_threads = true,
    audio_acceleration = true, live_acceleration = true, osd_notify = true, fallback_enabled = true, current_tab = "network",
}
local settings = ui.load_json(settings_file, DEFAULTS)
settings.threads = math.min(32, math.max(4, tonumber(settings.threads) or 24))
local function save_settings() ui.save_json(settings_file, settings) end

local runtime = {
    page = "main", is_accelerated = false, is_live = false, original_host = "", target_host = "",
    mode_used = "", tracks_modified = 0, engine_port = 0, probe_results = {}, probing = false,
    original_stream_path = nil, live_host_idx = 1, status_info = nil,
}

-- ==================== Engine Lifecycle & Probing ====================
local engine_timer, is_launching_engine, engine_proc_handle = nil, false, nil

local function get_temp_port_file()
    local temp_dir = os.getenv("TEMP") or os.getenv("TMP") or "C:\\Users\\Administrator\\AppData\\Local\\Temp"
    local pid = utils.getpid and utils.getpid() or 0
    return utils.join_path(temp_dir, pid > 0 and string.format("mpv_btr_port_%d.txt", pid) or "mpv_btr_port.txt")
end

local function check_port_file()
    local f = io.open(get_temp_port_file(), "r")
    if not f then return nil end
    local p = tonumber((f:read("*all") or ""):match("%d+"))
    f:close()
    if p and p > 0 then runtime.engine_port = p; return p end
    return nil
end

local function stop_engine()
    if engine_timer then engine_timer:kill(); engine_timer = nil end
    if engine_proc_handle and mp.abort_async_command then
        pcall(mp.abort_async_command, engine_proc_handle); engine_proc_handle = nil
    end
    is_launching_engine, runtime.engine_port = false, 0
    pcall(os.remove, get_temp_port_file())
end

local function launch_engine_async()
    if runtime.engine_port > 0 then return runtime.engine_port end
    local existing = check_port_file()
    if existing then is_launching_engine = false; return existing end
    if is_launching_engine then return nil end
    is_launching_engine = true
    local pid = utils.getpid and utils.getpid() or 0
    mp.msg.info("[BTR] 正在異步預加載後台多線程加速引擎: " .. engine_script)
    engine_proc_handle = mp.command_native_async({
        name = "subprocess", playback_only = false,
        args = { py_cmd, engine_script, "--parent-pid", tostring(pid) },
    }, function() is_launching_engine = false; engine_proc_handle = nil end)
    if engine_timer then engine_timer:kill() end
    local attempts = 0
    engine_timer = mp.add_periodic_timer(0.05, function()
        attempts = attempts + 1
        local p = check_port_file()
        if p or attempts >= 60 then
            is_launching_engine = false
            if p then mp.msg.info("[BTR] 後台加速引擎已在連接埠 " .. p .. " 就緒") end
            if engine_timer then engine_timer:kill(); engine_timer = nil end
        end
    end)
    return nil
end

local function ensure_engine_running()
    return (runtime.engine_port > 0 and runtime.engine_port) or check_port_file() or (launch_engine_async() and nil)
end

local function store_probe_data(data)
    if type(data) ~= "table" then return end
    local map = {}
    if #data > 0 then
        for _, item in ipairs(data) do
            if item.host then map[item.host] = { latency_ms = item.latency_ms or 9999, status = item.status or "error" } end
        end
    else
        for k, v in pairs(data) do
            if type(v) == "table" then map[k] = { latency_ms = v.latency_ms or 9999, status = v.status or "error" } end
        end
    end
    runtime.probe_results = map
end

local function fetch_json_async(url, timeout_secs, cb)
    local t = tostring(timeout_secs or 2)
    local function handle(ok, res, fallback)
        if ok and res and res.status == 0 and res.stdout and res.stdout ~= "" then
            local data, err = utils.parse_json(res.stdout)
            if data and not err then return cb(true, data) end
        end
        if fallback then fallback() else cb(false, nil) end
    end
    mp.command_native_async({ name = "subprocess", playback_only = false, capture_stdout = true, args = { "curl.exe", "-s", "-m", t, url } },
        function(ok, res)
            handle(ok, res, function()
                local py = string.format("import urllib.request,sys\ntry:\n with urllib.request.urlopen(%q,timeout=%s) as r: sys.stdout.write(r.read().decode('utf-8','replace'))\nexcept Exception: sys.exit(1)", url, t)
                mp.command_native_async({ name = "subprocess", playback_only = false, capture_stdout = true, args = { py_cmd, "-c", py } },
                    function(ok2, res2) handle(ok2, res2) end)
            end)
        end)
end

local function probe_all_nodes(callback)
    if runtime.probing then return end
    runtime.probing = true
    local function finish(ok, data)
        runtime.probing = false
        if ok and data then store_probe_data(data) end
        if callback then callback() end
    end
    local function run_standalone()
        local hosts = {}
        for _, h in ipairs(ALL_NODES) do hosts[#hosts + 1] = h.id end
        local py = string.format([[
import urllib.request, time, json
from concurrent.futures import ThreadPoolExecutor, as_completed
hosts = %s
hdrs = {'User-Agent': 'Mozilla/5.0', 'Referer': 'https://www.bilibili.com'}
def probe(h):
    t0, st, lat = time.perf_counter(), 'timeout', 9999
    try:
        with urllib.request.urlopen(urllib.request.Request(f'https://{h}/', headers=hdrs), timeout=1.8):
            lat, st = (time.perf_counter()-t0)*1000, 'ok'
    except urllib.error.HTTPError as e:
        lat = (time.perf_counter()-t0)*1000
        st = 'ok' if (e.code in (200,403,404,405,959) or e.code < 500) else f'http_{e.code}'
    except Exception: pass
    return h, {'latency_ms': round(lat, 1), 'status': st}
with ThreadPoolExecutor(max_workers=len(hosts)) as p:
    res = dict(f.result() for f in as_completed(p.submit(probe, h) for h in hosts))
print(json.dumps(res))
]], utils.format_json(hosts))
        mp.command_native_async({ name = "subprocess", playback_only = false, capture_stdout = true, args = { py_cmd, "-c", py } },
            function(ok, res)
                local data = (ok and res and res.stdout and res.stdout ~= "") and utils.parse_json(res.stdout) or nil
                finish(data ~= nil, data)
            end)
    end
    local port = (runtime.engine_port > 0 and runtime.engine_port) or check_port_file()
    if port and port > 0 then
        fetch_json_async(string.format("http://127.0.0.1:%d/probe", port), 3, function(ok, data)
            if ok and data then finish(true, data) else run_standalone() end
        end)
    else
        run_standalone()
    end
end

-- ==================== URL Detection & Rewriting ====================
local function resolve_target_host(orig_host)
    if settings.cdn_mode == "original" then return orig_host or MAINLAND_HOSTS[3].id end
    if settings.cdn_mode == "auto" then
        local best, low = nil, 9999
        for _, h in ipairs(ALL_NODES) do
            local info = runtime.probe_results[h.id]
            if info and info.status == "ok" and info.latency_ms < low then low, best = info.latency_ms, h.id end
        end
        return best or (orig_host ~= "" and orig_host) or MAINLAND_HOSTS[3].id
    end
    local pref = (settings.preferred_host and settings.preferred_host ~= "" and settings.preferred_host ~= "auto") and settings.preferred_host or nil
    if settings.cdn_mode == "overseas" then return pref or OVERSEAS_HOSTS[1].id end
    if settings.cdn_mode == "mainland" then return pref or MAINLAND_HOSTS[3].id end
    return pref or settings.cdn_mode or orig_host or MAINLAND_HOSTS[3].id
end

local function unwrap_proxy_url(url)
    if not url or url == "" then return url, false end
    local scheme, outer, inner, rest = url:match("^(https?:)//([^/]+)/([^/]+)(/.*)$")
    if scheme and outer and inner and rest then
        local lo, li = outer:lower(), inner:lower()
        if (lo:match("^[%w%.%-]+%.smtcdns%.net$") or lo:match("^[%w%.%-]+%.smtcdns%.com$"))
           and li:match("^[%w%-]+%.bilivideo%.%a+$") then
            return scheme .. "//" .. inner .. rest, true
        end
    end
    return url, false
end

local function is_p2p_or_relay_url(url)
    if not url or url == "" then return false end
    local lower = url:lower()
    if lower:find("mcdn%.") or lower:find("[?&]os=mcdn") or lower:find("/v1/resource/")
       or lower:find("szbdyd%.com") or lower:find("mountaintoys%.cn")
       or lower:find("nexusedgeio%.com") or lower:find("ahdohpiechei%.com") then
        return true
    end
    local host = lower:match("://([^/:]+)") or ""
    local first_label = host:match("^([^.]+)") or ""
    return first_label:find("302", 1, true) ~= nil
end

local function is_bili_audio_url(url)
    local lower = (url or ""):lower()
    return (lower:find("%-302%d%d%.m4s") or lower:find("mime_type=audio")) ~= nil
end

local function is_bili_live_url(url)
    if not url or url == "" then return false end
    local lower = url:lower()
    if lower:find("live%-bvc") or lower:find("gotcha") or lower:find("/live/") or lower:find("/live%-") or lower:find("/live_") or lower:find("live%.bilibili%.com") then
        return true
    end
    if (lower:find("mcdn%.") or lower:find("[?&]os=mcdn")) and (lower:find("/live") or lower:find("live_") or lower:find("bvc")) then
        return true
    end
    return false
end

local function is_bili_media_url(url)
    if not url or url == "" then return false end
    local lower = url:lower()
    if lower:find("://127%.0%.0%.1") or lower:find("://localhost") then return false end
    if is_bili_live_url(lower) then return false end
    if lower:find("bilivideo%.com") or lower:find("bilivideo%.cn") or lower:find("bilivideo%.net") or lower:find("/upgcxcode/") then return true end
    local cur = (mp.get_property("path", "") or ""):lower()
    local bili_origin = (cur:find("bilibili%.com") or cur:find("b23%.tv") or cur:find("bili2233%.cn") or cur:find("acg%.tv")
        or cur:find("bilivideo%.com") or cur:find("bilivideo%.cn") or cur:find("bilivideo%.net")) ~= nil
    if bili_origin and (lower:find("akamaized%.net") or lower:find("xycdn%.com") or is_p2p_or_relay_url(lower)) then
        return true
    end
    return (lower:find("mcdn%.bilivideo%.") or lower:find("[?&]os=mcdn")) ~= nil
end

local function url_encode(str)
    return (str or ""):gsub("([^%w%-%_%.%~])", function(c) return string.format("%%%02X", string.byte(c)) end)
end

local function clean_live_mcdn_url(raw_url, live_cdn)
    local clean = raw_url:gsub("://[^/]+", "://" .. live_cdn, 1)
    local base, query = clean:match("^([^?]+)%?(.*)$")
    if not base then return clean end
    local kept = {}
    for p in query:gmatch("[^&]+") do
        if p ~= "os=mcdn" and not p:match("^p2p_type=%d+$") and not p:match("^backup_url=") then kept[#kept + 1] = p end
    end
    return #kept > 0 and (base .. "?" .. table.concat(kept, "&")) or base
end

local function rewrite_live_url(raw_url, live_cdn)
    if not settings.live_acceleration then return raw_url, nil, false end
    local unwrapped, was_wrapped = unwrap_proxy_url(raw_url)
    local force_fallback = (runtime.live_host_idx or 1) > 1
    if force_fallback and (was_wrapped or is_p2p_or_relay_url(unwrapped)) then
        return clean_live_mcdn_url(unwrapped, live_cdn), live_cdn, true
    end
    if is_p2p_or_relay_url(unwrapped) then
        return clean_live_mcdn_url(unwrapped, live_cdn), live_cdn, true
    end
    if was_wrapped then
        return unwrapped, unwrapped:match("://([^/:]+)") or live_cdn, true
    end
    return raw_url, nil, false
end

local function rewrite_vod_entry(raw_url, engine_mode, port)
    local unwrapped = unwrap_proxy_url(raw_url)
    local orig = unwrapped:match("://([^/:]+)") or ""
    if not settings.audio_acceleration and is_bili_audio_url(unwrapped) then
        return unwrapped, orig, orig, unwrapped ~= raw_url
    end
    local target = resolve_target_host(orig)
    if target:find("akam") and not unwrapped:find("hdnts=") then target = OVERSEAS_HOSTS[1].id end
    local auto_cdn = settings.cdn_mode == "auto" and (not settings.preferred_host or settings.preferred_host == "" or settings.preferred_host == "auto")
    local cdn_param = auto_cdn and "auto" or target
    if engine_mode == "ripper" and port and port > 0 then
        local u = string.format("http://127.0.0.1:%d/stream?url=%s&cdn=%s&threads=%d&auto_threads=%d",
            port, url_encode(unwrapped), cdn_param, settings.threads or 32, settings.auto_threads and 1 or 0)
        return u, orig, (cdn_param == "auto" and not next(runtime.probe_results)) and "auto" or target, true
    elseif is_p2p_or_relay_url(unwrapped) then
        return unwrapped, orig, target, unwrapped ~= raw_url
    end
    return unwrapped:gsub("://[^/]+", "://" .. target, 1), orig, target, true
end

local function rewrite_stream_filename(stream_path)
    if not settings.enabled or not stream_path or stream_path == "" then return stream_path, 0 end
    local mode = settings.engine_mode
    local port = (mode == "ripper") and ensure_engine_running() or 0
    if mode == "ripper" and not port then mode = "direct" end
    local live_cdn = LIVE_HOSTS[runtime.live_host_idx or 1] or LIVE_HOSTS[1]

    if stream_path:find("^edl://") then
        local count, orig_host, is_live, last_target = 0, "", false, ""
        local new_edl = stream_path:gsub('(%%)(%d+)(%%)(https?://[^;]+)', function(p1, len_str, p2, entry)
            local ulen = tonumber(len_str)
            local raw_url, props
            if ulen and #entry >= ulen then
                raw_url, props = entry:sub(1, ulen), entry:sub(ulen + 1)
            else
                raw_url, props = entry:match("^(https?://.-)(,%a+=.*)$")
                if not raw_url then raw_url, props = entry, "" end
            end
            if is_bili_live_url(raw_url) then
                is_live = true
                if orig_host == "" then orig_host = raw_url:match("://([^/:]+)") or "" end
                local next_url, ltarget, changed = rewrite_live_url(raw_url, live_cdn)
                if changed then
                    count = count + 1
                    last_target = ltarget or live_cdn
                    return '%' .. #next_url .. '%' .. next_url .. props
                end
                -- 原生官方直播節點 (gotcha, live-bvc 等)，保持不變
                return '%' .. #raw_url .. '%' .. raw_url .. props
            elseif is_bili_media_url(raw_url) then
                local new_url, o, t, changed = rewrite_vod_entry(raw_url, mode, port)
                if orig_host == "" then orig_host = o end
                if changed then
                    count = count + 1
                    last_target = t
                end
                return '%' .. #new_url .. '%' .. new_url .. props
            end
            return p1 .. len_str .. p2 .. entry
        end)

        if is_live then
            runtime.is_live, runtime.original_host, runtime.mode_used = true, orig_host, "direct"
            runtime.is_accelerated = count > 0
            runtime.target_host = (count > 0 and last_target ~= "") and last_target or orig_host
            runtime.tracks_modified = count
            return count > 0 and new_edl or stream_path, count
        elseif count > 0 then
            runtime.is_accelerated, runtime.is_live, runtime.original_host = true, false, orig_host
            runtime.target_host, runtime.mode_used, runtime.tracks_modified = last_target, mode, count
            return new_edl, count
        end
        return stream_path, 0
    end

    local raw_url, props = stream_path:match("^(https?://.-)(,%a+=.*)$")
    if not raw_url then raw_url, props = stream_path, "" end

    if is_bili_live_url(stream_path) then
        local orig = raw_url:match("://([^/:]+)") or ""
        runtime.is_live, runtime.original_host, runtime.mode_used = true, orig, "direct"
        local next_url, ltarget, changed = rewrite_live_url(raw_url, live_cdn)
        if changed then
            runtime.is_accelerated, runtime.target_host, runtime.tracks_modified = true, ltarget or live_cdn, 1
            return next_url .. props, 1
        end
        runtime.is_accelerated, runtime.target_host, runtime.tracks_modified = false, orig, 0
        return stream_path, 0
    elseif is_bili_media_url(stream_path) then
        local new_url, orig, target, changed = rewrite_vod_entry(raw_url, mode, port)
        if not changed then return stream_path, 0 end
        runtime.is_accelerated, runtime.is_live, runtime.original_host = true, false, orig
        runtime.target_host, runtime.mode_used, runtime.tracks_modified = target, mode, 1
        return new_url .. props, 1
    end
    return stream_path, 0
end

-- ==================== MPV Hooks & Events ====================
local last_notify_time = 0

mp.register_event("start-file", function()
    runtime.is_accelerated, runtime.is_live, runtime.tracks_modified = false, false, 0
    runtime.original_host, runtime.target_host, runtime.mode_used = "", "", ""
    runtime.original_stream_path, runtime.live_host_idx, runtime.status_info = nil, 1, nil
    mp.set_property("user-data/btr/original-url", "")
    if settings.cdn_mode == "auto" and not next(runtime.probe_results) and not runtime.probing then probe_all_nodes() end
end)

local function handle_btr_load(is_fail)
    local path = mp.get_property("stream-open-filename", "")
    if path == "" then return end
    if is_fail then
        if not settings.fallback_enabled then return end
        if runtime.target_host ~= "" then
            if runtime.probe_results[runtime.target_host] then runtime.probe_results[runtime.target_host].status = "failed" end
            mp.msg.warn(string.format("[BTR] 目標節點 [%s] 載入失敗", runtime.target_host))
        end
        if runtime.is_live and runtime.live_host_idx < #LIVE_HOSTS then
            runtime.live_host_idx = runtime.live_host_idx + 1
            local nxt = LIVE_HOSTS[runtime.live_host_idx]
            mp.msg.warn(string.format("[BTR] 直播節點 [%s] 載入失敗，切換至備用官方節點 [%s]", runtime.target_host, nxt))
            runtime.target_host = nxt
            if runtime.original_stream_path and runtime.original_stream_path ~= "" then
                local next_path, c = rewrite_stream_filename(runtime.original_stream_path)
                if c > 0 then mp.set_property("stream-open-filename", next_path); return end
            end
        end
        if runtime.original_stream_path and runtime.original_stream_path ~= "" then
            local orig = runtime.original_stream_path
            runtime.original_stream_path = nil
            if runtime.mode_used == "ripper" then stop_engine(); launch_engine_async() end
            mp.msg.warn(string.format("[BTR] 自動降級恢復原始串流 [%s]", runtime.original_host ~= "" and runtime.original_host or "原生節點"))
            mp.set_property("stream-open-filename", orig)
        end
        return
    end
    local new_path, count = rewrite_stream_filename(path)
    if count > 0 and new_path ~= path then
        runtime.original_stream_path = path
        mp.set_property("user-data/btr/original-url", path)
        mp.set_property("stream-open-filename", new_path)
        local mode_str = runtime.is_live and "直播官方邊緣" or (runtime.mode_used == "ripper" and "全接管(多線程)" or "兼容模式(直連)")
        mp.msg.info(string.format("[BTR] 已成功加速 %d 個串流軌道 -> [%s] (模式: %s)", count, runtime.target_host, mode_str))
    end
end

mp.add_hook("on_load", 20, function() handle_btr_load(false) end)
mp.add_hook("on_load_fail", 20, function() handle_btr_load(true) end)

mp.register_event("file-loaded", function()
    if not (runtime.is_accelerated and settings.osd_notify) then return end
    if mp.get_property_bool("user-data/playback-guard/fast-reload", false) then return end
    local now = mp.get_time()
    if now - last_notify_time <= 3.0 then return end
    last_notify_time = now
    if runtime.is_live then
        mp.osd_message("⚡️ [BTR 執行緒撕裂者] B站直播串流已加速\n節點: 官方低延遲邊緣 ｜ 模式: 直播極速直連", 3.0)
    else
        local mode_desc = runtime.mode_used == "ripper" and string.format("全接管 (多線程 %d 連接)", settings.threads) or "兼容模式 (極速直連)"
        local node_short = runtime.target_host == "auto" and "智慧自動" or (runtime.target_host:match("mirror(%w+)") or runtime.target_host)
        mp.osd_message(string.format("⚡️ [BTR 執行緒撕裂者] 串流已加速\n節點: %s ｜ 模式: %s", node_short, mode_desc), 3.0)
    end
end)

-- ==================== Visual OSD Menu (ModernGlass Pink) ====================
local G = ui.GLASS
local THEME = ui.THEMES.pink
local PINK, PINK_H = THEME.accent, THEME.accent_hover
local CW, CH, FONT = 392, 512, G.font
local BLUR_OWNER = "btr-menu"
local osd = mp.create_osd_overlay('ass-events')
osd.z = 2500
local is_open, hovered_btn, buttons, drag_saved, status_timer = false, nil, {}, {}, nil
local close_menu, render_menu

local function get_btr_scale()
    local raw_ww, raw_wh = ui.get_osd_size()
    return math.max(1.0, math.min(2.5, raw_wh / 720)), raw_ww, raw_wh
end

local function get_scaled_mouse_pos()
    local s = get_btr_scale()
    local rx, ry = mp.get_mouse_pos()
    return math.floor(rx / s + 0.5), math.floor(ry / s + 0.5)
end

local function get_card_pos()
    local s, rww, rwh = get_btr_scale()
    local ww, wh = math.floor(rww / s + 0.5), math.floor(rwh / s + 0.5)
    local w, h = math.min(CW, ww - 20), math.min(CH, wh - 20)
    return math.max(10, math.floor((ww - w) / 2)), math.max(10, math.floor((wh - h) / 2)), w, h, ww, wh
end

local function add_zone(id, x, y, w, h, on_click)
    buttons[#buttons + 1] = { id = id, x1 = x, y1 = y, x2 = x + w, y2 = y + h, on_click = on_click }
end

local function draw_switch(lines, x, y, on, id, on_click)
    ui.draw_glass_switch(lines, x, y, 44, 24, on, hovered_btn == id, THEME)
    add_zone(id, x - 2, y - 2, 48, 28, on_click)
end

local function draw_header(lines, x0, y0, w, compact)
    local bx, by, bs = x0 + 22, y0 + (compact and 16 or 20), compact and 30 or 36
    ui.draw_rect(lines, bx, by, bs, bs, PINK, "08", compact and 8 or 10)
    ui.draw_ring(lines, bx, by, bs, bs, compact and 8 or 10, 1, "FFFFFF", "B8")
    -- 3 white speed lines + bold B badge
    local sp = compact and { { 4, 9, 4 }, { 3, 14, 6 }, { 4, 19, 4 } } or { { 5, 11, 5 }, { 4, 17, 7 }, { 5, 23, 5 } }
    for _, l in ipairs(sp) do ui.draw_rect(lines, bx + l[1], by + l[2], l[3], 2, "FFFFFF", "00", 1) end
    ui.draw_text(lines, bx + (compact and 19 or 22), by + bs / 2, "B", { an = 5, font = FONT, fs = compact and 16 or 20, bold = true })
    ui.draw_text(lines, bx + bs + (compact and 10 or 12), by + (compact and 9 or 11), "線程撕裂者", { an = 4, font = FONT, fs = compact and 15 or 18, bold = true })
    ui.draw_text(lines, bx + bs + (compact and 10 or 12), by + (compact and 23 or 27), "v2026.12.9.1", { an = 4, font = FONT, fs = compact and 10 or 11, color = G.text_muted })
    draw_switch(lines, x0 + w - 66, y0 + (compact and 19 or 25), settings.enabled, "toggle_enabled", function()
        settings.enabled = not settings.enabled; save_settings()
        mp.osd_message("[BTR] 加速功能已" .. (settings.enabled and "開啟" or "關閉"), 1.5); render_menu()
    end)
end

local function draw_btn_row(lines, x0, y, total_w, h, gap, items, is_sel_fn, id_prefix, fs, on_pick, soft_sel)
    local bw = math.floor((total_w - gap * (#items - 1)) / #items)
    for i, it in ipairs(items) do
        local bx, id = x0 + (i - 1) * (bw + gap), id_prefix .. tostring(it.id)
        local sel, hov = is_sel_fn(it), (hovered_btn == id)
        local variant = sel and (soft_sel and "soft_accent" or "primary") or "secondary"
        ui.draw_glass_button(lines, bx, y, bw, h, it.label, {
            variant = variant, hovered = hov, selected = sel and not soft_sel,
            fs = fs, r = G.r_btn, font = FONT, bold = sel or hov,
            accent = PINK, accent_hover = PINK_H,
        })
        add_zone(id, bx, y, bw, h, function() on_pick(it) end)
    end
end

local function render_main_page(lines, x0, y0, w)
    local card_w = w - 44
    local lx = x0 + 22
    draw_header(lines, x0, y0, w, false)
    ui.draw_glass_divider(lines, lx, y0 + 68, card_w)

    ui.draw_text(lines, lx, y0 + 86, "接管方式", { an = 4, font = FONT, fs = 13, bold = true, color = G.text_muted })
    draw_btn_row(lines, lx, y0 + 100, card_w, 36, 10,
        { { id = "ripper", label = "全接管" }, { id = "direct", label = "兼容模式" } },
        function(it) return settings.engine_mode == it.id end, "mode_", 13,
        function(it)
            settings.engine_mode = it.id; save_settings()
            if it.id == "ripper" then ensure_engine_running() end
            mp.osd_message(it.id == "ripper" and "[BTR] 已切換為：全接管模式 (多線程併發加速)" or "[BTR] 已切換為：兼容模式 (極速直連)", 1.5)
            render_menu()
        end)

    ui.draw_text(lines, lx, y0 + 148, "全接管：播放內核由 BTR 接管，速度最快。", { an = 4, font = FONT, fs = 11, color = G.text_dim })
    ui.draw_text(lines, lx, y0 + 165, "兼容模式：遇到任何問題，嘗試兼容模式。", { an = 4, font = FONT, fs = 11, color = G.text_dim })

    ui.draw_text(lines, lx, y0 + 190, "運行狀態", { an = 4, font = FONT, fs = 13, bold = true, color = G.text_muted })
    local sy, sh = y0 + 204, 54
    ui.draw_glass_card(lines, lx, sy, card_w, sh, G.r_card)
    local cache_secs = mp.get_property_number("demuxer-cache-duration") or 0
    local cache_mb = (mp.get_property_number("demuxer-cache-state/total-bytes") or 0) / (1024 * 1024)
    if runtime.status_info then
        local st = runtime.status_info
        local is_auto = (st.auto_threads ~= nil) and st.auto_threads or settings.auto_threads
        ui.draw_text(lines, lx + 14, sy + sh / 2, string.format("{\\1c&H%s&}%d {\\fs12\\b0\\1c&H%s&}%s條活躍線程", PINK, st.active_threads or 0, G.text_muted, is_auto and "(自動) " or ""),
            { an = 4, font = FONT, fs = 16, bold = true, raw = true })
        local speed_mb = (st.speed_mbps or st.speed_mb_s or st.speed or 0) / 8.0
        ui.draw_text(lines, lx + card_w - 14, sy + sh / 2, string.format("%.1f {\\fs11\\b0\\1c&H%s&}MB/s {\\1c&H%s&}| {\\1c&HFFFFFF&}%.1f {\\fs11\\b0\\1c&H%s&}MB 緩衝 (%.1fs)",
            speed_mb, G.text_muted, G.text_dim, cache_mb, G.text_muted, cache_secs), { an = 6, font = FONT, fs = 13, bold = true, raw = true })
    else
        local act = runtime.is_accelerated and (runtime.mode_used == "ripper" and (settings.threads or 24) or 1) or 0
        ui.draw_text(lines, lx + 14, sy + sh / 2, string.format("{\\1c&H%s&}%d {\\fs13\\b0\\1c&H%s&}條線程", PINK, act, G.text_muted), { an = 4, font = FONT, fs = 17, bold = true, raw = true })
        ui.draw_text(lines, lx + card_w - 14, sy + sh / 2, string.format("%.1f {\\fs12\\b0\\1c&H%s&}MB 緩衝 (%.1fs)", cache_mb, G.text_muted, cache_secs),
            { an = 6, font = FONT, fs = 15, bold = true, raw = true })
    end

    local ay, ah = sy + sh + 16, 78
    local adv_h = (hovered_btn == "go_advanced")
    ui.draw_glass_card(lines, lx, ay, card_w, ah, G.r_card, { hovered = adv_h })
    ui.draw_text(lines, lx + 16, ay + 22, "高級設置", { an = 4, font = FONT, fs = 15, bold = true, color = adv_h and PINK or G.text })
    ui.draw_text(lines, lx + card_w - 16, ay + 22, "›", { an = 6, font = FONT, fs = 17, bold = true, color = adv_h and PINK or G.text_muted })
    ui.draw_text(lines, lx + 16, ay + 44, "默認設置在絕大多數場景就是表現最優的。如果你遇到了", { an = 4, font = FONT, fs = 11, color = G.text_muted })
    ui.draw_text(lines, lx + 16, ay + 60, "問題，修改這裡的一些設置可能有幫助。", { an = 4, font = FONT, fs = 11, color = G.text_muted })
    add_zone("go_advanced", lx, ay, card_w, ah, function() runtime.page = "advanced"; render_menu() end)
end

local function render_advanced_page(lines, x0, y0, w)
    local card_w = w - 44
    local lx = x0 + 22
    draw_header(lines, x0, y0, w, true)

    local by = y0 + 56
    local back_h = (hovered_btn == "go_main")
    if back_h then ui.draw_rect(lines, lx - 6, by, 114, 26, "FFFFFF", G.hover_pill, 8) end
    ui.draw_text(lines, lx + 2, by + 13, "‹  高級設置", { an = 4, font = FONT, fs = 15, bold = true, color = back_h and PINK or G.text })
    add_zone("go_main", lx - 6, by, 120, 26, function() runtime.page = "main"; render_menu() end)

    local tabs = {
        { id = "network",  name = "網絡" },
        { id = "buffer",   name = "緩衝" },
        { id = "features", name = "功能" },
        { id = "nodes",    name = "節點" },
    }
    local tab_items = {}
    for _, t in ipairs(tabs) do tab_items[#tab_items + 1] = { id = t.id, label = t.name } end
    draw_btn_row(lines, lx, by + 32, card_w, 30, 6, tab_items,
        function(it) return settings.current_tab == it.id end, "tab_", 13,
        function(it) settings.current_tab = it.id; save_settings(); render_menu() end, true)

    local cy = by + 78
    if settings.current_tab == "network" then
        ui.draw_text(lines, lx, cy + 6, "CDN 模式", { an = 4, font = FONT, fs = 13, bold = true, color = G.text_muted })
        local cdn_opts = { { id = "mainland", label = "大陸" }, { id = "overseas", label = "海外" }, { id = "auto", label = "自動" } }
        draw_btn_row(lines, lx, cy + 20, card_w, 34, 8, cdn_opts,
            function(it) return settings.cdn_mode == it.id end, "cdn_", 13,
            function(it)
                settings.cdn_mode, settings.preferred_host = it.id, "auto"; save_settings()
                mp.osd_message("[BTR] 已切換 CDN 模式: " .. it.label, 1.5); render_menu()
            end)

        local ty = cy + 86
        ui.draw_text(lines, lx, cy + 72, "線程", { an = 4, font = FONT, fs = 13, bold = true, color = G.text_muted })
        ui.draw_glass_card(lines, lx, ty, card_w, 140, G.r_card)
        ui.draw_text(lines, lx + 14, ty + 20, "線程加載數", { an = 4, font = FONT, fs = 14, bold = true })
        local abx = lx + card_w - 62
        ui.draw_rect(lines, abx, ty + 9, 48, 22, settings.auto_threads and PINK or "FFFFFF", settings.auto_threads and "14" or "E6", 11)
        ui.draw_text(lines, abx + 24, ty + 20, settings.auto_threads and "自動" or tostring(settings.threads), {
            an = 5, font = FONT, fs = 12, bold = true, color = "FFFFFF"
        })

        ui.draw_text(lines, lx + 14, ty + 52, "自動線程數（推薦）", { an = 4, font = FONT, fs = 13, bold = true })
        draw_switch(lines, lx + card_w - 58, ty + 41, settings.auto_threads, "toggle_auto_threads", function()
            settings.auto_threads = not settings.auto_threads
            if settings.auto_threads then settings.threads = 24 end
            save_settings()
            mp.osd_message("[BTR] 自動線程數已" .. (settings.auto_threads and "開啟 (動態最高24線程)" or "關閉"), 1.5); render_menu()
        end)
        ui.draw_text(lines, lx + 14, ty + 70, "BTR 自動動態調度 (最高 24 線程；手動上限 32)", { an = 4, font = FONT, fs = 11, color = G.text_muted })

        local steps, tx, tw, track_y, cidx = { 4, 8, 12, 16, 24, 32 }, lx + 18, card_w - 36, ty + 98, 5
        local best_diff = math.huge
        for i, v in ipairs(steps) do
            local d = math.abs((settings.threads or 24) - v)
            if d < best_diff then best_diff = d; cidx = i end
        end
        local ratio = (cidx - 1) / (#steps - 1)
        local th_h = hovered_btn and hovered_btn:match("^th_step_")
        ui.draw_glass_slider(lines, tx, tx + tw, track_y, ratio, {
            dots = { 0, 0.2, 0.4, 0.6, 0.8, 1.0 }, hovered = th_h ~= nil, track_h = 5, accent = PINK,
        })
        local hw = math.floor(tw / 10)
        for i, v in ipairs(steps) do
            local sx = math.floor(tx + (i - 1) * tw / 5)
            ui.draw_text(lines, sx, track_y + 22, tostring(v), {
                an = 5, font = FONT, fs = 11, bold = (cidx == i),
                color = (cidx == i) and PINK or G.text_muted,
            })
            add_zone("th_step_" .. v, sx - hw, track_y - 12, hw * 2, 42, function()
                settings.threads, settings.auto_threads = v, false; save_settings()
                mp.osd_message(string.format("[BTR] 併發線程數設定為: %d", v), 1.5); render_menu()
            end)
        end

    elseif settings.current_tab == "buffer" then
        ui.draw_text(lines, lx, cy + 6, "快取緩衝記憶體 (demuxer-max-bytes)", { an = 4, font = FONT, fs = 13, bold = true, color = G.text_muted })
        local cur_mb = math.floor((mp.get_property_number("demuxer-max-bytes") or 524288000) / 1048576)
        draw_btn_row(lines, lx, cy + 22, card_w, 34, 6,
            { { id = 150, label = "150M" }, { id = 300, label = "300M" }, { id = 500, label = "500M" }, { id = 1024, label = "1GB" } },
            function(it) return math.abs(cur_mb - it.id) < 50 end, "buf_", 12,
            function(it)
                mp.set_property("demuxer-max-bytes", tostring(it.id) .. "M")
                mp.osd_message(string.format("[BTR] 快取緩衝設定為: %d MB", it.id), 1.5); render_menu()
            end)

        ui.draw_text(lines, lx, cy + 78, "預讀秒數 (demuxer-readahead-secs)", { an = 4, font = FONT, fs = 13, bold = true, color = G.text_muted })
        local cur_sec = mp.get_property_number("demuxer-readahead-secs") or 30
        draw_btn_row(lines, lx, cy + 94, card_w, 34, 6,
            { { id = 15, label = "15秒" }, { id = 30, label = "30秒" }, { id = 60, label = "60秒" }, { id = 120, label = "120秒" } },
            function(it) return cur_sec == it.id end, "sec_", 12,
            function(it)
                mp.set_property("demuxer-readahead-secs", tostring(it.id))
                mp.osd_message(string.format("[BTR] 預讀秒數設定為: %d 秒", it.id), 1.5); render_menu()
            end)
        ui.draw_text(lines, lx, cy + 144, "增大緩衝可以在海外高延遲或網路波動時提供持續流暢播放，", { an = 4, font = FONT, fs = 11, color = G.text_muted })
        ui.draw_text(lines, lx, cy + 162, "避免拖動進度條時反覆等待重連。", { an = 4, font = FONT, fs = 11, color = G.text_muted })

    elseif settings.current_tab == "features" then
        local feats = {
            { id = "toggle_audio", key = "audio_acceleration", title = "B 站音訊加速", label = "音訊加速",
              desc = "關閉後僅加速視訊軌，音訊軌維持直連以減少多餘連線。" },
            { id = "toggle_live", key = "live_acceleration", title = "B 站直播加速 (實驗性)", label = "B站直播加速",
              desc = "剝離 smtcdns 代理與 P2P/mcdn，改寫為 fMP4 官方邊緣節點。" },
            { id = "toggle_osd", key = "osd_notify", title = "OSD 浮窗加速提示", label = "OSD 提示",
              desc = "影片加載完成時，於畫面頂部浮窗顯示當前加速節點與模式。" },
            { id = "toggle_fallback", key = "fallback_enabled", title = "線路容災自動降級", label = "容災自動降級",
              desc = "當目標鏡像節點連線失敗時，自動無縫回退至原生官方節點。" },
        }
        local fy = cy
        for _, item in ipairs(feats) do
            ui.draw_glass_card(lines, lx, fy, card_w, 50, G.r_card)
            ui.draw_text(lines, lx + 14, fy + 15, tostring(item.title), { an = 4, font = FONT, fs = 13, bold = true })
            ui.draw_text(lines, lx + 14, fy + 35, tostring(item.desc), { an = 4, font = FONT, fs = 10, color = G.text_muted })
            draw_switch(lines, lx + card_w - 58, fy + 13, settings[item.key], item.id, function()
                settings[item.key] = not settings[item.key]; save_settings()
                mp.osd_message("[BTR] " .. item.label .. "已" .. (settings[item.key] and "開啟" or "關閉"), 1.5); render_menu()
            end)
            fy = fy + 58
        end

    elseif settings.current_tab == "nodes" then
        ui.draw_text(lines, lx, cy + 6, "優選鏡像節點", { an = 4, font = FONT, fs = 13, bold = true, color = G.text_muted })
        local px = lx + card_w - 86
        ui.draw_glass_button(lines, px, cy - 4, 86, 26, runtime.probing and "測速中..." or "立即測速", {
            variant = "soft_accent", hovered = (hovered_btn == "probe_all"), fs = 11, r = 8, font = FONT,
            accent = PINK, accent_hover = PINK_H,
        })
        add_zone("probe_all", px, cy - 4, 86, 26, function() probe_all_nodes(render_menu); render_menu() end)
        ui.draw_text(lines, lx, cy + 28, "點選鎖定主節點；其餘綠燈節點自動加入調度，紅燈排除。", { an = 4, font = FONT, fs = 10, color = G.text_dim })

        for i, node in ipairs(ALL_NODES) do
            local ny, id = cy + 42 + (i - 1) * 33, "node_" .. node.id
            local sel, hov = (settings.preferred_host == node.id), (hovered_btn == id)
            ui.draw_glass_card(lines, lx, ny, card_w, 28, 8, {
                hovered = hov, selected = sel, accent = PINK,
                fill_color = sel and PINK or nil,
                fill_alpha = sel and "CC" or nil,
            })
            ui.draw_text(lines, lx + 12, ny + 14, node.name, { an = 4, font = FONT, fs = 13, bold = sel or hov, color = sel and PINK or G.text })
            local p = runtime.probe_results[node.id]
            local pstr, pcol = "-- ms", G.text_dim
            if p then
                if p.status == "ok" then
                    pstr = string.format("%d ms", math.floor(p.latency_ms))
                    pcol = p.latency_ms < 150 and G.ok or (p.latency_ms < 280 and G.warn or G.accent)
                else
                    pstr, pcol = "超時", G.danger
                end
            end
            ui.draw_text(lines, lx + card_w - 12, ny + 14, "● " .. pstr, { an = 6, font = FONT, fs = 12, bold = true, color = pcol })
            add_zone(id, lx, ny, card_w, 28, function()
                settings.preferred_host = node.id
                settings.cdn_mode = (node.id:find("ov") or node.id:find("akam") or node.id:find("cn%-hk%-")) and "overseas" or "mainland"
                save_settings()
                mp.osd_message(runtime.is_accelerated
                    and string.format("[BTR] 已切換優選節點至：%s\n請按 Ctrl+R 重新載入串流或切集後生效", node.id)
                    or ("[BTR] 已切換優選節點: " .. node.id), runtime.is_accelerated and 3.0 or 1.5)
                render_menu()
            end)
        end
    end
end

render_menu = function()
    if not is_open then osd.hidden = true; osd.data = ''; osd:update(); return end
    local ok, err = pcall(function()
        local x0, y0, w, h, ww, wh = get_card_pos()
        local lines = {}
        buttons = {}
        ui.set_glass_blur(BLUR_OWNER, { { x = x0, y = y0, w = w, h = h, r = 22, rx = ww, ry = wh } })
        ui.draw_scrim(lines, ww, wh)
        ui.draw_glass_panel(lines, x0, y0, w, h, 22)
        if runtime.page == "advanced" then render_advanced_page(lines, x0, y0, w) else render_main_page(lines, x0, y0, w) end
        local cy, ch, cw = y0 + h - 52, 36, w - 44
        ui.draw_glass_button(lines, x0 + 22, cy, cw, ch, "關閉", {
            variant = "secondary", hovered = (hovered_btn == "close"), fs = 14, r = 12, font = FONT, bold = true
        })
        add_zone("close", x0 + 22, cy, cw, ch, close_menu)
        osd.res_x, osd.res_y, osd.z, osd.hidden, osd.data = ww, wh, 2500, false, table.concat(lines, "\n")
        osd:update()
    end)
    if not ok then
        ui.clear_glass_blur(BLUR_OWNER)
        mp.msg.error("[BTR] render_menu error: " .. tostring(err))
    end
end

local function on_mouse_move()
    if not is_open then return end
    local z = ui.hit_test(buttons, get_scaled_mouse_pos())
    local next_h = z and z.id or nil
    ui.set_cursor(next_h ~= nil)
    if next_h ~= hovered_btn then hovered_btn = next_h; render_menu() end
end

local function on_mouse_click()
    if not is_open then return end
    local mx, my = get_scaled_mouse_pos()
    local x0, y0, w, h = get_card_pos()
    if mx < x0 or mx > x0 + w or my < y0 or my > y0 + h then return close_menu() end
    local z = ui.hit_test(buttons, mx, my)
    if z and z.on_click then z.on_click() end
end

local function start_status_timer()
    if status_timer then status_timer:kill(); status_timer = nil end
    local function poll()
        if not is_open then return end
        local port = (runtime.engine_port > 0 and runtime.engine_port) or check_port_file()
        if not port or port <= 0 then return end
        fetch_json_async(string.format("http://127.0.0.1:%d/status", port), 1, function(ok, data)
            if is_open and ok and data then
                runtime.status_info = data
                if runtime.page == "main" then render_menu() end
            end
        end)
    end
    poll()
    status_timer = mp.add_periodic_timer(1.0, poll)
end

close_menu = function()
    if not is_open then return end
    is_open, hovered_btn = false, nil
    if status_timer then status_timer:kill(); status_timer = nil end
    ui.set_cursor(false)
    ui.clear_glass_blur(BLUR_OWNER)
    pcall(ui.modal_drag_lock, false, drag_saved)
    for _, k in ipairs({ "btr_panel_mbtn_left", "btr_panel_mouse_move", "btr_panel_esc", "btr_panel_mbtn_right" }) do
        mp.remove_key_binding(k)
    end
    osd.hidden = true; osd.data = ''; osd:update()
end

local function open_menu(initial_page)
    is_open, hovered_btn, runtime.page = true, nil, initial_page or "main"
    start_status_timer()
    pcall(function() drag_saved = ui.modal_drag_lock(true, drag_saved) end)
    mp.add_forced_key_binding("MBTN_LEFT", "btr_panel_mbtn_left", on_mouse_click)
    mp.add_forced_key_binding("MOUSE_MOVE", "btr_panel_mouse_move", on_mouse_move)
    mp.add_forced_key_binding("ESC", "btr_panel_esc", close_menu)
    mp.add_forced_key_binding("MBTN_RIGHT", "btr_panel_mbtn_right", close_menu)
    render_menu()
    if not next(runtime.probe_results) then probe_all_nodes(function() if is_open then render_menu() end end) end
end

local function toggle_menu() if is_open then close_menu() else open_menu() end end

mp.observe_property("osd-dimensions", "native", function() if is_open then render_menu() end end)
mp.add_key_binding("Alt+t", "toggle_menu", toggle_menu)
mp.add_key_binding(nil, "toggle", toggle_menu)
mp.register_script_message("toggle_menu", toggle_menu)
mp.register_script_message("toggle", toggle_menu)
mp.register_script_message("btr-open-menu", open_menu)
mp.register_script_message("btr-close-menu", close_menu)
mp.register_script_message("btr-toggle-menu", toggle_menu)
mp.register_script_message("btr-open-advanced", function()
    runtime.page = "advanced"
    if not is_open then open_menu("advanced") else render_menu() end
end)

mp.register_event("shutdown", function() close_menu(); stop_engine() end)
launch_engine_async()
mp.msg.info("[BTR] Bilibili 執行緒撕裂者模組已就緒 (快捷鍵: Alt+t)")
