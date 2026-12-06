-- thumbfast.lua: High-performance on-the-fly thumbnailer + Bilibili/YouTube sprite-pack engine (Windows MPV 0.42+)

local options = {
    socket = "",
    thumbnail = "",
    max_height = 200,
    max_width = 200,
    scale_factor = 1,
    tone_mapping = "auto",
    overlay_id = 42,
    spawn_first = true,
    quit_after_inactivity = 0,
    network = false,
    audio = false,
    hwdec = false,
    direct_io = false,
    mpv_path = "mpv",
    exact_seek = "auto",
    exact_seek_delay = 0.1,
}

local utils = require "mp.utils"
local ui_ok, ui_kit = pcall(require, "ui_kit")
mp.utils = utils
mp.options = require "mp.options"
mp.options.read_options(options, "thumbfast")

local function get_exact_seek_mode()
    local m = tostring(options.exact_seek):lower()
    if m == "no" or m == "false" or m == "never" then return "no" end
    if m == "yes" or m == "true" or m == "always" then return "yes" end
    return "auto"
end

local properties = {}
local support_media_control = mp.get_property_native("media-controls") ~= nil

local winapi = {}
if options.direct_io then
    local ok, ffi = pcall(require, "ffi")
    if ok then
        local bit = require("bit")
        winapi = {
            ffi = ffi, C = ffi.C, socket_wc = "",
            CP_UTF8 = 65001, GENERIC_WRITE = 0x40000000, OPEN_EXISTING = 3,
            PIPE_NOWAIT = ffi.new("unsigned long[1]", 0x00000001),
            INVALID_HANDLE_VALUE = ffi.cast("void*", -1),
            _written = ffi.new("unsigned long[1]"),
            _pipe_flags = bit.bor(0x80000000, 0x20000000),
        }
        ffi.cdef[[
            void* __stdcall CreateFileW(const wchar_t *lpFileName, unsigned long dwDesiredAccess, unsigned long dwShareMode, void *lpSecurityAttributes, unsigned long dwCreationDisposition, unsigned long dwFlagsAndAttributes, void *hTemplateFile);
            bool __stdcall WriteFile(void *hFile, const void *lpBuffer, unsigned long nNumberOfBytesToWrite, unsigned long *lpNumberOfBytesWritten, void *lpOverlapped);
            bool __stdcall CloseHandle(void *hObject);
            bool __stdcall SetNamedPipeHandleState(void *hNamedPipe, unsigned long *lpMode, unsigned long *lpMaxCollectionCount, unsigned long *lpCollectDataTimeout);
            int __stdcall MultiByteToWideChar(unsigned int CodePage, unsigned long dwFlags, const char *lpMultiByteStr, int cbMultiByte, wchar_t *lpWideCharStr, int cchWideChar);
        ]]
        winapi.to_wide = function(str)
            if not str then return "" end
            local len = winapi.C.MultiByteToWideChar(winapi.CP_UTF8, 0, str, -1, nil, 0)
            if len > 0 then
                local buf = ffi.new("wchar_t[?]", len)
                if winapi.C.MultiByteToWideChar(winapi.CP_UTF8, 0, str, -1, buf, len) > 0 then return buf end
            end
            return ""
        end
    else
        options.direct_io = false
    end
end

local temp_dir = os.getenv("TEMP") or os.getenv("TMP") or utils.join_path(mp.command_native({"expand-path", "~~/"}), "cache")
local unique = utils.getpid()
if options.socket == "" then options.socket = "thumbfast" end
if options.thumbnail == "" then options.thumbnail = temp_dir .. "\\thumbfast.out" end

local base_socket = options.socket .. unique
local base_thumbnail = options.thumbnail .. unique
options.socket, options.thumbnail = base_socket, base_thumbnail
options.scale_factor = math.floor(options.scale_factor)

local function refresh_pipe_wc()
    if options.direct_io then
        winapi.socket_wc = winapi.to_wide("\\\\.\\pipe\\" .. options.socket)
        if winapi.socket_wc == "" then options.direct_io = false end
    end
end
refresh_pipe_wc()

local mpv_path = options.mpv_path
if mpv_path == "mpv" then
    mpv_path = mp.get_property_native("user-data/frontend/process-path") or "mpv"
end

local file, file_bytes = nil, 0
local spawned, disabled, force_disabled, spawn_waiting, spawn_working = false, false, false, false, false
local pending_loadfile, overlay_shown, dirty, show_thumbnail = nil, false, false, false
local sprite_pack, sprite_fetching, sprite_failed = nil, false, false
local spawn_seq, sprite_seq = 0, 0
local spawn_handle, sprite_handle, last_sprite_prefix = nil, nil, nil
local x, y, last_x, last_y, last_seek_time, thumb_timestamp, script_name
local effective_w, effective_h = options.max_width, options.max_height
local real_w, real_h, last_real_w, last_real_h
local last_tone_mapping, last_vf_reset, last_vf_runtime, last_rotate = nil, "", "", 0
local par, last_par, last_crop, has_vid, last_has_vid = "", "", nil, 0, 0
local allow_fast_seek = get_exact_seek_mode() ~= "yes"

local filters_reset = { ["lavfi-crop"] = true, ["crop"] = true }
local filters_runtime = { ["hflip"] = true, ["vflip"] = true }
local filters_all = { ["hflip"] = true, ["vflip"] = true, ["lavfi-crop"] = true, ["crop"] = true }
local tone_mappings = { none = true, clip = true, linear = true, gamma = true, reinhard = true, hable = true, mobius = true }

local file_timer, activity_timer, info_timer
local draw, run, spawn, request_seek

local function reset_activity_timer()
    if options.quit_after_inactivity > 0 then
        if show_thumbnail or activity_timer:is_enabled() then activity_timer:kill() end
        activity_timer:resume()
    end
end

local function vo_tone_mapping()
    local passes = mp.get_property_native("vo-passes")
    for _, v in pairs((passes and passes.fresh) or {}) do
        if v.desc then
            local tm = v.desc:match("([0-9a-z.-]+) tone map")
            if tm then return tm end
        end
    end
end

local function vf_string(filters, full)
    local vf = ""
    local crop = properties["video-crop"] or ""
    if crop ~= "" then
        vf = "lavfi-crop=" .. crop:gsub("(%d*)x?(%d*)%+(%d+)%+(%d+)", "w=%1:h=%2:x=%3:y=%4") .. ","
        local vop = properties["video-out-params"]
        if vop and vop.dw and vop.dh then
            vf = vf:gsub("w=:h=:", "w=" .. vop.dw .. ":h=" .. vop.dh .. ":")
        end
    end

    local vf_table = properties["vf"]
    if vf_table then
        for i = #vf_table, 1, -1 do
            local f = vf_table[i]
            if filters[f.name] then
                local kv = {}
                for k, v in pairs(f.params) do kv[#kv + 1] = k .. "=" .. v end
                vf = vf .. f.name .. "=" .. table.concat(kv, ":") .. ","
            end
        end
    end

    if full and options.tone_mapping ~= "no" and options.tone_mapping ~= false then
        if properties["video-params"] and properties["video-params"].primaries == "bt.2020" then
            local tm = options.tone_mapping
            if tm == "auto" then
                tm = last_tone_mapping or properties["tone-mapping"]
                if tm == "auto" and properties["current-vo"] == "gpu-next" then tm = vo_tone_mapping() end
            end
            if not tone_mappings[tm] then tm = "hable" end
            last_tone_mapping = tm
            vf = vf .. "zscale=transfer=linear,format=gbrpf32le,tonemap=" .. tm .. ",zscale=transfer=bt709,"
        end
    end

    if full then
        vf = vf .. "scale=w=" .. effective_w .. ":h=" .. effective_h .. par .. ",pad=w=" .. effective_w .. ":h=" .. effective_h .. ":x=-1:y=-1,format=bgra"
    end
    return vf
end

local function calc_dimensions()
    local vop, vp = properties["video-out-params"], properties["video-params"]
    local w = (vop and vop.dw) or (vp and (vp.dw or vp.w))
    local h = (vop and vop.dh) or (vp and (vp.dh or vp.h))
    if not w or not h or w <= 0 or h <= 0 then return end
    local scale = properties["display-hidpi-scale"] or 1
    if w / h > options.max_width / options.max_height then
        effective_w = math.floor(options.max_width * scale + 0.5)
        effective_h = math.floor(h / w * effective_w + 0.5)
    else
        effective_h = math.floor(options.max_height * scale + 0.5)
        effective_w = math.floor(w / h * effective_h + 0.5)
    end
    local v_par = (vop and vop.par) or (vp and vp.par) or 1
    par = v_par == 1 and ":force_original_aspect_ratio=decrease" or ""
end

local function info(w, h)
    local rotate = properties["video-params"] and properties["video-params"].rotate
    local vt = properties["current-tracks/video"]
    local image, albumart = vt and vt.image, vt and vt.image and vt.albumart
    disabled = (w or 0) == 0 or (h or 0) == 0 or has_vid == 0
        or (properties["demuxer-via-network"] and not options.network)
        or (albumart and not options.audio) or (image and not albumart) or force_disabled

    if info_timer then info_timer:kill(); info_timer = nil
    elseif has_vid == 0 or (rotate == nil and not disabled) then
        info_timer = mp.add_timeout(0.05, function() info(w, h) end)
    end

    pcall(function()
        mp.set_property_native("user-data/thumbfast/width", w)
        mp.set_property_native("user-data/thumbfast/height", h)
    end)

    local json = utils.format_json({
        width = w * options.scale_factor, height = h * options.scale_factor,
        scale_factor = options.scale_factor, disabled = disabled, available = true,
        socket = options.socket, thumbnail = options.thumbnail, overlay_id = options.overlay_id,
    })
    mp.command_native_async({"script-message", "thumbfast-info", json}, function() end)
end

local function remove_files(prefix, exts)
    if not prefix or prefix == "" then return end
    for _, ext in ipairs(exts) do pcall(os.remove, prefix .. ext) end
end

local SPRITE_EXTS = { ".pack", ".idx", ".pack.tmp", ".idx.tmp", ".ytdl.json" }
local THUMB_EXTS = { "", ".bgra", ".tmp", ".sp.tmp", ".pack", ".idx", ".pack.tmp", ".idx.tmp" }

local function abort_handle(h)
    if h then pcall(mp.abort_async_command, h) end
    return nil
end

local function remove_thumbnail_files()
    if file then pcall(file.close, file); file, file_bytes = nil, 0 end
    remove_files(options.thumbnail, THUMB_EXTS)
    remove_files(last_sprite_prefix, SPRITE_EXTS)
    last_sprite_prefix = nil
end

local function resolve_cookie_file()
    local raw = properties["cookies-file"] or mp.get_property("cookies-file") or ""
    if raw ~= "" then
        local ok, exp = pcall(mp.command_native, {"expand-path", raw})
        local cand = (ok and exp and exp ~= "") and exp or raw
        local f = io.open(cand, "r")
        if f then f:close(); return cand end
    end
    local active = temp_dir .. "\\mpv_active_cookies_" .. tostring(unique) .. ".txt"
    local af = io.open(active, "r")
    if af then af:close(); return active end
    return ""
end

local function clean_edl_url(url)
    return url and url:gsub(",length=%d+.*$", ""):gsub(",media_type=%a+.*$", "")
end

local function optimize_btr_url(url)
    if not url or not url:match("^https?://127%.0%.0%.1:%d+/stream") then return url end
    if url:find("([?&])threads=%d+") then
        url = url:gsub("([?&])threads=%d+", "%1threads=1")
    else
        url = url .. (url:find("?", 1, true) and "&" or "?") .. "threads=1"
    end
    if not url:find("thumb=1", 1, true) then url = url .. "&thumb=1" end
    return url
end

local function extract_direct_url(fn)
    if not fn or fn == "" then return fn end
    if fn:match("^https?://127%.0%.0%.1:%d+/stream") then return optimize_btr_url(fn) end
    if fn:match("^edl://") then
        if fn:find("!mp4_dash", 1, true) then return fn end
        local fallback_url, pos = nil, 1
        while pos <= #fn do
            local s, e, len_str = fn:find("%%(%d+)%%https?://", pos)
            if not s then break end
            local len = tonumber(len_str)
            local url_start = s + #len_str + 2
            if len and len > 0 and (url_start + len - 1) <= #fn then
                local url_body = fn:sub(url_start)
                local candidate = url_body:sub(1, len)
                local seg_start = fn:sub(1, s - 1):match(".*!new_stream()") or 1
                local seg_hdr = fn:sub(seg_start, s - 1)
                local audio_only = seg_hdr:find("media_type=audio", 1, true) and not seg_hdr:find("media_type=video", 1, true)
                if not audio_only then return optimize_btr_url(candidate)
                elseif not fallback_url then fallback_url = candidate end
                pos = url_start + len
            else
                pos = e + 1
            end
        end
        if fallback_url then return optimize_btr_url(fallback_url) end
        local btr_m = fn:match("(https?://127%.0%.0%.1:%d+/stream[^\";\r\n]*)")
        if btr_m then return optimize_btr_url(clean_edl_url(btr_m)) end
        local u3 = fn:match("(https?://[^;\r\n]+)")
        if u3 then return optimize_btr_url(clean_edl_url(u3)) end
    end
    return fn
end

-- --- Online Sprite-Sheet / Storyboard RAM Pack Engine ---
local ONLINE_PATS = {
    "bilibili%.com/video/", "bilibili%.com/bangumi/play/", "b23%.tv/",
    "youtube%.com/watch", "youtube%.com/shorts/", "youtu%.be/",
}

local function get_online_page_url()
    for _, raw in ipairs({
        mp.get_property("path"), properties["path"],
        mp.get_property("metadata/by-key/webpage_url"),
        mp.get_property("filtered-metadata/by-key/webpage_url"),
    }) do
        if raw and raw ~= "" then
            local u = raw:gsub("^ytdl://https?://", "https://"):gsub("^ytdl://", "https://")
            local low = u:lower()
            if low:find("^https?://") then
                for _, pat in ipairs(ONLINE_PATS) do
                    if low:find(pat) then return u end
                end
            end
        end
    end
end

local function apply_bili_dims(page_url)
    if page_url then
        local low = page_url:lower()
        if low:find("bilibili%.com") or low:find("b23%.tv") then effective_w, effective_h = 160, 90 end
    end
end

local function find_sprite_index(times, target)
    local n = #times
    if n == 0 or target < (times[1] - 5) then return nil end
    if target <= times[1] then return 1 end
    local tail_step = n >= 2 and (times[n] - times[n - 1]) or 5
    if target > (times[n] + math.max(tail_step * 1.5, 5)) then return nil end
    if target >= times[n] then return n end
    local lo, hi = 1, n
    while lo <= hi do
        local mid = math.floor((lo + hi) / 2)
        if times[mid] == target then return mid
        elseif times[mid] < target then lo = mid + 1
        else hi = mid - 1 end
    end
    local idx = math.max(1, hi)
    return (idx < n and math.abs(times[idx + 1] - target) < math.abs(times[idx] - target)) and (idx + 1) or idx
end

local function write_sprite_frame_to_bgra(time)
    if not sprite_pack or #sprite_pack.frames == 0 then return false end
    local idx = find_sprite_index(sprite_pack.times, time or 0)
    if not idx or not sprite_pack.frames[idx] then return false end
    if sprite_pack.last_idx ~= idx or not sprite_pack.bgra_written then
        local tmp, dst = options.thumbnail .. ".sp.tmp", options.thumbnail .. ".bgra"
        local wrote = false
        local f = io.open(tmp, "wb")
        if f then
            f:write(sprite_pack.frames[idx]); f:close()
            pcall(os.remove, dst)
            local ok, ren = pcall(os.rename, tmp, dst)
            if ok and ren then wrote = true else pcall(os.remove, tmp) end
        end
        if not wrote then
            local f2 = io.open(dst, "wb")
            if not f2 then return false end
            f2:write(sprite_pack.frames[idx]); f2:close()
        end
        sprite_pack.last_idx, sprite_pack.bgra_written = idx, true
    end
    real_w, real_h = sprite_pack.w, sprite_pack.h
    return true
end

local function load_sprite_pack(prefix, fallback_w, fallback_h)
    local idx_path, pack_path = prefix .. ".idx", prefix .. ".pack"
    local fi, fp = io.open(idx_path, "r"), io.open(pack_path, "rb")
    if not fi or not fp then
        if fi then fi:close() end; if fp then fp:close() end
        return false
    end
    local w, h, times, first = fallback_w, fallback_h, {}, true
    for line in fi:lines() do
        if first then
            first = false
            local pw, ph = line:match("^%s*(%d+)%s+(%d+)%s*$")
            if pw and ph then w, h = tonumber(pw), tonumber(ph)
            else local t = tonumber(line:match("^%s*([%d%.]+)%s*$")); if t then times[#times + 1] = t end end
        else
            local t = tonumber(line:match("^%s*([%d%.]+)%s*$"))
            if t then times[#times + 1] = t end
        end
    end
    fi:close()

    local frame_bytes, frames = w * h * 4, {}
    if frame_bytes > 0 then
        for i = 1, #times do
            local data = fp:read(frame_bytes)
            if not data or #data < frame_bytes then break end
            frames[i] = data
        end
    end
    fp:close()
    pcall(os.remove, idx_path); pcall(os.remove, pack_path)
    if #frames == 0 then return false end
    for i = #times, #frames + 1, -1 do times[i] = nil end

    sprite_pack = { w = w, h = h, times = times, frames = frames, max_time = times[#times] or 0, min_time = times[1] or 0 }
    real_w, real_h = w, h
    if real_w ~= last_real_w or real_h ~= last_real_h then
        last_real_w, last_real_h = real_w, real_h
        info(real_w, real_h)
    end
    return true
end

local function resolve_python()
    if ui_ok and ui_kit and ui_kit.get_python then return ui_kit.get_python() end
    local root = mp.command_native({"expand-path", "~~/"})
    for _, rel in ipairs({ "../python/python.exe", "../python.exe" }) do
        local p = utils.join_path(root, rel)
        local fi = utils.file_info(p)
        if fi and fi.is_file then return p end
    end
    return "python"
end

local function start_online_sprite_fetch()
    if disabled or sprite_fetching or sprite_pack or sprite_failed then return end
    local page_url = get_online_page_url()
    if not page_url or not effective_w or not effective_h or effective_w <= 0 or effective_h <= 0 then return end

    local py_script = mp.command_native({"expand-path", "~~/script-modules/online_thumb_engine.py"})
    local py_info = py_script and utils.file_info(py_script)
    if not py_info or not py_info.is_file then
        mp.msg.warn("online_thumb_engine.py not found at: " .. tostring(py_script))
        return
    end

    local cookie_file = resolve_cookie_file()
    local ytdl_bin = "yt-dlp"
    local ok_y, cand_y = pcall(mp.command_native, {"expand-path", "~~/../yt-dlp.exe"})
    if ok_y and cand_y and utils.file_info(cand_y) then ytdl_bin = cand_y end

    sprite_seq = sprite_seq + 1
    local cur_seq, req_w, req_h = sprite_seq, effective_w, effective_h
    local prefix = base_thumbnail .. "_sp_" .. cur_seq

    local ytdl_json_path = ""
    local ytdl_res = mp.get_property_native("user-data/mpv/ytdl/json-subprocess-result")
    if type(ytdl_res) == "table" and ytdl_res.status == 0 and ytdl_res.stdout and ytdl_res.stdout ~= "" then
        local jf = io.open(prefix .. ".ytdl.json", "wb")
        if jf then jf:write(ytdl_res.stdout); jf:close(); ytdl_json_path = prefix .. ".ytdl.json" end
    end

    sprite_fetching = true
    local dur_str = tostring(properties["duration"] or mp.get_property_number("duration", 0) or 0)
    sprite_handle = abort_handle(sprite_handle)
    remove_files(last_sprite_prefix, SPRITE_EXTS)
    last_sprite_prefix = prefix

    sprite_handle = mp.command_native_async({
        name = "subprocess", playback_only = false, capture_stdout = true, capture_stderr = true,
        args = { resolve_python(), py_script, page_url, tostring(req_w), tostring(req_h), prefix, cookie_file, ytdl_bin, ytdl_json_path, dur_str },
    }, function(success, result)
        if ytdl_json_path ~= "" then pcall(os.remove, ytdl_json_path) end
        if cur_seq ~= sprite_seq then remove_files(prefix, SPRITE_EXTS); return end
        sprite_handle, sprite_fetching = nil, false
        local loaded = success and result and result.status == 0 and load_sprite_pack(prefix, req_w, req_h)
        if loaded then
            mp.msg.info("thumbfast: loaded online sprite pack (" .. tostring(#sprite_pack.frames) .. " frames)")
            local dur = properties["duration"] or mp.get_property_number("duration", 0) or 0
            if spawned and (dur <= 0 or sprite_pack.max_time >= dur - 15 or sprite_pack.max_time / dur >= 0.85) then
                run("quit"); spawned = false
            end
            if show_thumbnail and last_seek_time and write_sprite_frame_to_bgra(last_seek_time) then
                draw(real_w, real_h, script_name)
            end
        else
            sprite_failed = true
            mp.msg.verbose("thumbfast: online sprite pack unavailable, falling back to mpv subprocess")
            if not spawned and not disabled and (show_thumbnail or options.spawn_first or last_seek_time) then
                spawn(last_seek_time or mp.get_property_number("time-pos", 0))
                if show_thumbnail and last_seek_time then request_seek() end
                if not file_timer:is_enabled() then file_timer:resume() end
            end
        end
    end)
end

-- --- Slave MPV Subprocess & Windows Pipe I/O ---
spawn = function(time)
    if disabled then return end
    local path = properties["path"]
    if not path then return end
    local vop = properties["video-out-params"]
    if not vop or not vop.dw or vop.dw == 0 then return end

    reset_activity_timer()
    remove_thumbnail_files()
    spawn_seq = spawn_seq + 1
    options.socket = base_socket .. "_" .. spawn_seq
    options.thumbnail = base_thumbnail .. "_" .. spawn_seq
    refresh_pipe_wc()

    local open_fn = properties["stream-open-filename"] or mp.get_property("stream-open-filename")
    if open_fn and properties["demuxer-via-network"] and path ~= open_fn then
        path = extract_direct_url(open_fn)
    elseif path:match("^edl://") or path:match("^https?://127%.0%.0%.1:%d+/stream") then
        path = extract_direct_url(path)
    end

    local vid = properties["vid"]
    has_vid = vid or 0

    local args = {
        mpv_path, "--no-config", "--msg-level=all=no", "--idle", "--pause", "--keep-open=always", "--really-quiet", "--no-terminal",
        "--load-scripts=no", "--osc=no", "--ytdl=no", "--load-stats-overlay=no", "--load-osd-console=no", "--load-auto-profiles=no",
        "--edition=" .. (properties["edition"] or "auto"), "--vid=" .. (vid or "auto"), "--no-sub", "--no-audio",
        "--start=" .. time, allow_fast_seek and "--hr-seek=no" or "--hr-seek=yes", "--force-seekable=yes",
        "--ytdl-format=worst", "--demuxer-readahead-secs=0",
        properties["demuxer-via-network"] and "--demuxer-max-bytes=4MiB" or "--demuxer-max-bytes=128KiB",
        "--stream-buffer-size=128KiB", "--network-timeout=10",
        "--demuxer-lavf-o=reconnect=1,reconnect_streamed=1,reconnect_delay_max=5",
        "--vd-lavc-skiploopfilter=all", "--vd-lavc-software-fallback=1", "--vd-lavc-fast", "--vd-lavc-threads=2",
        "--hwdec=" .. (options.hwdec and "auto" or "no"), "--vf=" .. vf_string(filters_all, true),
        "--sws-scaler=fast-bilinear", "--sws-allow-zimg=no", "--video-rotate=" .. last_rotate,
        "--ovc=rawvideo", "--of=image2", "--ofopts=update=1", "--o=" .. options.thumbnail,
        "--input-ipc-server=" .. options.socket,
    }
    if support_media_control then args[#args + 1] = "--media-controls=no" end

    local ua, ref, headers = properties["user-agent"], properties["referrer"], properties["http-header-fields"]
    if ua and ua ~= "" then args[#args + 1] = "--user-agent=" .. ua end
    if ref and ref ~= "" then args[#args + 1] = "--referrer=" .. ref end
    if type(headers) == "table" then
        for _, h in ipairs(headers) do args[#args + 1] = "--http-header-fields-append=" .. h end
    end

    local cookies = resolve_cookie_file()
    if cookies ~= "" then args[#args + 1] = "--cookies-file=" .. cookies end

    -- Bilibili anti-hotlinking Referer guard
    local orig = (properties["path"] or path or ""):lower()
    local is_yt = orig:find("youtube%.com") or orig:find("youtu%.be")
    local is_bili_orig = orig:find("bilibili%.com") or orig:find("b23%.tv") or orig:find("bili2233%.cn") or orig:find("acg%.tv") or orig:find("bilivideo%.com")
    local full_info = ((path or "") .. " " .. (open_fn or "") .. " " .. (properties["path"] or "")):lower()
    if not is_yt and (full_info:find("bilibili%.com") or full_info:find("bilivideo%.com") or full_info:find("bilivideo%.cn") or (is_bili_orig and full_info:find("akamaized%.net"))) then
        local has_ref = ref and ref:find("bilibili%.com")
        if not has_ref and type(headers) == "table" then
            for _, h in ipairs(headers) do
                if h:lower():match("^referer:") and h:find("bilibili%.com") then has_ref = true; break end
            end
        end
        if not has_ref then
            args[#args + 1] = "--referrer=https://www.bilibili.com"
            args[#args + 1] = "--http-header-fields-append=referer: https://www.bilibili.com"
        end
    end

    if #path > 4000 or path:match("^edl://") then
        pending_loadfile = { path = path, time = time }
    else
        args[#args + 1] = "--"; args[#args + 1] = path
        pending_loadfile = nil
    end

    spawned, spawn_waiting = true, true
    local cur_seq = spawn_seq
    spawn_handle = mp.command_native_async({ name = "subprocess", playback_only = false, args = args }, function(success, result)
        if cur_seq ~= spawn_seq then return end
        spawn_handle = nil
        if spawn_waiting and (not success or (result.status ~= 0 and result.status ~= -2)) then
            spawned, spawn_waiting, options.tone_mapping = false, false, "no"
            mp.msg.error("mpv subprocess create failed")
            if not spawn_working then mp.commandv("show-text", "thumbfast: ERROR! cannot create mpv subprocess", 5000) end
        elseif success and (result.status == 0 or result.status == -2) then
            spawn_working, spawn_waiting = true, false
        end
    end)
end

local function write_pipe(payload, check_written)
    if options.direct_io then
        local h = winapi.C.CreateFileW(winapi.socket_wc, winapi.GENERIC_WRITE, 0, nil, winapi.OPEN_EXISTING, winapi._pipe_flags, nil)
        if h == winapi.INVALID_HANDLE_VALUE then return false end
        winapi.C.SetNamedPipeHandleState(h, winapi.PIPE_NOWAIT, nil, nil)
        local ok = winapi.C.WriteFile(h, payload, #payload, winapi._written, nil)
        winapi.C.CloseHandle(h)
        return ok and (not check_written or winapi._written[0] > 0)
    end
    if file and file_bytes + #payload >= 4096 then file:close(); file, file_bytes = nil, 0 end
    if not file then file = io.open("\\\\.\\pipe\\" .. options.socket, "r+b") end
    if not file then return false end
    file_bytes = file:seek("end") or 0
    file:write(payload)
    file:flush()
    return true
end

local function check_pending_loadfile()
    if not pending_loadfile then return end
    local p = pending_loadfile
    local cmd = { command = { "loadfile", p.path, "replace", 0, "start=" .. tostring(last_seek_time or p.time or 0) } }
    if write_pipe(utils.format_json(cmd) .. "\n", true) then
        pending_loadfile = nil
        if not options.direct_io then file_bytes = 0 end
    end
end

run = function(command)
    if not spawned then return end
    if pending_loadfile then
        check_pending_loadfile()
        if pending_loadfile then return end
    end
    write_pipe(command .. "\n", false)
end

draw = function(w, h, script)
    if not w or not show_thumbnail then return end
    if x ~= nil then
        local sw = options.scale_factor ~= 1 and (w * options.scale_factor) or nil
        local sh = options.scale_factor ~= 1 and (h * options.scale_factor) or nil
        if not overlay_shown then
            overlay_shown = true
            mp.commandv("script-message", "thumbfast-rendered", options.thumbnail .. ".bgra", tostring(w), tostring(h), tostring(x), tostring(y))
        end
        mp.command_native_async({ "overlay-add", options.overlay_id, x, y, options.thumbnail .. ".bgra", 0, "bgra", w, h, 4 * w, sw, sh }, function() end)
    elseif script then
        local json = utils.format_json({ width = w, height = h, scale_factor = options.scale_factor, x = x, y = y, socket = options.socket, thumbnail = options.thumbnail, overlay_id = options.overlay_id })
        mp.commandv("script-message-to", script, "thumbfast-render", json)
    end
end

local function real_res(req_w, req_h, filesize)
    local count = filesize / 4
    if ((properties["video-params"] and properties["video-params"].rotate or 0) % 180) == 90 then
        req_w, req_h = req_h, req_w
    end
    if req_w * req_h == count then return req_w, req_h end
    local long_s, short_s = req_w, req_h
    if req_h > req_w then long_s, short_s = req_h, req_w end
    for a = short_s, short_s - 5, -1 do
        if count % a == 0 then
            local b = count / a
            if long_s - b < 5 then return req_h < req_w and b or a, req_h < req_w and a or b end
        end
    end
end

local function move_file(from, to)
    pcall(function() os.remove(to) end)
    local ok, err = pcall(function() return os.rename(from, to) end)
    return ok and err
end

local function seek(fast)
    if last_seek_time then
        run("async seek " .. last_seek_time .. (fast and " absolute+keyframes" or " absolute+exact"))
    end
end

local seek_period, seek_counter = 3 / 60, 0
local seek_timer
seek_timer = mp.add_periodic_timer(seek_period, function()
    if seek_counter == 0 then
        seek(allow_fast_seek)
        seek_counter = 1
    else
        local delay_ticks = math.max(1, math.floor(((tonumber(options.exact_seek_delay) or 0.1) / seek_period) + 0.5))
        if seek_counter >= delay_ticks then
            seek_timer:kill()
            if allow_fast_seek and get_exact_seek_mode() ~= "no" then seek(false)
            elseif last_seek_time then seek(allow_fast_seek) end
        else
            seek_counter = seek_counter + 1
        end
    end
end)
seek_timer:kill()

request_seek = function()
    if seek_timer:is_enabled() then
        seek_counter = 0
    else
        seek_timer:resume()
        seek(allow_fast_seek)
        seek_counter = 1
    end
end

local function check_new_thumb()
    local tmp = options.thumbnail .. ".tmp"
    if not move_file(options.thumbnail, tmp) then return false end
    local finfo = utils.file_info(tmp)
    if not finfo then return false end
    spawn_waiting = false
    local w, h = real_res(effective_w, effective_h, finfo.size)
    if not w then return false end
    if sprite_pack and last_seek_time and last_seek_time <= (sprite_pack.max_time + 2) then
        pcall(os.remove, tmp)
        return false
    end
    move_file(tmp, options.thumbnail .. ".bgra")
    if sprite_pack then sprite_pack.last_idx = nil end
    thumb_timestamp = last_seek_time
    real_w, real_h = w, h
    if real_w ~= last_real_w or real_h ~= last_real_h then
        last_real_w, last_real_h = real_w, real_h
        info(real_w, real_h)
    end
    if not show_thumbnail then file_timer:kill() end
    return true
end

file_timer = mp.add_periodic_timer(1 / 60, function()
    if pending_loadfile then check_pending_loadfile() end
    if check_new_thumb() then draw(real_w, real_h, script_name) end
end)
file_timer:kill()

local function clear()
    if not show_thumbnail and not last_seek_time and not last_x and not overlay_shown then return end
    file_timer:kill(); seek_timer:kill()
    reset_activity_timer()
    last_seek_time, thumb_timestamp, show_thumbnail, last_x, last_y = nil, nil, false, nil, nil
    if overlay_shown then
        overlay_shown = false
        mp.commandv("script-message", "thumbfast-rendered", "0")
    end
    if not script_name then mp.command_native_async({ "overlay-remove", options.overlay_id }, function() end) end
end

activity_timer = mp.add_timeout(options.quit_after_inactivity, function()
    activity_timer:kill()
    if show_thumbnail then activity_timer:resume(); return end
    pending_loadfile = nil
    run("quit"); spawned = false; real_w, real_h = nil, nil
    clear()
end)
activity_timer:kill()

local function thumb(time, r_x, r_y, script)
    if disabled then return end
    time = tonumber(time)
    if not time then return end
    if r_x == "" or r_y == "" then x, y = nil, nil else x, y = math.floor(r_x + 0.5), math.floor(r_y + 0.5) end
    script_name = script

    if sprite_pack and #sprite_pack.frames > 0 and write_sprite_frame_to_bgra(time) then
        show_thumbnail, last_x, last_y, last_seek_time = true, x, y, time
        draw(real_w, real_h, script)
        return
    end
    if sprite_fetching then
        show_thumbnail, last_x, last_y, last_seek_time = true, x, y, time
        return
    end

    if last_x ~= x or last_y ~= y or not show_thumbnail then
        show_thumbnail, last_x, last_y = true, x, y
        if thumb_timestamp == nil or math.abs((time or 0) - (thumb_timestamp or 0)) < 3 then
            draw(real_w, real_h, script)
        elseif overlay_shown then
            overlay_shown = false
            mp.command_native_async({ "overlay-remove", options.overlay_id }, function() end)
        end
    end

    reset_activity_timer()
    if time == last_seek_time then return end
    last_seek_time = time
    if not spawned then spawn(time) end
    request_seek()
    if not file_timer:is_enabled() then file_timer:resume() end
end

local function watch_changes()
    if not dirty or (not properties["video-out-params"] and not properties["video-params"]) then return end
    dirty = false
    local old_w, old_h = effective_w, effective_h
    calc_dimensions()
    local page_url = get_online_page_url()
    apply_bili_dims(page_url)

    local vf_reset = vf_string(filters_reset)
    local rotate = properties["video-rotate"] or 0
    local resized = old_w ~= effective_w or old_h ~= effective_h or last_vf_reset ~= vf_reset
        or (last_rotate % 180) ~= (rotate % 180) or par ~= last_par or last_crop ~= properties["video-crop"]

    if resized or (last_has_vid ~= has_vid and has_vid ~= 0) then
        if resized then last_rotate = rotate end
        info(sprite_pack and sprite_pack.w or effective_w, sprite_pack and sprite_pack.h or effective_h)
    end
    if not disabled and page_url and not sprite_pack and not sprite_fetching then start_online_sprite_fetch() end

    if spawned then
        if resized then
            local t = last_seek_time
            run("quit"); remove_thumbnail_files(); spawned = false
            if show_thumbnail or options.spawn_first or t then
                spawn(t or mp.get_property_number("time-pos", 0))
                file_timer:resume()
            end
        else
            if rotate ~= last_rotate then run("set video-rotate " .. rotate) end
            local vf_rt = vf_string(filters_runtime)
            if vf_rt ~= last_vf_runtime then run("vf set " .. vf_string(filters_all, true)); last_vf_runtime = vf_rt end
        end
    else
        last_vf_runtime = vf_string(filters_runtime)
    end

    last_vf_reset, last_rotate, last_par, last_crop, last_has_vid = vf_reset, rotate, par, properties["video-crop"], has_vid
    if not spawned and not disabled and not sprite_pack and not sprite_fetching and options.spawn_first and resized then
        spawn(mp.get_property_number("time-pos", 0))
        file_timer:resume()
    end
end

local function update_prop(name, val) properties[name] = val end
local function update_prop_dirty(name, val)
    properties[name] = val
    dirty = true
    if name == "tone-mapping" then last_tone_mapping = nil end
end
local function sync_changes(prop, val)
    properties[prop] = val
    if val == nil then return end
    if type(val) == "boolean" then
        if prop == "vid" then has_vid, last_has_vid = 0, 0; info(effective_w, effective_h); clear(); return end
        val = val and "yes" or "no"
    end
    if prop == "vid" then has_vid = 1 end
    if spawned then run("set " .. prop .. " " .. val); dirty = true end
end

local function on_duration(_, val)
    local mode = get_exact_seek_mode()
    if mode == "yes" then allow_fast_seek = false
    elseif mode == "no" then allow_fast_seek = true
    else allow_fast_seek = properties["demuxer-via-network"] or (val or 30) >= 30 end
end

for _, p in ipairs({ "display-hidpi-scale", "video-out-params", "video-params", "vf", "tone-mapping" }) do
    mp.observe_property(p, "native", update_prop_dirty)
end
for _, p in ipairs({ "current-tracks/video", "demuxer-via-network", "stream-open-filename", "http-header-fields", "user-agent", "referrer", "cookies-file", "current-vo", "video-rotate", "video-crop", "path" }) do
    mp.observe_property(p, "native", update_prop)
end
mp.observe_property("vid", "native", sync_changes)
mp.observe_property("edition", "native", sync_changes)
mp.observe_property("duration", "native", on_duration)

mp.register_script_message("thumb", thumb)
mp.register_script_message("clear", clear)
mp.register_event("file-loaded", function()
    pending_loadfile, sprite_pack, sprite_fetching, sprite_failed = nil, nil, false, false
    sprite_seq = sprite_seq + 1
    sprite_handle = abort_handle(sprite_handle)
    if spawned then run("quit"); spawn_handle = abort_handle(spawn_handle) end
    clear(); remove_thumbnail_files()
    spawn_seq = spawn_seq + 1
    options.socket, options.thumbnail = base_socket .. "_" .. spawn_seq, base_thumbnail .. "_" .. spawn_seq
    spawned, real_w, real_h, last_real_w, last_real_h = false, nil, nil, nil, nil
    last_tone_mapping, last_seek_time, thumb_timestamp = nil, nil, nil
    if info_timer then info_timer:kill(); info_timer = nil end
    calc_dimensions()
    local page_url = get_online_page_url()
    apply_bili_dims(page_url)
    info(effective_w, effective_h)
    if not disabled and page_url then start_online_sprite_fetch() end
end)
mp.register_event("shutdown", function()
    sprite_handle = abort_handle(sprite_handle)
    run("quit")
    spawn_handle = abort_handle(spawn_handle)
    remove_thumbnail_files()
end)
mp.register_idle(watch_changes)
