-- sponsorblock.lua: 統一 SponsorBlock 模組 (YouTube + Bilibili 小電視空降助手)
local mp = require 'mp'
local utils = require 'mp.utils'
local assdraw = require 'mp.assdraw'
local ok_ui, ui = pcall(require, 'ui_kit')
if not ok_ui then
    local base = debug.getinfo(1, 'S').source:match('^@(.+)[/\\]scripts[/\\]')
    if base then package.path = base .. '/script-modules/?.lua;' .. package.path end
    ok_ui, ui = pcall(require, 'ui_kit')
end

local config_dir = mp.command_native({"expand-path", "~~/"})
local helper_py = utils.join_path(config_dir, "sponsorblock_shared/sponsor_unified.py")

local function get_python()
    for _, rel in ipairs({ "../python/python.exe", "../python.exe" }) do
        local p = utils.join_path(config_dir, rel)
        local info = utils.file_info(p)
        if info and info.is_file then return p end
    end
    return "python"
end

local current_segments, last_skip, active_video_id = {}, nil, nil
local is_fetching, fetch_token, active_fetch_handle = false, 0, nil
local last_pos, user_seek_back_until = nil, 0

local sb_overlay = mp.create_osd_overlay('ass-events')
sb_overlay.z = 2100
local manual_skip_active, manual_skip_btn_rect = nil, nil
local MANUAL_SKIP_SECTION = "sponsorblock_manual_skip"

local function format_time(sec)
    if not sec or sec < 0 then return "00:00" end
    local s = math.floor(sec)
    local h, m, r = math.floor(s / 3600), math.floor((s % 3600) / 60), s % 60
    return h > 0 and string.format("%02d:%02d:%02d", h, m, r) or string.format("%02d:%02d", m, r)
end

local function clean_chapters()
    local kept = {}
    for _, ch in ipairs(mp.get_property_native("chapter-list") or {}) do
        if not ch.title or not ch.title:match("^%[SB%]") then kept[#kept + 1] = ch end
    end
    mp.set_property_native("chapter-list", kept)
end

local function add_sb_chapters(segments)
    if not segments or #segments == 0 then return end
    clean_chapters()
    local chapters = mp.get_property_native("chapter-list") or {}
    local dur = mp.get_property_number("duration", 0)
    for _, seg in ipairs(segments) do
        if seg.action ~= 'full' and seg.end_time and seg.start_time and seg.end_time > seg.start_time then
            local name = seg.name or "贊助片段"
            local et = (dur > 0 and seg.end_time >= dur) and (dur - 0.05) or seg.end_time
            chapters[#chapters + 1] = { title = string.format("[SB] %s 開始", name), time = math.max(0, seg.start_time) }
            chapters[#chapters + 1] = { title = string.format("[SB] %s 結束", name), time = et }
        end
    end
    table.sort(chapters, function(a, b) return a.time < b.time end)
    mp.set_property_native("chapter-list", chapters)
end

local YT_PATTERNS = {
    "[?&]v=([%w_%-]+)", "youtu%.be/([%w_%-]+)", "youtube%.com/shorts/([%w_%-]+)",
    "youtube%.com/embed/([%w_%-]+)", "youtube%.com/live/([%w_%-]+)", "ytdl://([%w_%-]+)",
}
local AV_PATTERNS = {
    "bilibili%.com/video/[Aa][Vv](%d+)", "[^%w][Aa][Vv](%d%d%d%d%d+)",
    "^[Aa][Vv](%d%d%d%d%d+)", "^[Aa][Vv](%d+)$",
}

local function match_first(str, patterns)
    for _, pat in ipairs(patterns) do
        local m = str:match(pat)
        if m then return m end
    end
end

local function extract_ids()
    local path = mp.get_property("path") or ""
    local targets = {
        mp.get_property("metadata/by-key/webpage_url") or "",
        mp.get_property("filtered-metadata/by-key/webpage_url") or "",
        path,
        mp.get_property("user-data/btr/original-url") or "",
        mp.get_property("stream-open-filename") or "",
        mp.get_property("filename") or "",
        mp.get_property("media-title") or "",
        mp.get_property("playlist-path") or "",
    }
    local lpath = path:lower()
    local is_yt_url = lpath:find("youtube%.com") or lpath:find("youtu%.be")
    local yt_id, bvid, cid

    for _, target in ipairs(targets) do
        if target ~= "" then
            local lt = target:lower()
            if not yt_id then
                local y
                if lt:find("youtube%.com") or lt:find("youtu%.be") or lt:find("^ytdl://") then
                    y = match_first(target, YT_PATTERNS)
                end
                if not y then
                    local id = target:match("%[([%w_%-]+)%]") or target:match("%-([%w_%-]+)%.%w+$")
                    if id and #id == 11 then y = id end
                end
                if y and #y >= 11 then yt_id = y:sub(1, 11) end
            end

            if not is_yt_url and not yt_id and not bvid then
                local b = target:match("([Bb][Vv]1[%w]+)") or target:match("bilibili%.com/video/([Bb][Vv][%w]+)")
                if b and #b >= 10 then
                    bvid = b
                else
                    local a = match_first(target, AV_PATTERNS)
                    if a then bvid = "av" .. a end
                end
            end

            if not is_yt_url and not yt_id and not cid then
                cid = target:match("[?&]cid=(%d+)") or target:match("/upgcxcode/%d+/%d+/(%d+)/")
            end
        end
    end

    if not is_yt_url and not yt_id and not cid then
        cid = mp.get_property("metadata/by-key/cid")
            or mp.get_property("filtered-metadata/by-key/cid")
            or mp.get_property("user-data/btr/cid")
    end
    return bvid, yt_id, cid
end

local function hide_manual_skip()
    if not manual_skip_active then return end
    if manual_skip_active.is_test then current_segments = {} end
    manual_skip_active, manual_skip_btn_rect = nil, nil
    if ui then ui.clear_glass_blur("sponsorblock-skip") end
    sb_overlay.hidden = true
    sb_overlay.data = ""
    sb_overlay:update()
    mp.set_mouse_area(0, 0, 0, 0, MANUAL_SKIP_SECTION)
    mp.disable_key_bindings(MANUAL_SKIP_SECTION)
    pcall(mp.remove_key_binding, "sb_manual_skip_tab")
end

local function perform_skip(seg, from_pos, is_manual)
    if not seg then return end
    hide_manual_skip()
    local dur = mp.get_property_number("duration", 0)
    local target_end = (dur > 0 and seg.end_time >= dur) and math.max(0, dur - 0.1) or seg.end_time
    last_skip = { segment = seg, from_pos = from_pos or mp.get_property_number("time-pos", seg.start_time), to_pos = target_end }
    mp.set_property_number("time-pos", target_end)
    last_pos = target_end
    local verb = is_manual and "已手動跳過" or "已跳過"
    local text = string.format("⏩ [SponsorBlock] %s %s\n(%s → %s | 按 Alt+u 可復原)",
        verb, seg.name, format_time(seg.start_time), format_time(seg.end_time))
    mp.osd_message(text, is_manual and 3.0 or 3.5)
    mp.msg.info(text)
end

mp.set_key_bindings({
    { "mbtn_left", function() if manual_skip_active then perform_skip(manual_skip_active, nil, true) end end }
}, MANUAL_SKIP_SECTION, "force")

local function show_manual_skip(seg)
    if not seg then return end
    manual_skip_active = seg

    local ww, wh = mp.get_osd_size()
    if not ww or ww == 0 then ww, wh = 1280, 720 end
    sb_overlay.res_x, sb_overlay.res_y = ww, wh

    local btn_w = math.min(328, ww - 24)
    local btn_h = 40
    local btn_x = math.max(12, ww - btn_w - 24)
    local btn_y = wh - btn_h - 24

    local osc_visible = mp.get_property_bool("user-data/osc/visible", false)
    local panel_rect = mp.get_property_native("user-data/osc/panel_rect")
    if osc_visible and panel_rect and panel_rect.y1 and panel_rect.playresy and panel_rect.playresy > 0 then
        local osc_top = math.floor(panel_rect.y1 * (wh / panel_rect.playresy))
        if osc_top > 0 and osc_top < wh then
            btn_y = math.floor(osc_top - btn_h - 14)
        end
    end
    manual_skip_btn_rect = { x1 = btn_x, y1 = btn_y, x2 = btn_x + btn_w, y2 = btn_y + btn_h }

    if ui then
        local G = ui.GLASS
        local lines = {}
        local r = math.floor(btn_h / 2)
        ui.set_glass_blur("sponsorblock-skip", { { x = btn_x, y = btn_y, w = btn_w, h = btn_h, r = r, rx = ww, ry = wh } })
        ui.draw_glass_panel(lines, btn_x, btn_y, btn_w, btn_h, r, { shadow_blur = 10, shadow_y = 4 })
        local cy = math.floor(btn_y + btn_h / 2)
        ui.draw_text(lines, btn_x + 18, cy, "»", { an = 4, font = G.font, fs = 18, bold = true, color = G.accent })
        ui.draw_text(lines, btn_x + 34, cy, "跳過 " .. tostring(seg.name), { an = 4, font = G.font, fs = 14, bold = true, color = G.text })
        -- Frosted Tab keycap pill on the right
        local kw, kh = 46, 22
        local kx, ky = btn_x + btn_w - kw - 14, math.floor(cy - kh / 2)
        ui.draw_rect(lines, kx, ky, kw, kh, "FFFFFF", "E4", 7)
        ui.draw_ring(lines, kx, ky, kw, kh, 7, 1, "FFFFFF", "CC")
        ui.draw_text(lines, kx + kw / 2, cy, "Tab", { an = 5, font = G.font, fs = 12, bold = true, color = G.accent })
        sb_overlay.data = table.concat(lines, "\n")
    else
        local ass = assdraw.ass_new()
        ass:new_event()
        ass:append("{\\pos(0,0)\\bord1.2\\3c&HFFFFFF&\\3a&H80&\\1c&H161618&\\1a&H18&}")
        ass:draw_start()
        ass:round_rect_cw(btn_x, btn_y, btn_x + btn_w, btn_y + btn_h, 8)
        ass:draw_stop()
        ass:new_event()
        ass:append(string.format(
            "{\\an5\\pos(%d,%d)\\bord0\\shad0\\fs14\\b1\\fnMicrosoft JhengHei\\1c&H3282FF&}» 跳過 %s {\\fs12\\b0\\1c&HFFFFFF&}(按 Tab 或點擊)",
            math.floor(btn_x + btn_w / 2), math.floor(btn_y + btn_h / 2), seg.name
        ))
        sb_overlay.data = ass.text
    end

    sb_overlay.hidden = false
    sb_overlay:update()

    mp.set_mouse_area(btn_x, btn_y, btn_x + btn_w, btn_y + btn_h, MANUAL_SKIP_SECTION)
    mp.enable_key_bindings(MANUAL_SKIP_SECTION)
    mp.add_forced_key_binding("TAB", "sb_manual_skip_tab", function() perform_skip(seg, nil, true) end)
end

local function refresh_manual_skip()
    if manual_skip_active then show_manual_skip(manual_skip_active) end
end
mp.observe_property("osd-dimensions", "native", refresh_manual_skip)
mp.observe_property("user-data/osc/visible", "bool", refresh_manual_skip)
mp.observe_property("user-data/osc/panel_rect", "native", refresh_manual_skip)

local function on_time_pos(_, pos)
    if not pos or #current_segments == 0 then
        last_pos = pos
        hide_manual_skip()
        return
    end

    local is_backward = (last_pos ~= nil and pos < (last_pos - 0.5)) or (mp.get_time() < user_seek_back_until)
    local in_manual_seg
    for _, seg in ipairs(current_segments) do
        if pos < (seg.start_time - 1.0) then seg.skipped = false end
        if seg.end_time > seg.start_time then
            if seg.skip and not seg.skipped and pos >= (seg.start_time - 0.2) and pos < (seg.end_time - 0.2) then
                seg.skipped = true
                if is_backward then
                    in_manual_seg = seg
                else
                    perform_skip(seg, pos, false)
                    return
                end
            elseif (not seg.skip or seg.skipped) and seg.action ~= 'full' and pos >= seg.start_time and pos < seg.end_time then
                in_manual_seg = seg
            end
        end
    end

    last_pos = pos
    if in_manual_seg then
        if manual_skip_active ~= in_manual_seg then show_manual_skip(in_manual_seg) end
    else
        hide_manual_skip()
    end
end

local function abort_fetch()
    if active_fetch_handle then
        pcall(mp.abort_async_command, active_fetch_handle)
        active_fetch_handle = nil
    end
end

local function fetch_segments(url, yt_id, bvid, cid)
    if is_fetching then abort_fetch() end
    is_fetching = true
    fetch_token = fetch_token + 1
    local my_token = fetch_token

    local args = { get_python(), '-X', 'utf8', helper_py }
    if yt_id and yt_id ~= "" then
        args[#args + 1], args[#args + 2] = '--yt-id', yt_id
    elseif bvid and bvid ~= "" then
        args[#args + 1], args[#args + 2] = '--bvid', bvid
        if cid and cid ~= "" then args[#args + 1], args[#args + 2] = '--cid', tostring(cid) end
    elseif url and url ~= "" then
        args[#args + 1], args[#args + 2] = '--url', url
        if cid and cid ~= "" then args[#args + 1], args[#args + 2] = '--cid', tostring(cid) end
    else
        is_fetching = false
        return
    end

    active_fetch_handle = mp.command_native_async({
        name = 'subprocess', playback_only = false, capture_stdout = true, args = args
    }, function(success, result)
        is_fetching, active_fetch_handle = false, nil
        if my_token ~= fetch_token then return end
        local data = success and result and result.status == 0 and result.stdout and utils.parse_json(result.stdout)
        if data and data.status == "ok" and data.segments and #data.segments > 0 then
            current_segments = {}
            for _, s in ipairs(data.segments) do
                local st, et = tonumber(s.start) or 0, tonumber(s["end"]) or 0
                current_segments[#current_segments + 1] = {
                    uuid = s.uuid or "", category = s.category or "sponsor",
                    name = s.name or "贊助片段", color = s.color or "#00D482",
                    action = s.action or "skip", skip = (s.skip == true),
                    start = st, start_time = st, ["end"] = et, end_time = et, skipped = false,
                }
            end
            mp.set_property_native("user-data/sponsorblock/segments", current_segments)
            add_sb_chapters(current_segments)
            local svc = (data.service == "bilibili") and "B站空降助手" or "YouTube SponsorBlock"
            mp.osd_message(string.format("[%s] 成功載入 %d 個標記片段", svc, #current_segments), 2.5)
            mp.msg.info(string.format("[%s] 成功載入 %d 個標記片段 (Video ID: %s)", svc, #current_segments, data.video_id or "未知"))
            local cur_pos = mp.get_property_number("time-pos")
            if cur_pos then on_time_pos("time-pos", cur_pos) end
            return
        end
        current_segments = {}
        mp.set_property_native("user-data/sponsorblock/segments", {})
    end)
end

local function reset_state()
    abort_fetch()
    fetch_token = fetch_token + 1
    hide_manual_skip()
    clean_chapters()
    current_segments, last_skip, active_video_id = {}, nil, nil
    is_fetching, last_pos, user_seek_back_until = false, nil, 0
    mp.set_property_native("user-data/sponsorblock/segments", {})
end

local function resolve_target_id()
    local bvid, yt_id, cid = extract_ids()
    local tid = yt_id or bvid
    if bvid and cid then tid = bvid .. "_" .. cid end
    return tid, bvid, yt_id, cid
end

local function check_and_fetch()
    local target_id, bvid, yt_id, cid = resolve_target_id()
    if not target_id or active_video_id == target_id then return end
    active_video_id = target_id
    if yt_id then fetch_segments("", yt_id) else fetch_segments("", nil, bvid, cid) end
end

mp.register_event("file-loaded", function()
    hide_manual_skip()
    local target_id = resolve_target_id()
    if active_video_id ~= target_id then
        reset_state()
    elseif #current_segments > 0 then
        add_sb_chapters(current_segments)
        mp.set_property_native("user-data/sponsorblock/segments", current_segments)
    end
    check_and_fetch()
end)

mp.register_event("end-file", reset_state)
mp.register_event("shutdown", hide_manual_skip)

mp.register_event("seek", function()
    local cur = mp.get_property_number("time-pos")
    if cur and last_pos and cur < (last_pos - 0.5) then
        user_seek_back_until = mp.get_time() + 0.8
    end
end)

mp.register_script_message("sponsorblock-show-skip", function(name)
    local seg = { name = (name and name ~= "") and name or "贊助商片段", start_time = 0, end_time = 9999, skip = false, skipped = false, is_test = true }
    current_segments = { seg }
    show_manual_skip(seg)
end)
mp.register_script_message("sponsorblock-hide-skip", hide_manual_skip)
mp.register_script_message("sponsorblock-load-bvid", function(matched_bvid)
    if matched_bvid and matched_bvid ~= "" and #current_segments == 0 then
        mp.msg.info("[SponsorBlock] B2Y 匹配到 B 站影片 " .. matched_bvid .. "，嘗試載入空降助手標記...")
        fetch_segments("", nil, matched_bvid, nil)
    end
end)

mp.observe_property("time-pos", "number", on_time_pos)
for _, spec in ipairs({ { "path", "string" }, { "media-title", "string" }, { "metadata", "native" } }) do
    mp.observe_property(spec[1], spec[2], check_and_fetch)
end

mp.add_key_binding("Alt+u", "sponsorblock-undo", function()
    if last_skip and last_skip.segment then
        local seg = last_skip.segment
        mp.set_property_number("time-pos", seg.start_time)
        seg.skipped, last_pos, last_skip = true, seg.start_time, nil
        user_seek_back_until = mp.get_time() + 0.8
        hide_manual_skip()
        mp.osd_message(string.format("⏪ [SponsorBlock] 已復原，返回 %s 開始處", seg.name), 2.5)
    else
        mp.osd_message("[SponsorBlock] 無可復原的跳過紀錄", 2.0)
    end
end)
