-- playback-guard.lua
-- 1. Watch-later EOF hygiene: prevent keep-open=yes + save-position-on-quit=yes from
--    bookmarking the end of finished videos, and auto-restart stale near-EOF bookmarks at 00:00.
-- 2. Bilibili fMP4 (.m4s) backward-seek protection: bypasses FFmpeg libavformat mov.c's
--    fragmented sidx backward-seek moof-scan freeze via instant cached-EDL demuxer reset (0ms yt-dlp).
local mp = require 'mp'

local CACHE_TTL = 1800 -- 30 minutes
local EOF_MARGIN_SEC = 10
local EOF_RATIO = 0.985
local BACK_SEEK_MARGIN = 10

local cache = nil -- { path, edl, title, ytdl_json, saved_at }
local fast_reload = nil -- { path, target, need_unpause }
local is_bili_m4s = false
local max_visited_pos = 0
local file_open_time = 0
local stale_eof_checked = false
local reloading_until = 0
local last_pos_track = 0

local function publish_state()
    mp.set_property_bool("user-data/playback-guard/bili-m4s", is_bili_m4s and cache ~= nil)
    mp.set_property_number("user-data/playback-guard/max-visited", max_visited_pos)
end

local function is_in_demuxer_cache(target)
    local st = mp.get_property_native("demuxer-cache-state")
    if type(st) ~= "table" or type(st["seekable-ranges"]) ~= "table" then return false end
    for _, r in ipairs(st["seekable-ranges"]) do
        if r.start and r["end"] and target >= (r.start - 1.0) and target <= (r["end"] + 1.0) then
            return true
        end
    end
    return false
end

local function has_valid_cache(cur_path)
    return cache ~= nil and cur_path ~= nil and cur_path ~= ""
        and cache.path == cur_path and cache.edl ~= nil and cache.edl ~= ""
        and (mp.get_time() - cache.saved_at) < CACHE_TTL
end

local function trigger_fast_reload(target, force_unpause)
    local cur_path = mp.get_property("path")
    if not has_valid_cache(cur_path) then return false end
    local now = mp.get_time()
    if now < reloading_until then return true end
    reloading_until = now + 0.6

    target = math.max(0, tonumber(target) or 0)
    local was_paused = mp.get_property_bool("pause", false)
    local should_pause = (not force_unpause) and was_paused
    local vid = mp.get_property("vid")
    local aid = mp.get_property("aid")
    local spd = mp.get_property_number("speed", 1.0)

    local opts = {
        string.format("start=%.3f", target),
        "pause=" .. (should_pause and "yes" or "no"),
        string.format("speed=%.4f", (spd and spd > 0) and spd or 1.0),
    }
    if vid and vid ~= "" and vid ~= "auto" then opts[#opts + 1] = "vid=" .. vid end
    if aid and aid ~= "" and aid ~= "auto" then opts[#opts + 1] = "aid=" .. aid end

    fast_reload = { path = cur_path, target = target, need_unpause = force_unpause }
    mp.set_property_bool("user-data/playback-guard/fast-reload", true)
    mp.msg.info(string.format("[playback-guard] fast demuxer reset -> %.2fs (cached EDL, 0ms yt-dlp)", target))
    mp.commandv("loadfile", cur_path, "replace", -1, table.concat(opts, ","))
    return true
end

local function check_needs_bili_reset(target)
    if not is_bili_m4s then return false end
    if not has_valid_cache(mp.get_property("path")) then return false end
    if max_visited_pos <= 15 then return false end
    if target >= (max_visited_pos - BACK_SEEK_MARGIN) then return false end
    if is_in_demuxer_cache(target) then return false end
    return true
end

-- Priority 5: runs BEFORE ytdl_hook (prio 10) to inject cached EDL with 0ms yt-dlp overhead
mp.add_hook("on_load", 5, function()
    if not fast_reload then return end
    local cur_path = mp.get_property("path")
    if has_valid_cache(cur_path) and fast_reload.path == cur_path then
        mp.set_property("stream-open-filename", cache.edl)
        if cache.title and cache.title ~= "" then
            pcall(mp.set_property, "file-local-options/force-media-title", cache.title)
        end
        if cache.ytdl_json and cache.ytdl_json ~= "" then
            pcall(mp.set_property_native, "user-data/mpv/ytdl/json-subprocess-result", cache.ytdl_json)
        end
    else
        fast_reload = nil
        mp.set_property_bool("user-data/playback-guard/fast-reload", false)
    end
end)

-- Priority 35: runs AFTER ytdl_hook (prio 10) and BTR (prio 20) to snapshot resolved Bilibili .m4s EDL
mp.add_hook("on_load", 35, function()
    local cur_path = mp.get_property("path") or ""
    local stream_fn = mp.get_property("stream-open-filename") or ""
    local low_path = cur_path:lower()
    local is_bili = (low_path:find("bilibili%.com") or low_path:find("b23%.tv") or stream_fn:lower():find("bilivideo%.com")) ~= nil
    if is_bili and stream_fn:find("^edl://") and stream_fn:lower():find("%.m4s") then
        is_bili_m4s = true
        if not (cache and cache.path == cur_path and cache.edl == stream_fn) then
            local title = mp.get_property("media-title") or ""
            if title:match("^https?://") then title = "" end
            cache = {
                path = cur_path,
                edl = stream_fn,
                title = title,
                ytdl_json = mp.get_property_native("user-data/mpv/ytdl/json-subprocess-result"),
                saved_at = mp.get_time(),
            }
        end
    else
        is_bili_m4s = false
        if cache and cache.path ~= cur_path then cache = nil end
    end
    publish_state()
end)

mp.add_hook("on_load_fail", 10, function()
    if fast_reload then
        -- Cached signed URL may have expired; clear cache so normal yt-dlp reload works
        mp.msg.warn("[playback-guard] cached EDL failed to load, clearing cache for fresh fetch")
        cache = nil
        fast_reload = nil
        mp.set_property_bool("user-data/playback-guard/fast-reload", false)
    end
end)

mp.register_event("start-file", function()
    max_visited_pos = 0
    last_pos_track = 0
    file_open_time = mp.get_time()
    stale_eof_checked = false
    if not fast_reload then
        mp.set_property_bool("user-data/playback-guard/fast-reload", false)
    end
    publish_state()
end)

local function handle_stale_eof_on_open()
    if stale_eof_checked or fast_reload then return end
    local dur = mp.get_property_number("duration", 0) or 0
    local pos = mp.get_property_number("time-pos", 0) or 0
    local eof = mp.get_property_bool("eof-reached", false)
    if dur <= 20 then return end
    local near_end = eof or (pos >= dur - EOF_MARGIN_SEC) or ((pos / dur) >= EOF_RATIO)
    if not near_end then return end

    stale_eof_checked = true
    mp.msg.info(string.format("[playback-guard] stale near-EOF resume detected (%.1f / %.1fs), restarting at 00:00", pos, dur))
    mp.commandv("delete-watch-later-config")
    pcall(mp.set_property_bool, "file-local-options/save-position-on-quit", true)
    if is_bili_m4s and has_valid_cache(mp.get_property("path")) then
        trigger_fast_reload(0, true)
    else
        mp.commandv("seek", 0, "absolute+exact")
        mp.set_property_bool("pause", false)
    end
end

mp.register_event("file-loaded", function()
    local cur_path = mp.get_property("path") or ""
    if cache and cache.path == cur_path and (not cache.title or cache.title == "") then
        local t = mp.get_property("media-title") or ""
        if t ~= "" and not t:match("^https?://") then cache.title = t end
    end
    local pos = mp.get_property_number("time-pos", 0) or 0
    if pos > max_visited_pos then max_visited_pos = pos end
    publish_state()

    if fast_reload then
        fast_reload = nil
        mp.add_timeout(0.2, function()
            mp.set_property_bool("user-data/playback-guard/fast-reload", false)
        end)
        return
    end
    handle_stale_eof_on_open()
end)

mp.observe_property("time-pos", "number", function(_, pos)
    if not pos then return end
    if pos > max_visited_pos then
        max_visited_pos = pos
        if math.abs(pos - last_pos_track) >= 2.0 then
            last_pos_track = pos
            mp.set_property_number("user-data/playback-guard/max-visited", max_visited_pos)
        end
    end
    local dur = mp.get_property_number("duration", 0) or 0
    if dur > 30 then
        if (dur - pos) <= EOF_MARGIN_SEC or (pos / dur) >= EOF_RATIO then
            pcall(mp.set_property_bool, "file-local-options/save-position-on-quit", false)
        elseif (dur - pos) > (EOF_MARGIN_SEC + 5) then
            pcall(mp.set_property_bool, "file-local-options/save-position-on-quit", true)
        end
    end
end)

mp.observe_property("eof-reached", "bool", function(_, eof)
    if not eof then return end
    mp.commandv("delete-watch-later-config")
    pcall(mp.set_property_bool, "file-local-options/save-position-on-quit", false)
    -- If EOF hit immediately after file open (stale watch_later bookmark), restart cleanly from 00:00
    if not stale_eof_checked and (mp.get_time() - file_open_time) < 4.0 then
        handle_stale_eof_on_open()
    end
end)

-- Catch backward uncached seeks (from keyboard Left/Down, chapters, or seekbar) on Bilibili .m4s
mp.register_event("seek", function()
    if fast_reload or mp.get_time() < reloading_until then return end
    local pos = mp.get_property_number("time-pos")
    if not pos then return end
    if check_needs_bili_reset(pos) then
        local from_eof = mp.get_property_bool("eof-reached", false)
        trigger_fast_reload(pos, from_eof)
    end
end)

mp.register_script_message("safe-seek", function(target_str, force_unpause_str)
    local target = tonumber(target_str)
    if not target then return end
    local force_unpause = (force_unpause_str == "1" or force_unpause_str == "true")
    if check_needs_bili_reset(target) then
        trigger_fast_reload(target, force_unpause)
    else
        mp.commandv("seek", target, "absolute+exact")
        if force_unpause then mp.set_property_bool("pause", false) end
    end
end)
