-- danmaku-list.lua
-- ModernGlass 右側半透明滑出式全局彈幕列表 (仿 B 站網頁版)
local mp = require 'mp'
local utils = require 'mp.utils'
local ok_ui, ui = pcall(require, 'ui_kit')
if not ok_ui then
    local base = debug.getinfo(1, 'S').source:match('^@(.+)[/\\]scripts[/\\]')
    if base then package.path = base .. '/script-modules/?.lua;' .. package.path end
    ui = require 'ui_kit'
end

local G = ui.GLASS
local THEME = ui.THEMES.blue
local BLUE, BLUE_H = THEME.accent, THEME.accent_hover
local FONT = G.font
local BLUR_OWNER = "danmaku-list"
local ROW_H = 30
local WHEEL_STEP = 3

local osd = mp.create_osd_overlay('ass-events')
osd.z = 2400

local is_open = false
local auto_follow = true
local scroll_idx = 1
local hovered_id = nil
local hover_captured = false
local dragging_scroll = false
local prev_win_drag, prev_builtin_drag = "yes", "yes"
local live_timer = nil
local zones = {}
local sb_geom = nil

local dm_status = {}
local items_cache = { gen = -1, items = {}, window_sec = 10.0, duration = 0 }
local active_state = { count = 0, first = 0, last = 0, cursor = 1, set = {} }

local close_list, render

local function clamp(v, lo, hi)
    if hi < lo then return lo end
    return math.max(lo, math.min(hi, v))
end

local function fmt_int(n)
    local s = tostring(math.floor(tonumber(n) or 0))
    local out = s:reverse():gsub("(%d%d%d)", "%1,"):reverse()
    return out:gsub("^,", "")
end

local function fmt_time(sec, show_hours)
    sec = math.max(0, math.floor((tonumber(sec) or 0) + 0.5))
    local h = math.floor(sec / 3600)
    local m = math.floor((sec % 3600) / 60)
    local s = sec % 60
    if show_hours or h > 0 then
        return string.format("%d:%02d:%02d", h, m, s)
    end
    return string.format("%02d:%02d", m, s)
end

local function rgb_to_bgr(hex)
    if type(hex) ~= "string" or #hex ~= 6 then return "FFFFFF" end
    return hex:sub(5, 6) .. hex:sub(3, 4) .. hex:sub(1, 2)
end

local function get_drawer_rect()
    local ww, wh = ui.get_osd_size()
    local dw = clamp(math.floor(ww * 0.28 + 0.5), 320, 400)
    if dw > ww - 24 then dw = math.max(240, ww - 24) end
    local top_y = 54
    local pr = mp.get_property_native("user-data/osc/panel_rect")
    local osc_margins = mp.get_property_native("user-data/osc/margins")
    local bottom_offset
    if type(pr) == "table" then
        if pr.bottom_ratio and pr.bottom_ratio > 0 then
            bottom_offset = math.floor(wh * pr.bottom_ratio + 14)
        elseif pr.bottom_height and pr.playresy and pr.playresy > 0 then
            bottom_offset = math.floor(wh * (pr.bottom_height / pr.playresy) + 14)
        end
    end
    if not bottom_offset and type(osc_margins) == "table" and osc_margins.b and osc_margins.b > 0 then
        bottom_offset = math.floor(wh * osc_margins.b + 14)
    end
    bottom_offset = bottom_offset or math.floor(wh * 0.12 + 14)
    local dh = math.max(240, wh - top_y - bottom_offset)
    if top_y + dh > wh - 12 then
        top_y = 16
        dh = math.max(200, wh - 32)
    end
    local x0 = math.max(12, ww - dw - 16)
    return x0, top_y, dw, dh, ww, wh
end

local function get_list_metrics(y0, dh)
    local list_y = y0 + 114
    local list_h = math.max(ROW_H, dh - 126)
    local vis_rows = math.max(1, math.floor(list_h / ROW_H))
    return list_y, list_h, vis_rows
end

local function ensure_items_loaded()
    local st = dm_status
    if type(st) ~= "table" or st.state ~= "loaded" or not st.meta_path or st.meta_path == "" then
        if items_cache.gen ~= -1 then
            items_cache = { gen = -1, items = {}, window_sec = 10.0, duration = 0 }
        end
        return
    end
    local gen = tonumber(st.gen) or 0
    if items_cache.gen == gen then return end

    local items = {}
    local win = tonumber(st.window_sec) or 10.0
    local dur = tonumber(st.duration) or 0
    local f = io.open(st.meta_path, "r")
    if f then
        local raw = f:read("*a"); f:close()
        local parsed = raw and utils.parse_json(raw) or nil
        if type(parsed) == "table" and type(parsed.items) == "table" then
            win = tonumber(parsed.window_sec) or win
            dur = tonumber(parsed.duration) or dur
            for i, it in ipairs(parsed.items) do
                local rgb = type(it[3]) == "string" and it[3]:upper() or "FFFFFF"
                items[i] = {
                    t = tonumber(it[1]) or 0,
                    text = tostring(it[2] or ""),
                    bgr = rgb_to_bgr(rgb),
                    colored = (rgb ~= "FFFFFF" and rgb ~= "FEFEFE"),
                    mode = tonumber(it[4]) or 0,
                    pakku = tonumber(it[5]) or 1,
                }
            end
        end
    end
    items_cache = { gen = gen, items = items, window_sec = win, duration = dur }
end

local function compute_active_window()
    ensure_items_loaded()
    local items = items_cache.items
    local n = #items
    if n == 0 then
        return { count = 0, first = 0, last = 0, cursor = 1, set = {} }
    end
    local pos = mp.get_property_number("time-pos")
    if not pos then
        return { count = 0, first = 0, last = 0, cursor = 1, set = {} }
    end
    local delay = mp.get_property_number("secondary-sub-delay", 0) or 0
    local eff = pos - delay
    local win = math.max(1.0, items_cache.window_sec or 10.0)
    local max_dur = math.max(win, 5.0)
    local lo_t = eff - max_dur

    -- First index with t >= eff - max_dur
    local lo, hi = 1, n + 1
    while lo < hi do
        local mid = math.floor((lo + hi) / 2)
        if items[mid].t < lo_t then lo = mid + 1 else hi = mid end
    end

    local set, cnt, first_a, last_a = {}, 0, 0, 0
    local cursor = math.max(1, lo - 1)
    for i = lo, n do
        local it = items[i]
        if it.t > eff then break end
        cursor = i
        local dur = (it.mode == 1 or it.mode == 2) and 5.0 or win
        if it.t + dur >= eff then
            set[i] = true
            cnt = cnt + 1
            if first_a == 0 then first_a = i end
            last_a = i
        end
    end
    return { count = cnt, first = first_a, last = last_a, cursor = cursor, set = set }
end

local function sync_scroll_to_cursor(vis_rows)
    local n = #items_cache.items
    if n <= vis_rows then
        scroll_idx = 1
        return
    end
    local max_s = n - vis_rows + 1
    local anchor = (active_state.first > 0) and active_state.first or active_state.cursor
    scroll_idx = clamp(anchor - math.floor(vis_rows * 0.35), 1, max_s)
end

local function add_zone(id, x1, y1, x2, y2, on_click)
    zones[#zones + 1] = { id = id, x1 = x1, y1 = y1, x2 = x2, y2 = y2, on_click = on_click }
end

render = function()
    if not is_open then return end
    local ok, err = pcall(function()
        local x0, y0, dw, dh, ww, wh = get_drawer_rect()
        local list_y, list_h, vis_rows = get_list_metrics(y0, dh)
        local lines = {}
        zones = {}
        sb_geom = nil

        ensure_items_loaded()
        local items = items_cache.items
        local n = #items
        local st = type(dm_status) == "table" and dm_status or {}
        local st_code = st.state or "idle"

        if auto_follow and n > 0 then
            sync_scroll_to_cursor(vis_rows)
        else
            scroll_idx = clamp(scroll_idx, 1, math.max(1, n - vis_rows + 1))
        end

        ui.set_glass_blur(BLUR_OWNER, { { x = x0, y = y0, w = dw, h = dh, r = G.r_panel, rx = ww, ry = wh } })
        ui.draw_glass_panel(lines, x0, y0, dw, dh, G.r_panel)

        local pad = 16
        local inner_w = dw - pad * 2
        local sx = x0 + pad

        -- Header
        ui.draw_text(lines, sx, y0 + 24, "彈幕列表", {
            an = 4, font = FONT, fs = 16, bold = true, color = G.text
        })
        local sub_text, sub_col = "尚未載入彈幕", G.text_muted
        if st_code == "loaded" then
            sub_text = string.format("共 %s 條 · 當前 %s 條", fmt_int(n), fmt_int(active_state.count))
            sub_col = G.text_muted
        elseif st_code == "loading" then
            sub_text, sub_col = "正在下載彈幕...", BLUE
        elseif st_code == "converting" then
            sub_text, sub_col = "正在解析轉換彈幕...", BLUE
        elseif st_code == "empty" then
            sub_text, sub_col = "此影片暫無彈幕", G.warn
        elseif st_code == "error" then
            sub_text, sub_col = "彈幕載入失敗", G.danger
        end
        ui.draw_text(lines, sx, y0 + 44, sub_text, {
            an = 4, font = FONT, fs = 12, color = sub_col
        })

        local cx, cy = x0 + dw - pad - 13, y0 + 26
        ui.draw_glass_close_btn(lines, cx, cy, 26, hovered_id == "btn_close")
        add_zone("btn_close", cx - 15, cy - 15, cx + 15, cy + 15, close_list)

        -- Toolbar Row: Auto-follow toggle + Settings shortcut
        local ty = y0 + 58
        local follow_lbl = auto_follow and "● 自動跟隨" or "○ 回到當前"
        local follow_w = 104
        ui.draw_glass_button(lines, sx, ty, follow_w, 26, follow_lbl, {
            variant = auto_follow and "soft_accent" or "secondary",
            hovered = (hovered_id == "btn_follow"),
            fs = 12, r = 13, font = FONT, accent = BLUE, accent_hover = BLUE_H,
        })
        add_zone("btn_follow", sx, ty, sx + follow_w, ty + 26, function()
            auto_follow = not auto_follow
            if auto_follow and n > 0 then sync_scroll_to_cursor(vis_rows) end
            render()
        end)

        local cfg_w = 78
        local cfg_x = x0 + dw - pad - cfg_w
        ui.draw_glass_button(lines, cfg_x, ty, cfg_w, 26, "彈幕設定", {
            variant = "secondary", hovered = (hovered_id == "btn_settings"),
            fs = 12, r = 13, font = FONT, accent = BLUE, accent_hover = BLUE_H,
        })
        add_zone("btn_settings", cfg_x, ty, cfg_x + cfg_w, ty + 26, function()
            mp.commandv("script-message", "danmaku-open")
        end)

        -- Column Headers
        local show_hours = (items_cache.duration >= 3600) or ((mp.get_property_number("duration", 0) or 0) >= 3600)
        local time_col_w = show_hours and 60 or 48
        local hdr_y = y0 + 98
        ui.draw_text(lines, sx + 6, hdr_y, "時間", { an = 4, font = FONT, fs = 12, bold = true, color = G.text_dim })
        ui.draw_text(lines, sx + time_col_w + 12, hdr_y, "彈幕內容（點擊跳轉）", { an = 4, font = FONT, fs = 12, bold = true, color = G.text_dim })
        ui.draw_glass_divider(lines, sx, y0 + 110, inner_w)

        -- Body: Empty / Loading / Virtualized List
        if n == 0 then
            local empty_msg = "目前沒有可顯示的彈幕"
            if st_code == "loading" then empty_msg = "正在下載 B 站彈幕，請稍候..."
            elseif st_code == "converting" then empty_msg = "正在解析與排版彈幕..."
            elseif st_code == "error" then empty_msg = (st.message and st.message ~= "") and st.message or "彈幕載入失敗"
            elseif st_code == "empty" then empty_msg = "此影片暫無彈幕"
            end
            ui.draw_text(lines, x0 + math.floor(dw / 2), list_y + math.floor(list_h * 0.42), empty_msg, {
                an = 5, font = FONT, fs = 13, color = G.text_muted
            })
        else
            local has_sb = (n > vis_rows)
            local row_w = inner_w - (has_sb and 10 or 0)
            local text_x = sx + time_col_w + 12
            local max_chars = math.max(10, math.floor((row_w - time_col_w - 22) / 13))
            local end_idx = math.min(n, scroll_idx + vis_rows - 1)

            for idx = scroll_idx, end_idx do
                local it = items[idx]
                local ry = list_y + (idx - scroll_idx) * ROW_H
                local rid = "row_" .. idx
                local is_act = active_state.set[idx] == true
                local is_hov = (hovered_id == rid)

                if is_act then
                    ui.draw_rect(lines, sx, ry + 1, row_w, ROW_H - 2, BLUE, is_hov and "BC" or "D6", 7)
                    ui.draw_rect(lines, sx, ry + 5, 3, ROW_H - 10, BLUE, "00", 1.5)
                elseif is_hov then
                    ui.draw_rect(lines, sx, ry + 1, row_w, ROW_H - 2, "FFFFFF", G.hover_pill, 7)
                end

                local mid_y = ry + math.floor(ROW_H / 2)
                ui.draw_text(lines, sx + 6, mid_y, fmt_time(it.t, show_hours), {
                    an = 4, font = FONT, fs = 12, bold = is_act,
                    color = is_act and BLUE or (is_hov and G.text or G.text_dim),
                })

                local tx = text_x
                if it.colored then
                    ui.draw_rect(lines, tx, mid_y - 3, 6, 6, it.bgr, "10", 3)
                    tx = tx + 11
                end

                local suffix = (it.pakku and it.pakku > 1) and (" (×" .. it.pakku .. ")") or ""
                local avail_chars = math.max(8, max_chars - (it.colored and 1 or 0) - (suffix ~= "" and 3 or 0))
                local disp = ui.utf8_truncate(it.text, avail_chars)
                if suffix ~= "" then
                    local raw_txt = string.format("%s{\\1c&H%s&\\fs11}%s", ui.ass_escape(disp), BLUE, ui.ass_escape(suffix))
                    ui.draw_text(lines, tx, mid_y, raw_txt, {
                        an = 4, font = FONT, fs = 13, bold = is_act or is_hov,
                        color = (is_act or is_hov) and "FFFFFF" or "ECEFF4", raw = true,
                    })
                else
                    ui.draw_text(lines, tx, mid_y, disp, {
                        an = 4, font = FONT, fs = 13, bold = is_act or is_hov,
                        color = (is_act or is_hov) and "FFFFFF" or "ECEFF4",
                    })
                end

                add_zone(rid, sx, ry, sx + row_w, ry + ROW_H, function()
                    mp.commandv("seek", it.t, "absolute", "exact")
                    active_state = compute_active_window()
                    render()
                end)
            end

            -- Slim Glass Scrollbar
            if has_sb then
                local sbx = sx + inner_w - 5
                local sby = list_y + 2
                local sbh = list_h - 4
                local thumb_h = math.max(26, math.floor(sbh * (vis_rows / n)))
                local max_s = n - vis_rows + 1
                local ratio = (max_s > 1) and ((scroll_idx - 1) / (max_s - 1)) or 0
                local thumb_y = sby + math.floor(ratio * (sbh - thumb_h))
                local sb_hot = (hovered_id == "scrollbar" or dragging_scroll)

                ui.draw_rect(lines, sbx, sby, 4, sbh, "FFFFFF", "E8", 2)
                ui.draw_rect(lines, sbx, thumb_y, 4, thumb_h, sb_hot and BLUE or "FFFFFF", sb_hot and "20" or "9C", 2)
                sb_geom = { x1 = sbx - 6, y1 = sby, x2 = sbx + 10, y2 = sby + sbh, h = sbh, thumb_h = thumb_h, max_s = max_s }
                add_zone("scrollbar", sb_geom.x1, sb_geom.y1, sb_geom.x2, sb_geom.y2, function(_, my)
                    auto_follow = false
                    dragging_scroll = true
                    local r = clamp((my - sb_geom.y1 - sb_geom.thumb_h / 2) / math.max(1, sb_geom.h - sb_geom.thumb_h), 0, 1)
                    scroll_idx = clamp(math.floor(r * (sb_geom.max_s - 1) + 0.5) + 1, 1, sb_geom.max_s)
                    render()
                end)
            end
        end

        osd.res_x, osd.res_y, osd.z, osd.hidden, osd.data = ww, wh, 2400, false, table.concat(lines, "\n")
        osd:update()
    end)
    if not ok then
        ui.clear_glass_blur(BLUR_OWNER)
        mp.msg.error("[danmaku-list] render error: " .. tostring(err))
    end
end

local function scroll_by(delta)
    if not is_open then return end
    local _, y0, _, dh = get_drawer_rect()
    local _, _, vis_rows = get_list_metrics(y0, dh)
    local n = #items_cache.items
    if n <= vis_rows then return end
    auto_follow = false
    local max_s = n - vis_rows + 1
    local next_s = clamp(scroll_idx + delta, 1, max_s)
    if next_s ~= scroll_idx then
        scroll_idx = next_s
        render()
    end
end

local function on_left_mouse(e)
    if not is_open then return end
    if e.event == "up" then
        if dragging_scroll then dragging_scroll = false; render() end
        return
    end
    if e.event ~= "down" then return end
    local mx, my = mp.get_mouse_pos()
    local z = ui.hit_test(zones, mx, my)
    if z and z.on_click then z.on_click(mx, my) end
end

local function set_hover_capture(enable)
    if enable == hover_captured then return end
    hover_captured = enable
    if enable then
        pcall(function()
            prev_win_drag = mp.get_property("window-dragging", "yes")
            prev_builtin_drag = mp.get_property("input-builtin-dragging", "yes")
            mp.set_property("window-dragging", "no")
            mp.set_property("input-builtin-dragging", "no")
        end)
        mp.add_forced_key_binding("MBTN_LEFT", "danmaku_list_mbtn_left", on_left_mouse, { complex = true })
        mp.add_forced_key_binding("WHEEL_UP", "danmaku_list_wheel_up", function() scroll_by(-WHEEL_STEP) end)
        mp.add_forced_key_binding("WHEEL_DOWN", "danmaku_list_wheel_down", function() scroll_by(WHEEL_STEP) end)
    else
        dragging_scroll = false
        for _, k in ipairs({ "danmaku_list_mbtn_left", "danmaku_list_wheel_up", "danmaku_list_wheel_down" }) do
            mp.remove_key_binding(k)
        end
        pcall(function()
            mp.set_property("window-dragging", prev_win_drag or "yes")
            mp.set_property("input-builtin-dragging", prev_builtin_drag or "yes")
        end)
        ui.set_cursor(false)
    end
end

local function on_mouse_move()
    if not is_open then return end
    local mx, my = mp.get_mouse_pos()
    local x0, y0, dw, dh = get_drawer_rect()
    local inside = (mx and my and mx >= x0 and mx <= x0 + dw and my >= y0 and my <= y0 + dh)

    if dragging_scroll and sb_geom then
        set_hover_capture(true)
        ui.set_cursor(true)
        local r = clamp((my - sb_geom.y1 - sb_geom.thumb_h / 2) / math.max(1, sb_geom.h - sb_geom.thumb_h), 0, 1)
        local next_s = clamp(math.floor(r * (sb_geom.max_s - 1) + 0.5) + 1, 1, sb_geom.max_s)
        if next_s ~= scroll_idx then scroll_idx = next_s; render() end
        return
    end

    set_hover_capture(inside)
    if not inside then
        if hovered_id ~= nil then hovered_id = nil; render() end
        return
    end

    local z = ui.hit_test(zones, mx, my)
    local next_h = z and z.id or nil
    ui.set_cursor(next_h ~= nil)
    if next_h ~= hovered_id then
        hovered_id = next_h
        render()
    end
end

local function tick_live()
    if not is_open then return end
    if type(dm_status) ~= "table" or dm_status.state ~= "loaded" then return end
    local prev_cnt, prev_f, prev_l, prev_c = active_state.count, active_state.first, active_state.last, active_state.cursor
    local next_a = compute_active_window()
    if next_a.count ~= prev_cnt or next_a.first ~= prev_f or next_a.last ~= prev_l or next_a.cursor ~= prev_c then
        active_state = next_a
        render()
    end
end

close_list = function()
    if not is_open then return end
    is_open = false
    hovered_id = nil
    set_hover_capture(false)
    mp.set_property_bool("user-data/danmaku-list/open", false)
    ui.clear_glass_blur(BLUR_OWNER)
    if live_timer then live_timer:kill(); live_timer = nil end
    for _, k in ipairs({ "danmaku_list_mouse_move", "danmaku_list_esc" }) do
        mp.remove_key_binding(k)
    end
    osd.hidden = true; osd.data = ''; osd:update()
end

local function open_list()
    dm_status = mp.get_property_native("user-data/danmaku/status") or {}
    if is_open then
        active_state = compute_active_window()
        render()
        return
    end
    is_open = true
    hovered_id = nil
    auto_follow = true
    mp.set_property_bool("user-data/danmaku-list/open", true)
    active_state = compute_active_window()
    render()

    mp.add_forced_key_binding("MOUSE_MOVE", "danmaku_list_mouse_move", on_mouse_move)
    mp.add_forced_key_binding("ESC", "danmaku_list_esc", close_list)
    on_mouse_move()

    if live_timer then live_timer:kill() end
    live_timer = mp.add_periodic_timer(0.25, tick_live)
end

local function toggle_list()
    if is_open then close_list() else open_list() end
end

mp.observe_property("user-data/danmaku/status", "native", function(_, val)
    dm_status = type(val) == "table" and val or {}
    if is_open then
        active_state = compute_active_window()
        render()
    end
end)
mp.observe_property("osd-dimensions", "native", function() if is_open then render() end end)
mp.observe_property("user-data/osc/panel_rect", "native", function() if is_open then render() end end)
mp.register_event("seek", function()
    if is_open then
        active_state = compute_active_window()
        render()
    end
end)
mp.register_event("end-file", function()
    items_cache = { gen = -1, items = {}, window_sec = 10.0, duration = 0 }
    active_state = { count = 0, first = 0, last = 0, cursor = 1, set = {} }
    close_list()
end)
mp.register_event("shutdown", close_list)

mp.add_key_binding(nil, "toggle_list", toggle_list)
mp.register_script_message("danmaku-list-open", open_list)
mp.register_script_message("danmaku-list-close", close_list)
mp.register_script_message("danmaku-list-toggle", toggle_list)
mp.set_property_bool("user-data/danmaku-list/open", false)
