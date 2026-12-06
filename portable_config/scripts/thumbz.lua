-- thumbz.lua: 160x90 rounded-corner BGRA cover generator for ModernZ folder/playlist menus (Windows).
-- Seekbar previews are handled by thumbfast.lua; thumbz announces disabled=true so ModernZ enables covers.

local utils = require "mp.utils"

local o = {
    max_width = 200, max_height = 200, hidpi = true, display_scale = 1,
    precise = "yes", rest_delay = 0.05, exact_below = 30,
    storyboard = 120, storyboard_gap = 5, cache_size = 200,
    hwdec = "auto", threads = 2, scaler = "bilinear", tone_mapping = "auto",
    priority = "belownormal", network = false, audio = false,
    idle_quit = 300, overlay_id = 42, mpv_path = "mpv", tmp_dir = "",
}
require("mp.options").read_options(o, "thumbz")

local pid = utils.getpid()
local folder = (o.tmp_dir ~= "" and o.tmp_dir or (os.getenv("TEMP") or os.getenv("TMP") or ".")):gsub("[/\\]+$", "")
local prefix = "thumbz_" .. pid
local base = folder .. "\\" .. prefix

local COVER_W, COVER_H, COVER_R, COVER_KEEP = 160, 90, 16, 1000
local TONE_CURVES = { clip = true, linear = true, gamma = true, reinhard = true, hable = true, mobius = true }
local DISABLE_OPTS = {
    "load-stats-overlay", "load-auto-profiles", "load-select", "load-commands",
    "load-positioning", "load-context-menu", "media-controls",
}

local cover_dir, cover_helper, mpv_exe
local cover_queue, cover_busy, covers_trimmed = {}, false, false

local function has_option(name)
    return mp.get_property("options/" .. name) ~= nil
end

local function add_if(args, name, value)
    if has_option(name) then args[#args + 1] = "--" .. name .. "=" .. value end
end

local function resolve_mpv()
    if mpv_exe then return mpv_exe end
    if o.mpv_path ~= "mpv" then
        mpv_exe = o.mpv_path
    else
        local fe = mp.get_property_native("user-data/frontend/process-path")
        mpv_exe = (fe and fe ~= "") and fe or "mpv"
    end
    return mpv_exe
end

local function tone_map_filters()
    local curve = TONE_CURVES[o.tone_mapping] and o.tone_mapping or "hable"
    return "format=yuv444p10le,zscale=t=linear:npl=100,format=gbrpf32le,zscale=p=bt709," ..
        "tonemap=tonemap=" .. curve .. ":desat=0,zscale=t=bt709:m=bt709:r=pc,format=bgra"
end

local function cover_filters(w, h, hdr)
    local chain = string.format("scale=w=%d:h=%d:force_original_aspect_ratio=increase:flags=%s,crop=w=%d:h=%d", w, h, o.scaler, w, h)
    return hdr and ("lavfi=[" .. chain .. "," .. tone_map_filters() .. "]") or (chain .. ",format=bgra")
end

local function cover_folder()
    if not cover_dir then
        local dir = mp.command_native({"expand-path", "~~cache/"})
        local info = dir and utils.file_info(dir)
        cover_dir = (info and info.is_dir) and (dir:gsub("[/\\]+$", "")) or folder
    end
    return cover_dir
end

local function cover_path(path)
    local info = utils.file_info(path)
    if not info or not info.is_file then return nil end
    local key = "3|" .. path .. "|" .. info.size .. "|" .. info.mtime
    local h1, h2 = 0, 0
    for i = 1, #key do
        local b = key:byte(i)
        h1 = (h1 * 31 + b) % 2147483647
        h2 = (h2 * 131 + b) % 1000000007
    end
    return string.format("%s\\thumbz_cover_%08x%08x.bgra", cover_folder(), h1, h2)
end

local function trim_covers()
    if covers_trimmed then return end
    covers_trimmed = true
    local dir, list = cover_folder(), {}
    for _, name in ipairs(utils.readdir(dir, "files") or {}) do
        if name:find("^thumbz_cover_") then
            local p = dir .. "\\" .. name
            local info = utils.file_info(p)
            if info then list[#list + 1] = { p, info.mtime } end
        end
    end
    if #list <= COVER_KEEP then return end
    table.sort(list, function(a, b) return a[2] < b[2] end)
    for i = 1, #list - math.floor(COVER_KEEP * 0.7) do os.remove(list[i][1]) end
end

local function round_corners(data)
    local w, h, r = COVER_W, COVER_H, COVER_R
    local function scaled(px, dx, dy)
        local a = math.max(0, math.min(1, r - math.sqrt(dx * dx + dy * dy) + 0.5))
        if a >= 1 then return px end
        local b, g, rr, al = px:byte(1, 4)
        return string.char(math.floor(b * a + 0.5), math.floor(g * a + 0.5),
                           math.floor(rr * a + 0.5), math.floor(al * a + 0.5))
    end
    local rows = {}
    for y = 0, h - 1 do
        local row = data:sub(y * w * 4 + 1, (y + 1) * w * 4)
        local dy = y < r and (r - y - 0.5) or (y >= h - r and (y - (h - r) + 0.5)) or nil
        if dy then
            local left, right = {}, {}
            for x = 0, r - 1 do
                left[#left + 1] = scaled(row:sub(x * 4 + 1, x * 4 + 4), r - x - 0.5, dy)
            end
            for x = w - r, w - 1 do
                right[#right + 1] = scaled(row:sub(x * 4 + 1, x * 4 + 4), x - (w - r) + 0.5, dy)
            end
            row = table.concat(left) .. row:sub(r * 4 + 1, (w - r) * 4) .. table.concat(right)
        end
        rows[#rows + 1] = row
    end
    return table.concat(rows)
end

local cover_source = [=[
local TURNED, HDR, HDR_TURNED = %q, %q, %q
local turned, mapped = false, false
mp.add_hook("on_preloaded", 50, function()
    for _, track in ipairs(mp.get_property_native("track-list") or {}) do
        if track.type == "video" and not track.albumart then
            turned = ((track["demux-rotation"] or 0) %% 180) == 90
            break
        end
    end
    if turned then mp.set_property("vf", TURNED) end
end)
mp.register_event("playback-restart", function()
    local p = mp.get_property_native("video-params")
    if HDR ~= "" and not mapped and p and (p.gamma == "pq" or p.gamma == "hlg") then
        mapped = true
        if mp.set_property("vf", turned and HDR_TURNED or HDR) then
            mp.commandv("seek", mp.get_property("time-pos"), "absolute+exact")
            return
        end
    end
    mp.command("quit")
end)
]=]

local function cover_script()
    if not cover_helper then
        cover_helper = base .. "_cover.lua"
        local hdr = o.tone_mapping ~= "no"
        local f = io.open(cover_helper, "wb")
        if f then
            f:write(string.format(cover_source, cover_filters(COVER_H, COVER_W),
                hdr and cover_filters(COVER_W, COVER_H, true) or "",
                hdr and cover_filters(COVER_H, COVER_W, true) or ""))
            f:close()
        end
    end
    return cover_helper
end

local function cover_args(path, out)
    local args = {
        resolve_mpv(), "--no-config", "--msg-level=all=no", "--input-terminal=no",
        "--load-scripts=no", "--osc=no", "--ytdl=no", "--input-default-bindings=no",
        "--pause", "--start=20%", "--hr-seek=no", "--aid=no", "--sid=no",
        "--vd-lavc-fast", "--vd-lavc-threads=" .. math.floor(o.threads), "--hwdec=no",
        "--vf=" .. cover_filters(COVER_W, COVER_H), "--scripts=" .. cover_script(),
        "--ovc=rawvideo", "--of=rawvideo", "--o=" .. out,
    }
    for _, name in ipairs(DISABLE_OPTS) do add_if(args, name, "no") end
    add_if(args, has_option("load-console") and "load-console" or "load-osd-console", "no")
    if o.priority ~= "" and o.priority ~= "normal" then add_if(args, "priority", o.priority) end
    args[#args + 1] = "--"
    args[#args + 1] = path
    return args
end

local function cover_done(path, file)
    mp.commandv("script-message", "thumbz-cover", path, file or "")
end

local function next_cover()
    if cover_busy then return end
    local path = table.remove(cover_queue, 1)
    if not path then return end
    local final = cover_path(path)
    if not final then cover_done(path); return next_cover() end
    if utils.file_info(final) then cover_done(path, final); return next_cover() end

    cover_busy = true
    local tmp = base .. "_cover.bgra"
    os.remove(tmp)
    local watchdog
    local id = mp.command_native_async({
        name = "subprocess", args = cover_args(path, tmp),
        playback_only = false, capture_stdout = true, capture_stderr = true,
    }, function()
        if watchdog then watchdog:kill() end
        local f = io.open(tmp, "rb")
        local data = f and f:read("*a")
        if f then f:close() end
        os.remove(tmp)
        local ok, n = false, COVER_W * COVER_H * 4
        if data and #data >= n and #data % n == 0 then
            local out = io.open(final, "wb")
            if out then out:write(round_corners(data:sub(-n))); out:close(); ok = true end
        end
        cover_done(path, ok and final or nil)
        cover_busy = false
        next_cover()
    end)
    watchdog = mp.add_timeout(15, function() mp.abort_async_command(id) end)
end

local function covers(json)
    local list = utils.parse_json(json or "")
    if type(list) ~= "table" then return end
    trim_covers()
    local fresh, queued = {}, {}
    for _, path in ipairs(list) do
        if type(path) == "string" then
            local final = cover_path(path)
            if final and utils.file_info(final) then
                cover_done(path, final)
            elseif not queued[path] then
                fresh[#fresh + 1] = path
                queued[path] = true
            end
        end
    end
    for _, path in ipairs(cover_queue) do
        if not queued[path] then fresh[#fresh + 1] = path; queued[path] = true end
    end
    cover_queue = fresh
    next_cover()
end

local function announce()
    mp.commandv("script-message", "thumbz-info", utils.format_json({ width = 0, height = 0, disabled = true }))
end

local function noop() end
mp.register_script_message("hover", noop)
mp.register_script_message("hide", noop)
mp.register_script_message("prepare", noop)
mp.register_script_message("thumbfast-info", noop)
mp.register_script_message("covers", covers)

mp.add_timeout(0.05, announce)
mp.register_event("file-loaded", announce)
mp.register_event("shutdown", function()
    for _, name in ipairs(utils.readdir(folder, "files") or {}) do
        if name:sub(1, #prefix + 1) == prefix .. "_" then os.remove(folder .. "\\" .. name) end
    end
end)
