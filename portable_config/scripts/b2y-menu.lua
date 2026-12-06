-- b2y-menu.lua
-- ModernGlass 液態玻璃風格 B2Y 視覺化彈幕匹配與管理面板
local mp = require 'mp'
local ok_ui, ui = pcall(require, 'ui_kit')
if not ok_ui then
    local base = debug.getinfo(1, 'S').source:match('^@(.+)[/\\]scripts[/\\]')
    if base then package.path = base .. '/script-modules/?.lua;' .. package.path end
    ui = require 'ui_kit'
end

local G = ui.GLASS
local THEME = ui.THEMES.blue
local BLUE, BLUE_H = THEME.accent, THEME.accent_hover
local CW, CH = 820, 580
local FONT = G.font
local BLUR_OWNER = "b2y-menu"
local FS = { title = 20, sub = 14, body = 15, meta = 13, btn = 14 }

local osd = mp.create_osd_overlay('ass-events')
osd.z = 2500
local is_open, hovered_btn, buttons, drag_saved = false, nil, {}, {}
local close_menu

local function get_card_pos()
    local ww, wh = ui.get_osd_size()
    local w, h = math.min(CW, ww - 28), math.min(CH, wh - 28)
    return math.max(14, math.floor((ww - w) / 2)), math.max(14, math.floor((wh - h) / 2)), w, h, ww, wh
end

local function extract_clip_bili(s)
    if not s or s == "" then return nil end
    local bv = s:match("bilibili%.com/video/([Bb][Vv]1[%w]+)")
        or s:match("^([Bb][Vv]1[%w]+)%f[%W]")
        or s:match("[^%w]([Bb][Vv]1[%w]+)%f[%W]")
    if bv and #bv == 12 then return bv end
    return s:match("bilibili%.com/video/([Aa][Vv]%d+)")
        or s:match("^([Aa][Vv]%d%d%d%d%d+)%f[%W]")
        or s:match("[^%w]([Aa][Vv]%d%d%d%d%d+)%f[%W]")
end

local function add_zone(id, x, y, w, h, bvid)
    buttons[#buttons + 1] = { id = id, bvid = bvid, x1 = x, y1 = y, x2 = x + w, y2 = y + h }
end

local function render_menu()
    if not is_open then
        osd.hidden = true; osd.data = ''; osd:update()
        return
    end

    local ok, err = pcall(function()
    local x0, y0, w, h, ww, wh = get_card_pos()
    local lines = {}
    buttons = {}

    ui.set_glass_blur(BLUR_OWNER, { { x = x0, y = y0, w = w, h = h, r = 22, rx = ww, ry = wh } })
    ui.draw_scrim(lines, ww, wh)
    ui.draw_glass_panel(lines, x0, y0, w, h, 22)

    local pad = 24
    local cw_inner = w - pad * 2
    local sx = x0 + pad

    -- Header
    ui.draw_text(lines, sx, y0 + 30, "B站彈幕 (B2Y 跨平台匹配)", { an = 4, font = FONT, fs = FS.title, bold = true, color = G.text })
    ui.draw_glass_close_btn(lines, x0 + w - pad - 15, y0 + 30, 30, hovered_btn == "close")
    add_zone("close", x0 + w - pad - 32, y0 + 13, 34, 34)
    ui.draw_glass_divider(lines, sx, y0 + 54, cw_inner)

    local info = mp.get_property_native("user-data/b2y/info") or {}
    local yt_title = info.yt_title or mp.get_property("media-title") or "未獲取到影片標題"
    local search_kw = info.search_query or yt_title

    -- Search bar
    local sy, s_btn_w, sh = y0 + 68, 96, 42
    local sb_w = cw_inner - s_btn_w - 10
    ui.draw_glass_card(lines, sx, sy, sb_w, sh, G.r_card)
    ui.draw_text(lines, sx + 14, sy + sh / 2, ui.utf8_truncate(search_kw, 36), { an = 4, font = FONT, fs = FS.body, color = G.text })
    ui.draw_glass_button(lines, sx + sb_w + 10, sy, s_btn_w, sh, "搜尋", {
        variant = "primary", hovered = (hovered_btn == "search"), fs = FS.btn, r = G.r_card, font = FONT, bold = true,
        accent = BLUE, accent_hover = BLUE_H,
    })
    add_zone("search", sx + sb_w + 10, sy, s_btn_w, sh)
    ui.draw_text(lines, sx + 2, sy + sh + 13, "按當前標題搜尋 B 站影片", { an = 4, font = FONT, fs = 12, color = G.text_dim })

    -- Current match status card
    local st_y, st_h = sy + sh + 30, 94
    local matched = (info.status == "ok" or info.status == "bilibili_native")
    local st_col = matched and G.ok or G.warn
    ui.draw_glass_card(lines, sx, st_y, cw_inner, st_h, G.r_card, {
        fill_color = st_col, fill_alpha = "E8",
        border_color = st_col, border_alpha = "88",
    })
    if matched then
        ui.draw_text(lines, sx + 16, st_y + 20, "● 當前已匹配 B 站影片", { an = 4, font = FONT, fs = FS.sub, bold = true, color = G.ok })
        ui.draw_text(lines, sx + 16, st_y + 46, ui.utf8_truncate(info.title or info.bvid or "", 40), { an = 4, font = FONT, fs = FS.body, bold = true, color = G.text })
        local sub = string.format("稿件：%s ｜ UP：%s ｜ 彈幕：%s 條 ｜ 時長：%s",
            info.bvid or "未知", info.author or "未知", tostring(info.danmaku or 0), info.duration or "--:--")
        ui.draw_text(lines, sx + 16, st_y + 72, sub, { an = 4, font = FONT, fs = FS.meta, color = G.text_muted })
    else
        ui.draw_text(lines, sx + 16, st_y + 30, "○ 未匹配到 B 站影片，可搜尋標題或貼上連結", { an = 4, font = FONT, fs = FS.sub, bold = true, color = G.warn })
        ui.draw_text(lines, sx + 16, st_y + 60, info.message or "點選下方候選影片切換，或複製 B 站連結後點擊手動匹配", { an = 4, font = FONT, fs = FS.meta, color = G.text_muted })
    end

    -- Candidate list
    local cand_y = st_y + st_h + 22
    ui.draw_text(lines, sx, cand_y, "B 站候選影片列表（點選立即更換彈幕）", { an = 4, font = FONT, fs = FS.sub, bold = true, color = G.text_muted })
    cand_y = cand_y + 18
    local cands = info.candidates or {}
    if #cands == 0 then
        ui.draw_glass_card(lines, sx, cand_y, cw_inner, 48, G.r_card)
        ui.draw_text(lines, sx + cw_inner / 2, cand_y + 24, "暫無候選，點擊上方「搜尋」或複製 B 站連結後點擊下方「手動匹配」", {
            an = 5, font = FONT, fs = FS.meta, color = G.text_dim
        })
    else
        for i = 1, math.min(#cands, 4) do
            local c = cands[i]
            local id = "cand_" .. i
            local is_h = (hovered_btn == id)
            ui.draw_glass_card(lines, sx, cand_y, cw_inner, 44, G.r_card, {
                hovered = is_h, accent = BLUE,
                border_color = is_h and BLUE or nil,
                border_alpha = is_h and "40" or nil,
            })
            ui.draw_text(lines, sx + 14, cand_y + 22, string.format("{\\1c&H%s&\\b1}%d{\\1c&H%s&\\b%d}   %s",
                is_h and BLUE or G.text_muted, i, is_h and G.text or "EDEFF2", is_h and 1 or 0,
                ui.ass_escape(ui.utf8_truncate(c.title or c.bvid or "", 34))),
                { an = 4, font = FONT, fs = FS.body - 1, raw = true })
            ui.draw_text(lines, sx + cw_inner - 14, cand_y + 22, string.format("%s ｜ %d 彈幕 ｜ %s", c.author or "", c.danmaku or 0, c.duration or ""),
                { an = 6, font = FONT, fs = FS.meta, color = G.text_muted })
            add_zone(id, sx, cand_y, cw_inner, 44, c.bvid)
            cand_y = cand_y + 52
        end
    end

    -- Bottom clipboard preview & actions
    ui.draw_glass_divider(lines, sx, y0 + h - 76, cw_inner)
    local by, bh, mw, uw = y0 + h - 62, 42, 112, 98
    local cw_clip = cw_inner - mw - uw - 20
    local clip_bv = extract_clip_bili(mp.get_property("clipboard/text") or "")
    ui.draw_glass_card(lines, sx, by, cw_clip, bh, G.r_card, {
        border_color = clip_bv and BLUE or nil,
        border_alpha = clip_bv and "66" or nil,
    })
    ui.draw_text(lines, sx + 14, by + bh / 2, clip_bv and ("剪貼簿：" .. clip_bv) or "複製 B 站連結 (https://bilibili.com/video/BV...)",
        { an = 4, font = FONT, fs = FS.meta, bold = clip_bv ~= nil, color = clip_bv and BLUE or G.text_dim })
    ui.draw_glass_button(lines, sx + cw_clip + 10, by, mw, bh, "手動匹配", {
        variant = "primary", hovered = (hovered_btn == "manual"), fs = FS.btn, r = G.r_card, font = FONT, bold = true,
        accent = BLUE, accent_hover = BLUE_H,
    })
    add_zone("manual", sx + cw_clip + 10, by, mw, bh)
    ui.draw_glass_button(lines, sx + cw_clip + mw + 20, by, uw, bh, "清除彈幕", {
        variant = "danger", hovered = (hovered_btn == "unload"), fs = FS.btn, r = G.r_card, font = FONT
    })
    add_zone("unload", sx + cw_clip + mw + 20, by, uw, bh)

    osd.res_x, osd.res_y, osd.z, osd.hidden, osd.data = ww, wh, 2500, false, table.concat(lines, "\n")
    osd:update()
    end)
    if not ok then
        ui.clear_glass_blur(BLUR_OWNER)
        mp.msg.error("[b2y-menu] render error: " .. tostring(err))
    end
end

local function on_mouse_move()
    if not is_open then return end
    local z = ui.hit_test(buttons, mp.get_mouse_pos())
    local next_h = z and z.id or nil
    ui.set_cursor(next_h ~= nil)
    if next_h ~= hovered_btn then hovered_btn = next_h; render_menu() end
end

local function on_mouse_click()
    if not is_open then return end
    local mx, my = mp.get_mouse_pos()
    local x0, y0, w, h = get_card_pos()
    if mx < x0 or mx > x0 + w or my < y0 or my > y0 + h then return close_menu() end
    local z = ui.hit_test(buttons, mx, my)
    if not z then return end
    if z.id == "close" then
        close_menu()
    elseif z.id == "search" then
        local info = mp.get_property_native("user-data/b2y/info") or {}
        mp.commandv("script-message", "b2y-search", info.search_query or info.yt_title or mp.get_property("media-title") or "")
        mp.add_timeout(0.5, render_menu)
    elseif z.id:match("^cand_") and z.bvid then
        mp.osd_message("[B2Y] 正在載入候選彈幕: " .. z.bvid .. "...", 2.0)
        mp.commandv("script-message", "b2y-select-candidate", z.bvid)
        close_menu()
    elseif z.id == "manual" then
        mp.commandv("script-message", "b2y-manual-clipboard"); close_menu()
    elseif z.id == "unload" then
        mp.commandv("script-message", "b2y-unload"); close_menu()
    end
end

close_menu = function()
    if not is_open then return end
    is_open, hovered_btn = false, nil
    ui.set_cursor(false)
    ui.clear_glass_blur(BLUR_OWNER)
    pcall(ui.modal_drag_lock, false, drag_saved)
    for _, k in ipairs({ "b2y_panel_mbtn_left", "b2y_panel_mouse_move", "b2y_panel_esc", "b2y_panel_mbtn_right" }) do
        mp.remove_key_binding(k)
    end
    osd.hidden = true; osd.data = ''; osd:update()
end

local function open_menu()
    is_open, hovered_btn = true, nil
    pcall(function() drag_saved = ui.modal_drag_lock(true, drag_saved) end)
    mp.add_forced_key_binding("MBTN_LEFT", "b2y_panel_mbtn_left", on_mouse_click)
    mp.add_forced_key_binding("MOUSE_MOVE", "b2y_panel_mouse_move", on_mouse_move)
    mp.add_forced_key_binding("ESC", "b2y_panel_esc", close_menu)
    mp.add_forced_key_binding("MBTN_RIGHT", "b2y_panel_mbtn_right", close_menu)
    render_menu()
end

local function toggle_menu() if is_open then close_menu() else open_menu() end end

mp.observe_property("user-data/b2y/info", "native", function() if is_open then render_menu() end end)
mp.observe_property("osd-dimensions", "native", function() if is_open then render_menu() end end)
mp.register_event("end-file", close_menu)
mp.register_event("shutdown", close_menu)
mp.add_key_binding("Alt+y", "b2y-toggle-menu", toggle_menu)
mp.add_key_binding("Ctrl+b", "b2y-toggle-menu-ctrl", toggle_menu)
mp.register_script_message("b2y-open-menu", open_menu)
mp.register_script_message("b2y-close-menu", close_menu)
