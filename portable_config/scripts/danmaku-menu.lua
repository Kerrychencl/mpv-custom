-- danmaku-menu.lua
-- ModernGlass 液態玻璃風格彈幕控制與高級設置面板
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
local CW, CH, FONT = 368, 378, G.font
local SLIDER_X1, SLIDER_X2 = 90, 282
local BLUR_OWNER = "danmaku-menu"

local mpv_root = mp.command_native({"expand-path", "~~/"})
local settings_path = utils.join_path(mpv_root, "danmaku_settings.json")
local filter_file_path = utils.join_path(mpv_root, "danmaku_filters.json")
local user_home = os.getenv("USERPROFILE") or os.getenv("HOME") or ""
local user_downloads_filter = (user_home ~= "" and utils.join_path(user_home, "Downloads\\bilibili.block.json")) or utils.join_path(mpv_root, "bilibili.block.json")

local DEFAULTS = {
    enabled = true, display_area = 0.75, opacity = 0.80, fontsize_pct = 1.00,
    speed_idx = 3, sync_speed = false, font_idx = 1, bold = true, outline_type = "zhongmu", pakku = true,
}
local speed_names = { "極慢", "較慢", "適中", "較快", "極快" }
local speed_seconds = { 16.0, 13.0, 10.0, 7.5, 5.0 }
local font_names = { "黑體", "宋體", "新宋體", "仿宋", "微軟正黑體", "微軟雅黑", "標楷體" }
local font_families = { "SimHei", "SimSun", "NSimSun", "FangSong", "Microsoft JhengHei", "Microsoft YaHei", "DFKai-SB" }
local display_steps = { 0.25, 0.50, 0.75, 1.00 }
local outline_types = { { id = "zhongmu", name = "重墨" }, { id = "miaobian", name = "描邊" }, { id = "shadow", name = "45°投影" } }

local state = {}
local active, page, dropdown_open, dragging_slider, hovered_element = false, "main", false, nil, nil
local timeout_timer, zones = nil, {}
local prev_win_drag, prev_builtin_drag = "yes", "yes"
local osd = mp.create_osd_overlay('ass-events')
osd.z = 2500

local close_menu, render, toggle_danmaku

local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end

local function sync_user_blocklist()
    local src = io.open(user_downloads_filter, "rb")
    if not src then return false end
    local data = src:read("*all"); src:close()
    local dst = io.open(filter_file_path, "wb")
    if dst then dst:write(data); dst:close() end
    return true
end

local function load_settings()
    local loaded = ui.load_json(settings_path, DEFAULTS)
    for k in pairs(DEFAULTS) do state[k] = loaded[k] end
end

local function save_settings(skip_reconvert)
    ui.save_json(settings_path, {
        enabled = state.enabled, display_area = state.display_area, opacity = state.opacity,
        fontsize_pct = state.fontsize_pct, speed_idx = state.speed_idx,
        speed_seconds = speed_seconds[state.speed_idx] or 10.0, sync_speed = state.sync_speed,
        font = font_families[state.font_idx] or "SimHei", font_idx = state.font_idx,
        bold = state.bold, outline_type = state.outline_type, pakku = state.pakku,
    })
    if not skip_reconvert then mp.commandv("script-message", "danmaku-reconvert") end
end

load_settings()

local function get_card_pos()
    local ww, wh = ui.get_osd_size()
    local osc_margins = mp.get_property_native("user-data/osc/margins")
    local pr = mp.get_property_native("user-data/osc/panel_rect")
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
    bottom_offset = bottom_offset or math.floor(wh * 0.14 + 14)
    local x0, y0 = ww - CW - 28, wh - CH - bottom_offset
    if x0 < 20 then x0 = math.max(0, math.floor((ww - CW) / 2)) end
    if y0 < 20 then y0 = math.max(0, math.floor((wh - CH) / 2)) end
    return x0, y0, ww, wh
end

local function reset_timer()
    if timeout_timer then timeout_timer:kill() end
    timeout_timer = mp.add_timeout(12, close_menu)
end

local function apply_slider_ratio(idx, r)
    r = clamp(r, 0, 1)
    if idx == 1 then state.display_area = display_steps[math.floor(r * 3 + 0.5) + 1] or 0.75
    elseif idx == 2 then state.opacity = clamp(0.10 + r * 0.90, 0.10, 1.00)
    elseif idx == 3 then state.fontsize_pct = clamp(0.50 + r * 1.50, 0.50, 2.00)
    elseif idx == 4 then state.speed_idx = clamp(math.floor(r * 4 + 0.5) + 1, 1, 5)
    end
end

local function add_zone(id, x1, y1, x2, y2, on_click)
    zones[#zones + 1] = { id = id, x1 = x1, y1 = y1, x2 = x2, y2 = y2, on_click = on_click }
end

local function draw_btn(lines, id, x, y, w, h, label, variant, fs, on_click, sel)
    local h_on = (hovered_element == id)
    ui.draw_glass_button(lines, x, y, w, h, label, {
        variant = variant or "secondary", hovered = h_on, selected = sel,
        fs = fs or 13, r = G.r_btn, font = FONT,
        accent = BLUE, accent_hover = BLUE_H,
    })
    add_zone(id, x, y, x + w, y + h, on_click)
end

local function draw_checkbox(lines, id, x, y, hit_w, checked, label, fs_txt, on_click)
    local h_on = (hovered_element == id)
    local sz = 18
    ui.draw_glass_checkbox(lines, x, y - sz / 2, sz, checked, h_on, THEME)
    ui.draw_text(lines, x + sz + 10, y, label, {
        an = 4, font = FONT, fs = fs_txt or 14, bold = h_on,
        color = h_on and "FFFFFF" or "EDEFF2",
    })
    add_zone(id, x - 4, y - 14, x + hit_w, y + 14, on_click)
end

render = function()
    if not active then return end
    local ok, err = pcall(function()
    local x0, y0, ww, wh = get_card_pos()
    local lines = {}
    zones = {}

    ui.set_glass_blur(BLUR_OWNER, { { x = x0, y = y0, w = CW, h = CH, r = G.r_panel, rx = ww, ry = wh } })
    ui.draw_glass_panel(lines, x0, y0, CW, CH, G.r_panel)

    if page == "main" then
        -- Header: Title + Shortcut Pill + Glass Toggle Switch
        ui.draw_text(lines, x0 + 20, y0 + 28, "彈幕控制", {
            an = 4, font = FONT, fs = 17, bold = true, color = G.text
        })
        -- Subtle shortcut pill
        ui.draw_rect(lines, x0 + 98, y0 + 18, 66, 20, "FFFFFF", "F0", 10)
        ui.draw_text(lines, x0 + 131, y0 + 28, "按 b 開關", {
            an = 5, font = FONT, fs = 11, color = G.text_muted
        })
        local sw_x, sw_y = x0 + CW - 64, y0 + 16
        ui.draw_glass_switch(lines, sw_x, sw_y, 44, 24, state.enabled, hovered_element == "toggle_sw", THEME)
        add_zone("toggle_sw", sw_x - 4, sw_y - 4, sw_x + 48, sw_y + 28, toggle_danmaku)

        -- Top quick actions
        local bw = math.floor((CW - 40 - 10) / 2)
        draw_btn(lines, "btn_filter", x0 + 20, y0 + 54, bw, 32, "彈幕觀看屏蔽詞", "secondary", 13, function()
            local tf = filter_file_path
            local fc = io.open(user_downloads_filter, "r")
            if fc then fc:close(); tf = user_downloads_filter end
            utils.subprocess_detached({ args = { 'notepad.exe', tf } })
            mp.osd_message("已開啟彈幕屏蔽表", 2.0)
        end)
        draw_btn(lines, "btn_sync", x0 + 20 + bw + 10, y0 + 54, bw, 32, "同步屏蔽清單", "secondary", 13, function()
            local ok = sync_user_blocklist()
            save_settings()
            mp.osd_message(ok and "已成功同步 B 站屏蔽表" or "已重新同步與套用彈幕屏蔽清單", 2.0)
        end)

        ui.draw_glass_divider(lines, x0 + 20, y0 + 98, CW - 40)

        -- 4 Glass Sliders
        local xs, xe = x0 + SLIDER_X1, x0 + SLIDER_X2
        local sliders = {
            { "顯示區域", y0 + 122, (state.display_area - 0.25) / 0.75, { 0, 0.333, 0.666, 1 }, string.format("%d%%", math.floor(state.display_area * 100)) },
            { "不透明度", y0 + 162, (state.opacity - 0.10) / 0.90,      nil,                    string.format("%d%%", math.floor(state.opacity * 100)) },
            { "彈幕字號", y0 + 202, (state.fontsize_pct - 0.50) / 1.50, nil,                    string.format("%d%%", math.floor(state.fontsize_pct * 100)) },
            { "彈幕速度", y0 + 242, (state.speed_idx - 1) / 4.0,        { 0, 0.25, 0.5, 0.75, 1 }, speed_names[state.speed_idx] or "適中" },
        }
        for i, sl in ipairs(sliders) do
            local id = "slider_" .. i
            local is_h = (hovered_element == id)
            ui.draw_text(lines, x0 + 20, sl[2], sl[1], { an = 4, font = FONT, fs = 14, bold = true, color = G.text })
            ui.draw_glass_slider(lines, xs, xe, sl[2], sl[3], {
                dots = sl[4], hovered = is_h, dragging = (dragging_slider == i), accent = BLUE,
            })
            ui.draw_text(lines, x0 + CW - 20, sl[2], sl[5], {
                an = 6, font = FONT, fs = 13, bold = is_h or (dragging_slider == i),
                color = (is_h or dragging_slider == i) and BLUE or G.text_muted,
            })
            add_zone(id, xs - 10, sl[2] - 14, xe + 10, sl[2] + 14, function(mx)
                apply_slider_ratio(i, (mx - xs) / (xe - xs))
                dragging_slider = i
                render()
            end)
        end

        ui.draw_glass_divider(lines, x0 + 20, y0 + 272, CW - 40)

        -- Navigation row: Advanced Settings & B2Y Match
        draw_btn(lines, "btn_advanced", x0 + 20, y0 + 284, bw, 34, "高級設置 ›", "secondary", 14, function()
            page, dropdown_open, hovered_element = "advanced", false, nil; render()
        end)
        draw_btn(lines, "btn_b2y", x0 + 20 + bw + 10, y0 + 284, bw, 34, "B2Y 匹配 ›", "soft_accent", 14, function()
            close_menu(); mp.commandv("script-message", "b2y-open-menu")
        end)

        -- External danmaku picker
        draw_btn(lines, "btn_pick_danmaku", x0 + 20, y0 + 328, CW - 40, 34, "選取外部彈幕檔案 (Alt+o)", "secondary", 13, function()
            close_menu(); mp.commandv("script-message", "pick-external-danmaku")
        end)
    else
        -- Advanced Page Header
        local back_h = (hovered_element == "btn_back")
        if back_h then ui.draw_rect(lines, x0 + 14, y0 + 14, 152, 30, "FFFFFF", G.hover_pill, 10) end
        ui.draw_text(lines, x0 + 22, y0 + 29, "‹  更多彈幕設置", {
            an = 4, font = FONT, fs = 16, bold = true, color = back_h and BLUE or G.text
        })
        add_zone("btn_back", x0 + 14, y0 + 14, x0 + 166, y0 + 44, function()
            page, dropdown_open, hovered_element = "main", false, nil; render()
        end)
        ui.draw_glass_divider(lines, x0 + 20, y0 + 52, CW - 40)

        draw_checkbox(lines, "chk_sync_speed", x0 + 20, y0 + 78, 240, state.sync_speed, "彈幕速度同步播放倍數", 14, function()
            state.sync_speed = not state.sync_speed; save_settings()
            mp.osd_message("速度同步倍數: " .. (state.sync_speed and "開啟" or "關閉"), 1.5); render()
        end)

        -- Font selector + Bold checkbox
        ui.draw_text(lines, x0 + 20, y0 + 110, "彈幕字型", { an = 4, font = FONT, fs = 13, bold = true, color = G.text_muted })
        local fw, fh, fy = 168, 32, y0 + 124
        local f_hl = (hovered_element == "dropdown_font" or dropdown_open)
        ui.draw_glass_card(lines, x0 + 20, fy, fw, fh, G.r_btn, { hovered = f_hl, selected = dropdown_open, accent = BLUE })
        ui.draw_text(lines, x0 + 32, fy + fh / 2, font_names[state.font_idx] or "黑體", { an = 4, font = FONT, fs = 14, color = G.text })
        ui.draw_text(lines, x0 + 20 + fw - 12, fy + fh / 2, dropdown_open and "▴" or "▾", { an = 6, font = FONT, fs = 13, color = f_hl and BLUE or G.text_muted })
        add_zone("dropdown_font", x0 + 20, fy, x0 + 20 + fw, fy + fh, function() dropdown_open = not dropdown_open; render() end)

        draw_checkbox(lines, "chk_bold", x0 + 206, fy + fh / 2, 100, state.bold, "粗體", 14, function()
            state.bold = not state.bold; save_settings()
            mp.osd_message("彈幕粗體: " .. (state.bold and "開啟" or "關閉"), 1.5); render()
        end)

        -- Outline type segmented pills
        ui.draw_text(lines, x0 + 20, y0 + 178, "描邊類型", { an = 4, font = FONT, fs = 13, bold = true, color = G.text_muted })
        local obw = math.floor((CW - 40 - 16) / 3)
        for i, t in ipairs(outline_types) do
            local bx = x0 + 20 + (i - 1) * (obw + 8)
            draw_btn(lines, "outline_" .. t.id, bx, y0 + 194, obw, 32, t.name, "secondary", 13, function()
                state.outline_type = t.id; save_settings()
                mp.osd_message("彈幕樣式: " .. t.name, 1.5); render()
            end, state.outline_type == t.id)
        end

        draw_checkbox(lines, "chk_pakku", x0 + 20, y0 + 250, 280, state.pakku, "智能合併刷屏彈幕 (pakku.js)", 13, function()
            state.pakku = not state.pakku; save_settings()
            mp.osd_message("智能合併刷屏: " .. (state.pakku and "開啟" or "關閉"), 1.5); render()
        end)

        ui.draw_glass_divider(lines, x0 + 20, y0 + 272, CW - 40)

        local bw = math.floor((CW - 40 - 10) / 2)
        draw_btn(lines, "btn_reset", x0 + 20, y0 + 284, bw, 32, "恢復預設設置", "secondary", 13, function()
            for k, v in pairs(DEFAULTS) do if k ~= "enabled" then state[k] = v end end
            dropdown_open = false; save_settings()
            mp.osd_message("已恢復彈幕預設設置", 1.5); render()
        end)
        draw_btn(lines, "btn_b2y", x0 + 20 + bw + 10, y0 + 284, bw, 32, "匹配 B 站彈幕", "soft_accent", 13, function()
            close_menu(); mp.commandv("script-message", "b2y-match")
        end)
        draw_btn(lines, "btn_pick_danmaku", x0 + 20, y0 + 326, bw, 32, "選取外部彈幕", "secondary", 13, function()
            close_menu(); mp.commandv("script-message", "pick-external-danmaku")
        end)
        draw_btn(lines, "btn_cycle_danmaku", x0 + 20 + bw + 10, y0 + 326, bw, 32, "切換同目錄彈幕", "secondary", 13, function()
            mp.commandv("script-message", "cycle-sibling-danmaku")
        end)

        -- Floating Glass Dropdown Popover (opaque dark base prevents underlying button bleed-through)
        if dropdown_open then
            local dy, ih = fy + fh + 4, 26
            local dh = #font_names * ih + 8
            ui.draw_glass_panel(lines, x0 + 20, dy, fw, dh, 12, { color = "101116", fill_alpha = "04", rim = false, shadow_blur = 14 })
            for i, fname in ipairs(font_names) do
                local iy, id = dy + 4 + (i - 1) * ih, "font_opt_" .. i
                local is_h, is_s = (hovered_element == id), (state.font_idx == i)
                if is_h or is_s then
                    ui.draw_rect(lines, x0 + 24, iy + 1, fw - 8, ih - 2, is_s and BLUE or "FFFFFF", is_s and "CC" or G.hover_pill, 7)
                end
                ui.draw_text(lines, x0 + 32, iy + ih / 2, fname, {
                    an = 4, font = FONT, fs = 13, bold = (is_s or is_h),
                    color = is_s and BLUE or (is_h and "FFFFFF" or "E6E9EE"),
                })
                if is_s then
                    ui.draw_text(lines, x0 + 20 + fw - 14, iy + ih / 2, "✓", { an = 6, font = FONT, fs = 12, bold = true, color = BLUE })
                end
                add_zone(id, x0 + 20, iy, x0 + 20 + fw, iy + ih, function()
                    state.font_idx = i; save_settings()
                    dropdown_open, hovered_element = false, nil
                    mp.osd_message("彈幕字型: " .. fname, 1.5); render()
                end)
            end
        end
    end

    osd.res_x, osd.res_y, osd.z, osd.hidden, osd.data = ww, wh, 2500, false, table.concat(lines, "\n")
    osd:update()
    end)
    if not ok then
        ui.clear_glass_blur(BLUR_OWNER)
        mp.msg.error("[danmaku-menu] render error: " .. tostring(err))
    end
end

close_menu = function()
    if not active then return end
    active = false
    mp.set_property_bool("user-data/danmaku-menu/open", false)
    dragging_slider, dropdown_open, hovered_element = nil, false, nil
    ui.set_cursor(false)
    ui.clear_glass_blur(BLUR_OWNER)
    pcall(function()
        mp.set_property("window-dragging", prev_win_drag or "yes")
        mp.set_property("input-builtin-dragging", prev_builtin_drag or "yes")
    end)
    osd.hidden = true; osd.data = ''; osd:update()
    if timeout_timer then timeout_timer:kill(); timeout_timer = nil end
    for _, k in ipairs({ "danmaku_panel_mbtn_left", "danmaku_panel_mouse_move", "danmaku_panel_esc", "danmaku_panel_mbtn_right" }) do
        mp.remove_key_binding(k)
    end
end

toggle_danmaku = function()
    load_settings()
    if mp.get_property("secondary-sid", "no") == "no" then
        mp.osd_message("彈幕: 目前無彈幕軌道", 1.5)
        return
    end
    local new_vis = not mp.get_property_bool("secondary-sub-visibility", true)
    mp.set_property_bool("secondary-sub-visibility", new_vis)
    state.enabled = new_vis
    save_settings(true)
    mp.osd_message(state.enabled and "彈幕: 已開啟" or "彈幕: 已隱藏", 1.5)
    if active then render() end
end

local function on_mouse_down_at(mx, my)
    reset_timer()
    local x0, y0 = get_card_pos()
    if mx < x0 or mx > x0 + CW or my < y0 or my > y0 + CH then return close_menu() end
    local z = ui.hit_test(zones, mx, my)
    if dropdown_open then
        if z and z.id:match("^font_opt_") then return z.on_click(mx, my) end
        dropdown_open = false; return render()
    end
    if z and z.on_click then z.on_click(mx, my) end
end

local function on_mouse_move()
    if not active then return end
    reset_timer()
    local mx, my = mp.get_mouse_pos()
    local x0, y0 = get_card_pos()
    if dragging_slider then
        ui.set_cursor(true)
        apply_slider_ratio(dragging_slider, (mx - (x0 + SLIDER_X1)) / (SLIDER_X2 - SLIDER_X1))
        return render()
    end
    local inside = (mx >= x0 and mx <= x0 + CW and my >= y0 and my <= y0 + CH)
    local z = inside and ui.hit_test(zones, mx, my) or nil
    local cur_h = z and z.id or nil
    ui.set_cursor(cur_h ~= nil)
    if cur_h ~= hovered_element then hovered_element = cur_h; render() end
end

local function open_menu()
    load_settings()
    if not active then
        pcall(function()
            prev_win_drag = mp.get_property("window-dragging", "yes")
            prev_builtin_drag = mp.get_property("input-builtin-dragging", "yes")
            mp.set_property("window-dragging", "no")
            mp.set_property("input-builtin-dragging", "no")
        end)
    end
    active = true
    mp.set_property_bool("user-data/danmaku-menu/open", true)
    page, dropdown_open, dragging_slider, hovered_element = "main", false, nil, nil
    render()
    reset_timer()

    mp.add_forced_key_binding("MBTN_LEFT", "danmaku_panel_mbtn_left", function(e)
        if e.event == "down" then
            on_mouse_down_at(mp.get_mouse_pos())
        elseif e.event == "up" and dragging_slider then
            dragging_slider = nil; save_settings(); render()
        end
    end, { complex = true })
    mp.add_forced_key_binding("MOUSE_MOVE", "danmaku_panel_mouse_move", on_mouse_move)
    mp.add_forced_key_binding("ESC", "danmaku_panel_esc", close_menu)
    mp.add_forced_key_binding("MBTN_RIGHT", "danmaku_panel_mbtn_right", close_menu)
end

mp.observe_property("osd-dimensions", "native", function() if active then render() end end)
mp.register_event("end-file", close_menu)
mp.register_event("shutdown", close_menu)
mp.add_key_binding(nil, "toggle_menu", function() if active then close_menu() else open_menu() end end)
mp.add_key_binding(nil, "toggle_danmaku", toggle_danmaku)
mp.register_script_message("danmaku-open", open_menu)
mp.register_script_message("danmaku-close", close_menu)
mp.register_script_message("danmaku-set-page", function(p)
    page, dropdown_open, hovered_element = p, false, nil
    if not active then open_menu() else render() end
end)
mp.register_script_message("danmaku-toggle-dropdown", function()
    if page == "advanced" then dropdown_open = not dropdown_open; render() end
end)
mp.register_script_message("danmaku-set-hover", function(h)
    hovered_element = h
    ui.set_cursor(h ~= nil and h ~= "")
    if active then render() end
end)
mp.register_script_message("danmaku-click", function(x, y)
    local nx, ny = tonumber(x), tonumber(y)
    if nx and ny then on_mouse_down_at(nx, ny) end
end)
mp.set_property_bool("user-data/danmaku-menu/open", false)
