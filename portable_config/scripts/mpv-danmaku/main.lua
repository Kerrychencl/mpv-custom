-- mpv-danmaku/main.lua
-- Bilibili / YouTube (B2Y) / 外部 XML & ASS 彈幕主控模組 (secondary-sid 獨立掛載)
local mp = require 'mp'
local utils = require 'mp.utils'
local ok_ui, ui = pcall(require, 'ui_kit')
if not ok_ui then
    local base = debug.getinfo(1, 'S').source:match('^@(.+)[/\\]scripts[/\\]')
    if base then package.path = base .. '/script-modules/?.lua;' .. package.path end
    ui = require 'ui_kit'
end

local directory = mp.get_script_directory()
local config_dir = mp.command_native({"expand-path", "~~/"})
local mpv_root = mp.command_native({"expand-path", "~~/.."})
local out_directory = os.getenv("TEMP") or utils.join_path(os.getenv("USERPROFILE") or "", "AppData\\Local\\Temp")
local settings_path = utils.join_path(config_dir, "danmaku_settings.json")
local filter_json = utils.join_path(config_dir, "danmaku_filters.json")
local filter_txt = utils.join_path(config_dir, "danmaku_filters.txt")
local py_cmd = ui.get_python()
local py_path = utils.join_path(directory, "danmaku2ass.py")
local b2y_py = utils.join_path(directory, "b2y_search.py")
local pick_py = utils.join_path(directory, "pick_file.py")

local local_ytdlp = utils.join_path(mpv_root, "yt-dlp.exe")
local ytdlp_cmd = utils.file_info(local_ytdlp) and local_ytdlp or "yt-dlp"
local proc_pid = tostring((utils.getpid and utils.getpid()) or "")
local cookie_path = utils.join_path(os.getenv("TEMP") or utils.join_path(config_dir, "cache"),
    proc_pid ~= "" and ("mpv_active_cookies_" .. proc_pid .. ".txt") or "mpv_active_cookies.txt")

local SETTINGS_DEFAULT = {
    enabled = true, display_area = 0.75, opacity = 0.80, fontsize_pct = 1.00,
    speed_seconds = 10.0, sync_speed = false, font = "SimHei", bold = 1,
    outline_type = "zhongmu", pakku = true, anti_overlap = true,
}

local file_gen, status_gen = 0, 0
local source_file, xmlfile, assfile, metafile, danmaku_track_id, pending_setsub_msg = nil, nil, nil, nil, nil, nil
local last_source_tag = ""
local created_files, sibling_danmakus, sibling_danmaku_index = {}, {}, 0
local is_loading, is_converting, is_file_active, early_cid_loading = false, false, false, false

local convert_and_mount, load_danmaku_by_cid, load_bilibili_danmaku, setsub, unloadsub

local function normalize_path(p)
    return p and p:gsub("[/\\]+", "\\"):lower() or ""
end

local function file_exists(p)
    if not p or p == "" then return false end
    local info = utils.file_info(p)
    if info and info.is_file then return true end
    local f = io.open(p, "r")
    if f then f:close(); return true end
    return false
end

local function get_filter_path()
    return file_exists(filter_json) and filter_json or filter_txt
end

local function get_active_cookie_path()
    local cf = mp.get_property("cookies-file", "")
    if cf and cf ~= "" and file_exists(cf) then return cf end
    return file_exists(cookie_path) and cookie_path or nil
end

local function extract_bili_id(str)
    if not str or str == "" then return nil end
    local bv = str:match("bilibili%.com/video/([Bb][Vv]1[%w]+)")
        or str:match("^([Bb][Vv]1[%w]+)%f[%W]")
        or str:match("[^%w]([Bb][Vv]1[%w]+)%f[%W]")
    if bv and #bv == 12 then return bv end
    return str:match("bilibili%.com/video/([Aa][Vv]%d+)")
        or str:match("^([Aa][Vv]%d%d%d%d%d+)%f[%W]")
        or str:match("[^%w]([Aa][Vv]%d%d%d%d%d+)%f[%W]")
end

local function run_subproc(args, cb)
    mp.command_native_async({
        name = 'subprocess', playback_only = false, capture_stdout = true, capture_stderr = true, args = args,
    }, cb)
end

local function is_bili_live_stream()
    local combined = ((mp.get_property("path") or "") .. " " .. (mp.get_property("stream-open-filename") or "")):lower()
    return (combined:find("live%.bilibili%.com") or combined:find("/live_") or combined:find("/live%-bvc")
        or combined:find("/live%-") or combined:find("/live/") or combined:find("gotcha")
        or (combined:find("[?&]os=mcdn") and (combined:find("live") or combined:find("bvc")))) ~= nil
end

local function extract_bili_cid()
    if is_bili_live_stream() then return nil end
    local path, stream_path = mp.get_property("path", ""), mp.get_property("stream-open-filename", "")
    local cid = path:match("[?&]cid=(%d+)") or stream_path:match("[?&]cid=(%d+)")
        or stream_path:match("/upgcxcode/%d+/%d+/(%d+)/")
        or stream_path:match("/(%d+)[%-_][%w%-]+%.m4s")
        or stream_path:match("/(%d+)[%-_][%w%-]+%.mp4")
    if cid and cid ~= "" then return cid end

    local ytdl_raw = mp.get_property("user-data/mpv/ytdl/json-subprocess-result")
    local res = (ytdl_raw and ytdl_raw ~= "") and utils.parse_json(ytdl_raw) or nil
    local data = (res and res.stdout) and utils.parse_json(res.stdout) or nil
    if not data then return nil end
    if data.subtitles and data.subtitles.danmaku then
        for _, item in ipairs(data.subtitles.danmaku) do
            local c = item.url and item.url:match("comment%.bilibili%.com/(%d+)%.xml")
            if c then return c end
        end
    end
    for _, fmt in ipairs(data.formats or {}) do
        local u = fmt.url or ""
        local c = u:match("/upgcxcode/%d+/%d+/(%d+)/") or u:match("/(%d+)[%-_][%w%-]+%.m4s")
        if c then return c end
    end
    return nil
end

local function is_internal_file(fn)
    if not fn or fn == "" then return true end
    if fn:find("^edl://") or fn:find("^memory://") or fn:find("^https?://") then return true end
    local norm = normalize_path(fn)
    return (assfile and norm == normalize_path(assfile)) or norm:match("_danmaku_active%.ass$") ~= nil
end

local function get_settings()
    local s = ui.load_json(settings_path, SETTINGS_DEFAULT)
    if type(s.bold) == "boolean" then s.bold = s.bold and 1 or 0 end
    return s
end

local function make_ass_path(src_path, suffix)
    local _, filename = utils.split_path(src_path)
    local stem = (filename:match("(.+)%..+$") or filename):gsub("_danmaku_active$", ""):gsub("[^%w_%-]", "_")
    local out = utils.join_path(out_directory, stem .. (suffix or "_danmaku_active.ass")):gsub("/", "\\")
    created_files[normalize_path(out)] = true
    created_files[out] = true
    return out, filename
end

local function make_meta_path(ass_p)
    if not ass_p or ass_p == "" then return nil end
    local mp_out = ass_p:gsub("%.[aA][sS][sS]$", "_meta.json")
    if mp_out == ass_p then mp_out = ass_p .. "_meta.json" end
    created_files[normalize_path(mp_out)] = true
    created_files[mp_out] = true
    return mp_out
end

local function publish_status(tbl)
    status_gen = status_gen + 1
    local out = {
        state = tbl.state or "idle",
        source = tbl.source or "",
        raw_count = tbl.raw_count or 0,
        filtered_count = tbl.filtered_count or 0,
        total_count = tbl.total_count or 0,
        rendered_count = tbl.rendered_count or 0,
        duration = tbl.duration or 0,
        duration_source = tbl.duration_source or "",
        bin_count = tbl.bin_count or 0,
        bin_sec = tbl.bin_sec or 0,
        max_bin = tbl.max_bin or 0,
        bins = tbl.bins or {},
        window_sec = tbl.window_sec or 10.0,
        meta_path = tbl.meta_path or "",
        message = tbl.message or "",
        gen = status_gen,
    }
    mp.set_property_native("user-data/danmaku/status", out)
end

local function publish_loaded_meta(meta_p, source_tag)
    metafile = meta_p
    last_source_tag = source_tag or last_source_tag or ""
    local parsed = nil
    if meta_p and file_exists(meta_p) then
        local f = io.open(meta_p, "r")
        if f then
            local raw = f:read("*a"); f:close()
            parsed = raw and utils.parse_json(raw) or nil
        end
    end
    if type(parsed) ~= "table" then
        publish_status({ state = "loaded", source = last_source_tag, meta_path = meta_p or "" })
        return nil
    end
    local total = tonumber(parsed.total_count) or 0
    local st = total > 0 and "loaded" or "empty"
    publish_status({
        state = st,
        source = last_source_tag,
        raw_count = tonumber(parsed.raw_count) or total,
        filtered_count = tonumber(parsed.filtered_count) or total,
        total_count = total,
        rendered_count = tonumber(parsed.rendered_count) or total,
        duration = tonumber(parsed.duration) or 0,
        duration_source = parsed.duration_source or "",
        bin_count = tonumber(parsed.bin_count) or 0,
        bin_sec = tonumber(parsed.bin_sec) or 0,
        max_bin = tonumber(parsed.max_bin) or 0,
        bins = type(parsed.bins) == "table" and parsed.bins or {},
        window_sec = tonumber(parsed.window_sec) or 10.0,
        meta_path = meta_p,
        message = total > 0 and "" or "此影片暫無彈幕",
    })
    return parsed
end

local function build_convert_args(in_p, ass_p, extra, meta_p)
    local s = get_settings()
    local dm = s.speed_seconds
    if not s.sync_speed then
        local spd = mp.get_property_number("speed", 1.0)
        if spd > 0 then dm = dm * spd end
    end
    local target_meta = meta_p or make_meta_path(ass_p)
    local args = {
        py_cmd, '-X', 'utf8', py_path,
        '-o', ass_p, '-s', '1920x1080',
        '-fs', tostring(math.floor(50 * s.fontsize_pct)),
        '-a', string.format("%.2f", s.opacity),
        '-dm', string.format("%.1f", dm),
        '-p', tostring(math.floor(1080 * (1 - s.display_area))),
        '-fn', s.font, '--bold', tostring(s.bold), '--outline-type', s.outline_type,
        s.pakku and '--pakku' or '--no-pakku',
    }
    if target_meta then
        args[#args + 1] = '--meta-out'; args[#args + 1] = target_meta
        local dur = mp.get_property_number("duration", 0) or 0
        if dur > 0 then
            args[#args + 1] = '--duration'; args[#args + 1] = string.format("%.2f", dur)
        end
    end
    if s.anti_overlap then args[#args + 1] = '-r' end
    for _, v in ipairs(extra or {}) do args[#args + 1] = v end
    local fp = get_filter_path()
    if file_exists(fp) then args[#args + 1] = '-flf'; args[#args + 1] = fp end
    if in_p then args[#args + 1] = in_p end
    return args, s, target_meta
end

local function is_ass_danmaku_file(filepath)
    if not filepath or filepath == "" or is_internal_file(filepath) then return false end
    local low = filepath:lower()
    if low:match("danmaku") or filepath:find("彈幕") or filepath:find("弹幕") or low:match("comment") then return true end
    local ff = io.open(filepath, "r")
    if not ff then return low:match("%.danmaku%.ass$") ~= nil end
    local hits, n = 0, 0
    for line in ff:lines() do
        n = n + 1
        if line:find("\\move%(") or line:find("[Dd]anmaku") or line:find("Niconvert") or line:find("R2L") then
            hits = hits + 1
            if hits >= 2 then ff:close(); return true end
        end
        if n > 100 then break end
    end
    ff:close()
    return false
end

local function get_directory_danmaku_files(dir)
    local res = {}
    local files = (dir and dir ~= "") and utils.readdir(dir, "files") or nil
    if not files then return res end
    for _, f in ipairs(files) do
        local low = f:lower()
        local full = utils.join_path(dir, f)
        if low:match("%.xml$") or low:match("%.danmaku%.ass$") or low:match("%.d%-art%.xml$") or low:match("%.bilibili%.xml$")
            or (low:match("%.ass$") and is_ass_danmaku_file(full)) then
            res[#res + 1] = full
        end
    end
    table.sort(res)
    return res
end

local function clean_stem_name(name)
    if not name then return "" end
    return name
        :gsub("[%s_%-%.][Cc][Mm][Pp]$", "")
        :gsub("%s*[【%[][Cc][Oo][Mm][Pp][Rr][Ee][Ss][Ss][Ee][Dd][】%]]", ""):gsub("_compressed$", "")
        :gsub("%s*[【%[][0-9]+[pP][】%]]", "")
        :gsub("%s*%([0-9]+%)$", ""):gsub("_[0-9]+$", "")
end

local function select_sibling_index(path)
    local norm = normalize_path(path)
    for i, df in ipairs(sibling_danmakus) do
        if normalize_path(df) == norm then sibling_danmaku_index = i; return end
    end
end

local function find_sibling_danmaku(video_path)
    if not video_path or video_path == "" or video_path:match("^%a+://") then
        sibling_danmakus, sibling_danmaku_index = {}, 0
        return nil
    end
    local dir, filename = utils.split_path(video_path)
    if not dir or not filename then return nil end
    local stem = filename:match("(.+)%..+$") or filename
    sibling_danmakus = get_directory_danmaku_files(dir)

    local function probe_stems(base, exts, check_ass)
        for _, ext in ipairs(exts) do
            local c = utils.join_path(dir, base .. ext)
            if file_exists(c) and (not check_ass or not c:lower():match("%.ass$") or is_ass_danmaku_file(c)) then
                select_sibling_index(c); return c
            end
        end
    end

    local exact = probe_stems(stem, { ".xml", ".danmaku.xml", ".danmaku.ass", ".bilibili.xml", ".d-art.xml", ".zh.xml", ".sc.xml", ".ass" }, true)
        or probe_stems(utils.join_path("danmaku", stem), { ".xml", ".ass" }, true)
    if exact then return exact end

    local cstem = clean_stem_name(stem)
    if cstem ~= stem and cstem ~= "" then
        local fuzzy = probe_stems(cstem, { ".xml", ".danmaku.xml", ".danmaku.ass", ".bilibili.xml", ".d-art.xml", ".ass" }, false)
        if fuzzy then return fuzzy end
    end

    for idx, c in ipairs(sibling_danmakus) do
        local _, fn = utils.split_path(c)
        local cs = fn:match("(.+)%..+$") or fn
        local ccs = clean_stem_name(cs)
        if stem:find(cs, 1, true) or cs:find(stem, 1, true) or (cstem ~= "" and (cstem:find(ccs, 1, true) or ccs:find(cstem, 1, true))) then
            sibling_danmaku_index = idx; return c
        end
    end
    if #sibling_danmakus == 1 then sibling_danmaku_index = 1; return sibling_danmakus[1] end
    return nil
end

local function cycle_sibling_danmaku()
    local cur = mp.get_property("path") or ""
    if cur == "" or cur:match("^%a+://") then return mp.osd_message("[彈幕] 目前播放非本機影片，無法切換同目錄彈幕", 2.0) end
    local dir = utils.split_path(cur)
    if not dir then return mp.osd_message("[彈幕] 無法獲取當前影片目錄", 2.0) end
    sibling_danmakus = get_directory_danmaku_files(dir)
    if #sibling_danmakus == 0 then return mp.osd_message("[彈幕] 同目錄下未發現其他 XML/ASS 彈幕檔案", 2.0) end
    if #sibling_danmakus == 1 then
        local _, fn = utils.split_path(sibling_danmakus[1])
        return mp.osd_message("[彈幕] 同目錄下僅有此彈幕檔案:\n" .. fn, 2.5)
    end
    if source_file then select_sibling_index(source_file) end
    sibling_danmaku_index = (sibling_danmaku_index % #sibling_danmakus) + 1
    local target = sibling_danmakus[sibling_danmaku_index]
    local _, fn = utils.split_path(target)
    convert_and_mount(target, "sibling", string.format("[彈幕] 已切換同目錄彈幕 (%d/%d):\n%s", sibling_danmaku_index, #sibling_danmakus, fn))
end

local function find_active_external_sub()
    local tracks = mp.get_property_native("track-list") or {}
    local sec_id, pri_id, fallback = tostring(mp.get_property("secondary-sid")), tostring(mp.get_property("sid")), nil
    for _, t in ipairs(tracks) do
        local fn = t.type == "sub" and t.external and t["external-filename"]
        if fn and not is_internal_file(fn) then
            if tostring(t.id) == sec_id then return fn end
            if tostring(t.id) == pri_id and not fallback then fallback = fn end
        end
    end
    return fallback
end

local function mount_ass_track(opts)
    opts = opts or {}
    local prev_sid = mp.get_property("sid")
    local vis = opts.preserve_vis ~= nil and opts.preserve_vis or get_settings().enabled
    mp.commandv("sub-add", assfile, "auto")
    local gen = file_gen
    mp.add_timeout(opts.delay or 0.1, function()
        if gen ~= file_gen or not assfile then return end
        local tracks = mp.get_property_native("track-list") or {}
        local norm_ass, tid = normalize_path(assfile), nil
        for _, t in ipairs(tracks) do
            if t.type == "sub" and normalize_path(t["external-filename"]) == norm_ass then tid = t.id; break end
        end
        if not tid then
            for _, t in ipairs(tracks) do
                if t.type == "sub" and t["external-filename"] and normalize_path(t["external-filename"]):match("_danmaku_active%.ass$") then
                    tid = t.id; break
                end
            end
        end
        if tid then
            danmaku_track_id = tostring(tid)
            mp.set_property("secondary-sid", danmaku_track_id)
            mp.set_property("user-data/danmaku/track-id", danmaku_track_id)
            mp.set_property_native("user-data/danmaku/present", true)
            mp.set_property_bool("secondary-sub-visibility", vis)
            if mp.get_property("sid") == danmaku_track_id then
                mp.set_property("sid", (prev_sid and prev_sid ~= "no" and prev_sid ~= danmaku_track_id) and prev_sid or "no")
            end
            if opts.clean_raw_xml then
                for _, t in ipairs(tracks) do
                    if t.type == "sub" and tostring(t.id) ~= danmaku_track_id and t.external
                        and (t.lang == "danmaku" or (t.title and t.title:lower() == "danmaku")) then
                        mp.commandv("sub-remove", t.id)
                    end
                end
            end
        end
        if opts.msg then mp.osd_message(opts.msg, opts.msg_dur or 2.5) end
    end)
end

setsub = function(custom_msg)
    if not assfile then return end
    if not is_file_active then pending_setsub_msg = custom_msg or true; return end
    mount_ass_track({
        delay = 0.1, clean_raw_xml = true,
        msg = custom_msg or "彈幕載入完成 (按 b 開關彈幕 ｜ 按 d 開啟彈幕設定 ｜ 按 Alt+y 開啟 B2Y 面板)",
    })
end

local function remove_current_track()
    if danmaku_track_id then mp.commandv("sub-remove", danmaku_track_id); danmaku_track_id = nil end
end

convert_and_mount = function(in_path, source_tag, custom_msg, callback)
    if not in_path or in_path == "" or is_converting or in_path:match("_danmaku_active%.ass$") then return end
    if assfile and normalize_path(in_path) == normalize_path(assfile) then return end
    is_converting = true
    source_file, xmlfile = in_path, in_path
    last_source_tag = source_tag or "external"
    local filename
    assfile, filename = make_ass_path(in_path, "_danmaku_active.ass")
    publish_status({ state = "converting", source = last_source_tag, message = "正在解析與排版彈幕..." })
    mp.osd_message("[彈幕] 正在載入並解析彈幕...", 1.5)

    local args, s, meta_p = build_convert_args(source_file, assfile)
    local gen = file_gen
    run_subproc(args, function(_, res)
        if gen ~= file_gen then return end
        is_converting = false
        if res and res.status == 0 then
            remove_current_track()
            local meta = publish_loaded_meta(meta_p, last_source_tag)
            local cnt_tag = (meta and meta.total_count) and string.format("共 %d 條 ｜ ", meta.total_count) or ""
            local msg = custom_msg or string.format("[彈幕] 外部彈幕載入完成！\n(%sPakku智能合併: %s ｜ 字號: %d%% ｜ 區域: %d%%)",
                cnt_tag, s.pakku and "開啟" or "關閉", math.floor(s.fontsize_pct * 100), math.floor(s.display_area * 100))
            setsub(msg)
            mp.set_property_native("user-data/b2y/info", { status = "external", title = filename, source_file = source_file, candidates = {} })
            if callback then callback(true) end
        else
            publish_status({ state = "error", source = last_source_tag, message = "外部彈幕轉換失敗" })
            mp.osd_message("[彈幕] 外部彈幕轉換失敗，請確認檔案格式是否正確", 3.0)
            if callback then callback(false) end
        end
    end)
end

local function reconvert_danmaku()
    if is_converting then return end
    if not source_file then source_file = find_active_external_sub() end
    if not source_file then return mp.osd_message("[彈幕] 未載入任何彈幕檔案，無法轉換", 2.0) end
    if not assfile then assfile = make_ass_path(source_file, "_danmaku_active.ass") end

    is_converting = true
    publish_status({ state = "converting", source = last_source_tag, message = "正在重新排版彈幕..." })
    local args, s, meta_p = build_convert_args(source_file, assfile)
    local gen = file_gen
    run_subproc(args, function(_, res)
        if gen ~= file_gen then return end
        is_converting = false
        if res and res.status == 0 then
            local vis = mp.get_property_bool("secondary-sub-visibility", true)
            remove_current_track()
            publish_loaded_meta(meta_p, last_source_tag)
            mount_ass_track({
                delay = 0.08, preserve_vis = vis, msg_dur = 2.0,
                msg = string.format("[彈幕] 彈幕已重新轉換 (防重疊: %s ｜ Pakku: %s ｜ 字號: %d%% ｜ 區域: %d%%)",
                    s.anti_overlap and "開啟" or "關閉", s.pakku and "開啟" or "關閉", math.floor(s.fontsize_pct * 100), math.floor(s.display_area * 100)),
            })
        else
            publish_status({ state = "error", source = last_source_tag, message = "彈幕重新轉換失敗" })
            mp.osd_message("[彈幕] 重新轉換失敗", 2.0)
        end
    end)
end

local function handle_downloaded(vid)
    local py = "import sys,glob,os;d,v=sys.argv[1],sys.argv[2];fs=[f for f in glob.glob(os.path.join(d,'*.xml')) if os.path.isfile(f)];m=[f for f in fs if v and v.lower() in f.lower()];t=m or fs;print(max(t,key=os.path.getmtime) if t else '')"
    local gen = file_gen
    run_subproc({ py_cmd, '-X', 'utf8', '-c', py, out_directory, vid or "" }, function(ok, res)
        if gen ~= file_gen then return end
        local path = (ok and res and res.status == 0 and res.stdout) and res.stdout:gsub("%s+$", "") or ""
        if path == "" then
            publish_status({ state = "empty", source = "bilibili_native", message = "未找到下載的彈幕檔案" })
            return
        end
        source_file, xmlfile = path, path
        assfile = make_ass_path(path, ".ass")
        created_files[normalize_path(source_file)] = true
        publish_status({ state = "converting", source = "bilibili_native", message = "正在解析 B 站彈幕..." })
        local args, _, meta_p = build_convert_args(source_file, assfile)
        run_subproc(args, function(_, r2)
            if gen ~= file_gen then return end
            if r2 and r2.status == 0 then
                publish_loaded_meta(meta_p, "bilibili_native")
                setsub()
            else
                publish_status({ state = "error", source = "bilibili_native", message = "B 站彈幕轉換失敗" })
            end
        end)
    end)
end

local CACHE_TTL_SEC = 300

local function is_cache_fresh(p, ttl)
    if not p or p == "" then return false end
    local info = utils.file_info(p)
    if not (info and info.is_file and info.size and info.size > 0 and info.mtime) then
        return false
    end
    local age = os.time() - info.mtime
    return age >= 0 and age < (ttl or CACHE_TTL_SEC)
end

load_danmaku_by_cid = function(cid, callback, force_refresh)
    if not cid or cid == "" or is_loading or is_converting then return end
    local safe_cid = tostring(cid):match("%d+")
    if not safe_cid then return end
    local cached_xml = utils.join_path(out_directory, "bilibili_cid_" .. safe_cid .. ".xml"):gsub("/", "\\")
    local target_ass = utils.join_path(out_directory, "bilibili_cid_" .. safe_cid .. "_danmaku_active.ass"):gsub("/", "\\")
    created_files[normalize_path(cached_xml)] = true
    created_files[cached_xml] = true
    created_files[normalize_path(target_ass)] = true
    created_files[target_ass] = true

    local function publish_cid_info()
        mp.set_property_native("user-data/b2y/info", {
            status = "bilibili_cid", cid = safe_cid, title = mp.get_property("media-title") or ("CID: " .. safe_cid), candidates = {},
        })
    end
    if not force_refresh and is_cache_fresh(cached_xml, CACHE_TTL_SEC) then
        convert_and_mount(cached_xml, "bilibili_cid", string.format("[彈幕] 已載入 B 站快取彈幕 (CID: %s)", safe_cid), callback)
        return publish_cid_info()
    end

    is_loading = true
    last_source_tag = "bilibili_cid"
    publish_status({ state = "loading", source = "bilibili_cid", message = "正在獲取 B 站彈幕..." })
    mp.osd_message(string.format("[彈幕] 正在獲取 B 站彈幕 (CID: %s)...", safe_cid), 2.5)
    local extra = { '--cid', safe_cid, '--save-xml', cached_xml }
    if file_exists(cookie_path) then extra[#extra + 1] = '--cookies'; extra[#extra + 1] = cookie_path end
    local args, s, meta_p = build_convert_args(nil, target_ass, extra)

    local gen = file_gen
    run_subproc(args, function(_, res)
        if gen ~= file_gen then return end
        is_loading = false
        if res and res.status == 0 and file_exists(target_ass) then
            source_file, xmlfile, assfile = cached_xml, cached_xml, target_ass
            remove_current_track()
            local meta = publish_loaded_meta(meta_p, "bilibili_cid")
            local cnt_tag = (meta and meta.total_count) and string.format("共 %d 條 ｜ ", meta.total_count) or ""
            setsub(string.format("[彈幕] B 站彈幕載入完成 (CID: %s)！\n(%sPakku智能合併: %s ｜ 字號: %d%% ｜ 區域: %d%%)",
                safe_cid, cnt_tag, s.pakku and "開啟" or "關閉", math.floor(s.fontsize_pct * 100), math.floor(s.display_area * 100)))
            publish_cid_info()
        else
            mp.msg.warn(string.format("[mpv-danmaku] 透過 CID: %s 線上下載彈幕失敗，自動啟動備援解析", safe_cid))
            local path = mp.get_property("path") or ""
            if path:find("bilibili%.com") or path:find("b23%.tv") then load_bilibili_danmaku(path)
            else
                publish_status({ state = "error", source = "bilibili_cid", message = "獲取 B 站彈幕失敗" })
                mp.osd_message(string.format("[彈幕] 獲取 B 站彈幕失敗 (CID: %s)", safe_cid), 3.0)
            end
            if callback then callback(false) end
        end
    end)
end

load_bilibili_danmaku = function(biliurl)
    if is_loading then return end
    is_loading = true
    last_source_tag = "bilibili_native"
    publish_status({ state = "loading", source = "bilibili_native", message = "正在下載 B 站彈幕..." })
    local vid = extract_bili_id(biliurl) or ""
    local args = { ytdlp_cmd }
    local ck = get_active_cookie_path()
    if ck then args[#args + 1] = "--cookies"; args[#args + 1] = ck end
    for _, v in ipairs({ biliurl, '--skip-download', '--write-subs', '--force-overwrites', '--retries', '3', '--paths', out_directory }) do
        args[#args + 1] = v
    end
    mp.osd_message("正在獲取 B 站彈幕...", 2.0)
    local gen = file_gen
    run_subproc(args, function(_, res)
        if gen ~= file_gen then return end
        is_loading = false
        if res and res.status == 0 then
            handle_downloaded(vid)
            mp.set_property_native("user-data/b2y/info", {
                status = "bilibili_native", bvid = vid, title = mp.get_property("media-title") or vid, candidates = {},
            })
        else
            publish_status({ state = "error", source = "bilibili_native", message = "下載 B 站彈幕失敗" })
        end
    end)
end

local function b2y_base_args(title, dur, extra)
    local args = { py_cmd, '-X', 'utf8', b2y_py, '--title', title, '--duration', tostring(math.floor(dur)), '--work-dir', out_directory, '--ytdlp', ytdlp_cmd }
    for _, v in ipairs(extra or {}) do args[#args + 1] = v end
    local ck = get_active_cookie_path()
    if ck then args[#args + 1] = '--cookies'; args[#args + 1] = ck end
    return args
end

local function trigger_b2y(override_bvid, check_clipboard, custom_query)
    if is_loading then return end
    is_loading = true
    local title = custom_query or mp.get_property("media-title") or ""
    local dur = mp.get_property_number("duration", 0)
    local target_bvid = override_bvid
    if (not target_bvid or target_bvid == "") and check_clipboard then
        local m = extract_bili_id(mp.get_property("clipboard/text") or "")
        if m then
            target_bvid = m
            mp.osd_message("[B2Y] 偵測到剪貼簿 B 站序號: " .. target_bvid .. "\n正在獲取彈幕...", 2.5)
        end
    end
    if not target_bvid and (title == "" or title:match("^https?://")) then is_loading = false; return end

    last_source_tag = "b2y"
    publish_status({ state = "loading", source = "b2y", message = "正在檢索並匹配 B 站彈幕..." })
    mp.osd_message("[B2Y] 正在檢索並匹配 B 站彈幕...", 2.0)
    local extra = (target_bvid and target_bvid ~= "") and { '--bvid', target_bvid } or nil
    local gen = file_gen
    run_subproc(b2y_base_args(title, dur, extra), function(ok, res)
        if gen ~= file_gen then return end
        is_loading = false
        local data = (ok and res and res.status == 0 and res.stdout) and utils.parse_json(res.stdout) or nil
        if not data then
            publish_status({ state = "error", source = "b2y", message = "B2Y 彈幕匹配逾時或失敗" })
            return mp.osd_message("[B2Y] 彈幕匹配逾時或失敗", 2.5)
        end
        if data.status ~= "ok" or not data.xml_path then
            local msg = data.message or "未在 B 站搜尋到相符彈幕"
            publish_status({ state = "empty", source = "b2y", message = msg })
            mp.osd_message("[B2Y] " .. msg .. " (可按 Alt+y 開啟面板手動匹配)", 3.0)
            return mp.set_property_native("user-data/b2y/info", {
                status = "not_found", yt_title = mp.get_property("media-title") or "",
                yt_duration = dur, message = msg, candidates = data.candidates or {},
            })
        end

        source_file, xmlfile = data.xml_path, data.xml_path
        assfile = make_ass_path(source_file, ".ass")
        created_files[normalize_path(source_file)] = true
        mp.set_property_native("user-data/b2y/info", {
            status = "ok", yt_title = mp.get_property("media-title") or "", yt_duration = dur,
            bvid = data.bvid or target_bvid or "", title = data.title or data.bvid or "",
            author = data.author or "", danmaku = data.danmaku or 0,
            duration = data.duration or "", candidates = data.candidates or {},
        })
        if data.bvid then mp.commandv("script-message", "sponsorblock-load-bvid", data.bvid) end

        publish_status({ state = "converting", source = "b2y", message = "正在解析匹配的 B 站彈幕..." })
        local args, _, meta_p = build_convert_args(source_file, assfile)
        run_subproc(args, function(cok, cres)
            if gen ~= file_gen then return end
            if cok and cres and cres.status == 0 then
                local meta = publish_loaded_meta(meta_p, "b2y")
                setsub()
                local cnt = (meta and meta.total_count) or data.danmaku or 0
                mp.osd_message(string.format("[B2Y] 成功匹配 B 站彈幕！\n%s\n(%s | %d 條彈幕)",
                    ui.utf8_truncate(data.title or "", 20), data.bvid or "", cnt), 3.5)
            else
                publish_status({ state = "error", source = "b2y", message = "彈幕轉換 ASS 失敗" })
                mp.osd_message("[B2Y] 彈幕轉換 ASS 失敗", 2.0)
            end
        end)
    end)
end

local function search_candidates_only(keyword)
    if is_loading then return end
    is_loading = true
    mp.osd_message("[B2Y] 正在搜尋 B 站候選影片...", 2.0)
    local gen = file_gen
    run_subproc(b2y_base_args(keyword, mp.get_property_number("duration", 0), { '--search-only' }), function(ok, res)
        if gen ~= file_gen then return end
        is_loading = false
        local data = (ok and res and res.status == 0 and res.stdout) and utils.parse_json(res.stdout) or nil
        if data and data.candidates then
            local cur = mp.get_property_native("user-data/b2y/info") or {}
            cur.candidates, cur.search_query = data.candidates, data.query or keyword
            mp.set_property_native("user-data/b2y/info", cur)
            mp.osd_message(string.format("[B2Y] 找到 %d 個相關 B 站影片", #data.candidates), 2.5)
        end
    end)
end

local function pick_external_danmaku()
    local cur = mp.get_property("path") or ""
    local init_dir = (cur ~= "" and not cur:match("^%a+://")) and (utils.split_path(cur) or "") or ""
    local tmp_out = utils.join_path(out_directory, "picked_danmaku_" .. os.time() .. ".txt")
    mp.osd_message("[彈幕] 請在開啟的視窗中選取外部彈幕/字幕檔案...", 3.0)
    run_subproc({ py_cmd, '-X', 'utf8', pick_py, '--dir', init_dir:gsub('[/\\]+$', ''), '--out', tmp_out }, function(ok, res)
        local chosen = nil
        local f = io.open(tmp_out, "rb")
        if f then chosen = f:read("*a"); f:close(); os.remove(tmp_out) end
        if (not chosen or chosen == "") and ok and res then chosen = res.stdout end
        chosen = chosen and chosen:gsub('^%s*"?', ''):gsub('"?%s*$', '') or ""
        if chosen ~= "" and file_exists(chosen) then
            local _, fn = utils.split_path(chosen)
            if chosen:lower():match("%.[xja][ms][lo]n?$") and (chosen:lower():match("%.xml$") or chosen:lower():match("%.json$") or chosen:lower():match("%.ass$")) then
                convert_and_mount(chosen, "picked_file", "[彈幕] 成功載入外部彈幕:\n" .. (fn or chosen))
            else
                mp.commandv("sub-add", chosen, "select")
                mp.osd_message("[字幕] 已成功掛載字幕:\n" .. (fn or chosen), 3.0)
            end
        else
            mp.osd_message("[彈幕] 已取消選取外部檔案", 1.5)
        end
    end)
end

local function load_external_danmaku()
    local clip = (mp.get_property("clipboard/text") or ""):gsub('^%s*["\']?', ''):gsub('["\']?%s*$', '')
    if (clip:lower():match("%.xml$") or clip:lower():match("%.ass$")) and file_exists(clip) then
        return convert_and_mount(clip, "clipboard", "[彈幕] 已從剪貼簿路徑載入外部彈幕！")
    end
    local bili_id = extract_bili_id(clip)
    if bili_id then return load_bilibili_danmaku("https://www.bilibili.com/video/" .. bili_id) end
    local sub = find_active_external_sub()
    if sub then return convert_and_mount(sub, "active_track", "[彈幕] 已將當前外掛字幕接管為彈幕控制！") end
    pick_external_danmaku()
end

local function convert_active_sub()
    local sub = find_active_external_sub()
    if sub then convert_and_mount(sub, "active_track", "[彈幕] 已將當前外掛字幕接管為彈幕控制！")
    else mp.osd_message("[彈幕] 當前無外掛字幕可接管為彈幕", 2.0) end
end

local function on_track_list_changed(_, tracks)
    if not tracks or is_converting then return end
    for _, t in ipairs(tracks) do
        local fn = t.type == "sub" and t.external and t["external-filename"]
        if fn and not is_internal_file(fn) and file_exists(fn) then
            local low = fn:lower()
            if low:match("%.xml$") then
                mp.commandv("sub-remove", t.id)
                return convert_and_mount(fn, "drag_drop_xml", "[彈幕] 已載入並轉換外部 XML 彈幕！")
            elseif low:match("%.ass$") and is_ass_danmaku_file(fn) then
                mp.commandv("sub-remove", t.id)
                return convert_and_mount(fn, "drag_drop_ass", "[彈幕] 已接管外部 ASS 彈幕 (Pakku智能合併已套用)")
            end
        end
    end
end

local ai_zh_auto_muted = false
local function mute_initial_ai_zh_sub()
    if ai_zh_auto_muted then return end
    local sid = mp.get_property("sid", "no")
    if not sid or sid == "no" or sid == "" then return end
    for _, t in ipairs(mp.get_property_native("track-list") or {}) do
        if t.type == "sub" and tostring(t.id) == tostring(sid) then
            if (t.lang or ""):lower() == "ai-zh" then
                ai_zh_auto_muted = true
                mp.set_property("sid", "no")
                mp.msg.info("[mpv-danmaku] 已將開片自動選中的 B 站 AI 中文字幕 (ai-zh) 切回關閉，待手動開啟")
            end
            break
        end
    end
end

unloadsub = function()
    file_gen = file_gen + 1
    remove_current_track()
    mp.set_property("secondary-sid", "no")
    source_file, xmlfile, assfile, metafile, pending_setsub_msg = nil, nil, nil, nil, nil
    last_source_tag = ""
    is_loading, is_converting, is_file_active, early_cid_loading = false, false, false, false
    ai_zh_auto_muted = false
    mp.set_property_native("options/sub-file-paths", "")
    mp.set_property("sub-auto", "fuzzy")
    mp.set_property("user-data/danmaku/track-id", "")
    mp.set_property_native("user-data/danmaku/present", false)
    publish_status({ state = "idle" })
    mp.set_property_native("user-data/b2y/info", {})
end

local function on_file_loaded(force_refresh)
    local force = (force_refresh == true)
    is_file_active = true
    mute_initial_ai_zh_sub()
    if pending_setsub_msg and assfile and file_exists(assfile) then
        local msg = type(pending_setsub_msg) == "string" and pending_setsub_msg or nil
        pending_setsub_msg = nil
        return setsub(msg)
    end
    if is_loading or is_converting or danmaku_track_id then return end

    local opt_cid = mp.get_opt("cid")
    if opt_cid and opt_cid ~= "" then return load_danmaku_by_cid(opt_cid, nil, force) end

    for _, t in ipairs(mp.get_property_native("track-list") or {}) do
        if t.lang == "danmaku" and t["external-filename"] then
            local cid = t["external-filename"]:match("[/\\](%d-)%.xml$")
            if cid and cid ~= "" then
                if t.id then mp.commandv("sub-remove", t.id) end
                return load_danmaku_by_cid(cid, nil, force)
            end
        end
    end

    local path = mp.get_property("path") or ""
    local url_cid = path:match("[?&]cid=(%d+)")
    if url_cid and url_cid ~= "" then return load_danmaku_by_cid(url_cid, nil, force) end

    local low = path:lower()
    if low:match("http") and (low:match("bilibili%.com") or low:match("b23%.tv")) then
        if is_bili_live_stream() then
            mp.msg.info("[mpv-danmaku] 偵測到 B 站直播串流，不加載無關彈幕")
            return unloadsub()
        end
        local cid = extract_bili_cid()
        if cid and cid ~= "" then return load_danmaku_by_cid(cid, nil, force) end
        return load_bilibili_danmaku(path)
    elseif low:match("http") and (low:match("youtube%.com") or low:match("youtu%.be")) then
        return trigger_b2y(nil, false)
    else
        local sibling = find_sibling_danmaku(path)
        if sibling then convert_and_mount(sibling, "sibling", "[彈幕] 已自動載入同名外部彈幕！") end
    end
end

mp.add_hook("on_load", 25, function()
    if is_bili_live_stream() then return end
    local path = mp.get_property("path", "")
    local lpath = path:lower()
    if lpath:find("youtube%.com") or lpath:find("youtu%.be") then return end
    local target = (lpath .. " " .. mp.get_property("stream-open-filename", "")):lower()
    local is_bili = target:find("bilibili%.com") or target:find("b23%.tv") or target:find("bilivideo%.com") or target:find("/upgcxcode/")
    if is_bili and not early_cid_loading and not danmaku_track_id and not is_loading then
        local cid = extract_bili_cid()
        if cid and cid ~= "" then
            early_cid_loading = true
            mp.msg.info(string.format("[mpv-danmaku] on_load 預先提取到 B 站 CID: %s，提前啟動彈幕解析", cid))
            load_danmaku_by_cid(cid)
        end
    end
end)

mp.observe_property("track-list", "native", on_track_list_changed)
mp.register_event("start-file", function()
    is_file_active, pending_setsub_msg, early_cid_loading = false, nil, false
    ai_zh_auto_muted = false
    mp.set_property("user-data/danmaku/track-id", "")
    mp.set_property_native("user-data/danmaku/present", false)
    if not is_loading and not is_converting then publish_status({ state = "idle" }) end
end)
mp.register_event("file-loaded", function() on_file_loaded(false) end)
mp.register_event("end-file", unloadsub)
mp.register_event("shutdown", function()
    for p in pairs(created_files) do os.remove(p); os.remove(p .. ".part") end
end)

mp.add_key_binding("B", "reload-danmaku", function() unloadsub(); on_file_loaded(true) end)
mp.add_key_binding(nil, "load-external-danmaku", load_external_danmaku)
mp.add_key_binding(nil, "pick-external-danmaku", pick_external_danmaku)
mp.add_key_binding(nil, "cycle-sibling-danmaku", cycle_sibling_danmaku)
mp.add_key_binding(nil, "convert-active-sub", convert_active_sub)
mp.add_key_binding(nil, "b2y-match", function() trigger_b2y(nil, true) end)

mp.register_script_message("danmaku-reconvert", reconvert_danmaku)
mp.register_script_message("load-external-danmaku", load_external_danmaku)
mp.register_script_message("pick-external-danmaku", pick_external_danmaku)
mp.register_script_message("cycle-sibling-danmaku", cycle_sibling_danmaku)
mp.register_script_message("convert-active-sub", convert_active_sub)
mp.register_script_message("b2y-match", function(bvid) trigger_b2y(bvid, false) end)
mp.register_script_message("b2y-select-candidate", function(bvid) trigger_b2y(bvid, false) end)
mp.register_script_message("b2y-search", search_candidates_only)
mp.register_script_message("b2y-manual-clipboard", function() trigger_b2y(nil, true) end)
mp.register_script_message("b2y-unload", function() unloadsub(); mp.osd_message("[B2Y] 已解除並關閉當前彈幕", 2.0) end)
mp.register_script_message("load-danmaku", function(cid) load_danmaku_by_cid(cid) end)
mp.register_script_message("load-cid", function(cid) load_danmaku_by_cid(cid) end)
