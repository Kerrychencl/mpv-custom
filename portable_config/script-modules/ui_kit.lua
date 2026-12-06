-- Shared ModernGlass UI, ASS drawing, cursor, JSON, and Windows utility helpers for MPV scripts
local mp = require 'mp'
local utils = require 'mp.utils'
local assdraw = require 'mp.assdraw'

local M = {}

-- ModernGlass Unified Design Tokens (ASS BGR color format, aligned with modernz.conf)
M.GLASS = {
    font          = "Microsoft JhengHei",
    -- Primary Accent (ModernZ Warm Orange #FF8232)
    accent        = "3282FF",
    accent_hover  = "579AFF",
    accent_deep   = "0865C9",
    -- Glass Surfaces
    base          = "000000",
    fill_alpha    = "59",       -- ~65% black tint when GPU backdrop blur is active (crisp text contrast)
    fill_solid    = "24",       -- ~86% black tint fallback when blur is unavailable
    edge_color    = "FFFFFF",
    edge_alpha    = "DB",       -- ~14% white specular border
    rim_alpha1    = "AC",       -- top specular sheen band 1
    rim_alpha2    = "D6",       -- top specular sheen band 2
    card_color    = "FFFFFF",
    card_alpha    = "EA",       -- ~8.5% white frosted inner card
    card_hover    = "DE",       -- ~13% white frost hover
    card_border   = "E2",       -- ~12% white hairline border
    hover_pill    = "D6",       -- ~16% white frost hover pill
    press_pill    = "C4",       -- ~23% white frost pressed pill
    divider_alpha = "DE",       -- ~13% white 1px hairline divider
    scrim_alpha   = "B4",       -- ~30% subtle backdrop dim (lets glass blur breathe)
    -- Typography
    text          = "FFFFFF",
    text_muted    = "E4DCD4",   -- #D4DCE4 high-legibility cool gray
    text_dim      = "C4B7AE",   -- #AEB7C4 helper/placeholder gray
    -- Semantic Status
    ok            = "99D334",   -- #34D399 Emerald
    warn          = "24BFFB",   -- #FBBF24 Amber
    danger        = "5B5CF4",   -- #F45C5B Coral (matches modernz close hover)
    -- Radii
    r_panel       = 20,
    r_card        = 12,
    r_btn         = 10,
}

M.THEMES = {
    orange = { accent = "3282FF", accent_hover = "579AFF", accent_deep = "0865C9" }, -- #FF8232 (ModernZ default)
    pink   = { accent = "9972FB", accent_hover = "B08FFF", accent_deep = "754AD9" }, -- #FB7299 (BTR Thread Ripper)
    blue   = { accent = "ECAE00", accent_hover = "F5C233", accent_deep = "B88200" }, -- #00AEEC (Danmaku / B2Y)
}

local user32, hHand, hArrow
pcall(function()
    local ffi = require("ffi")
    if ffi.os == "Windows" then
        pcall(ffi.cdef, "void* LoadCursorA(void* hInstance, int lpCursorName); void* SetCursor(void* hCursor);")
        user32 = ffi.load("user32.dll")
        hHand = user32.LoadCursorA(nil, 32649)
        hArrow = user32.LoadCursorA(nil, 32512)
    end
end)

function M.set_cursor(is_hand)
    if not user32 then return end
    local h = is_hand and hHand or hArrow
    if h then user32.SetCursor(h) end
end

local cached_python
function M.get_python()
    if cached_python then return cached_python end
    local cfg = mp.command_native({"expand-path", "~~/"}) or ""
    local parent = cfg:gsub("[/\\]+$", ""):gsub("[/\\][^/\\]+$", "")
    for _, p in ipairs({ parent .. "\\python\\python.exe", cfg .. "\\python\\python.exe" }) do
        if utils.file_info(p) then cached_python = p; return p end
    end
    cached_python = "python"
    return cached_python
end

function M.get_osd_size()
    local ww, wh = mp.get_osd_size()
    if not ww or ww <= 0 then return 1280, 720 end
    return ww, wh
end

function M.is_glass_blur_active()
    return mp.get_property_bool("user-data/modernz/glass_blur_active", false)
end

function M.set_glass_blur(owner, rects)
    if not owner or owner == "" then return end
    if type(rects) ~= "table" or #rects == 0 then
        mp.commandv("script-message-to", "modernz", "glass-blur-clear", owner)
        return
    end
    local raw = utils.format_json(rects)
    if raw then mp.commandv("script-message-to", "modernz", "glass-blur-set", owner, raw) end
end

function M.clear_glass_blur(owner)
    if not owner or owner == "" then return end
    mp.commandv("script-message-to", "modernz", "glass-blur-clear", owner)
end

function M.load_json(path, defaults)
    local out = {}
    if defaults then for k, v in pairs(defaults) do out[k] = v end end
    local f = io.open(path, "r")
    if not f then return out, false end
    local raw = f:read("*a")
    f:close()
    local parsed = raw and utils.parse_json(raw)
    if type(parsed) == "table" then
        for k, v in pairs(parsed) do out[k] = v end
        return out, true
    end
    return out, false
end

function M.save_json(path, data)
    local raw = utils.format_json(data)
    if not raw then return false end
    local f = io.open(path, "w")
    if not f then return false end
    f:write(raw)
    f:close()
    return true
end

function M.utf8_truncate(str, max_chars)
    if not str or str == "" then return "" end
    local ulen, pos, len = 0, 1, #str
    while pos <= len do
        ulen = ulen + 1
        local b = str:byte(pos)
        local step = b >= 0xF0 and 4 or (b >= 0xE0 and 3 or (b >= 0xC0 and 2 or 1))
        if ulen > max_chars then return str:sub(1, pos - 1) .. "..." end
        pos = pos + step
    end
    return str
end

function M.extract_bili_id(str)
    if not str then return nil end
    local bvid = str:match("(BV[0-9A-Za-z]+)")
    if bvid then return bvid end
    local avid = str:match("[aA][vV](%d+)")
    return avid and ("av" .. avid) or nil
end

function M.ass_escape(s)
    return tostring(s or ""):gsub("\\", "\\\\"):gsub("{", "\\{"):gsub("}", "\\}")
end

function M.draw_rect(lines, x, y, w, h, color, alpha, r, border_color, border_w, border_alpha)
    local a = assdraw.ass_new()
    a:draw_start()
    if r and r > 0 then a:round_rect_cw(0, 0, w, h, r) else a:rect_cw(0, 0, w, h) end
    a:draw_stop()
    local b = border_w and border_w > 0
        and string.format("\\bord%.1f\\3c&H%s&\\3a&H%s&", border_w, border_color or color, border_alpha or alpha or "00")
        or "\\bord0"
    lines[#lines + 1] = string.format("{\\an7\\pos(%.1f,%.1f)%s\\shad0\\1c&H%s&\\1a&H%s&\\p1}%s{\\p0}",
        x, y, b, color or "1E1E1E", alpha or "00", a.text)
end

-- Draw a crisp 1px rounded ring (outline without inner bleed, matching ModernZ glass_rect)
function M.draw_ring(lines, x, y, w, h, r, thickness, color, alpha, extra_tags)
    local e = thickness or 1
    local a = assdraw.ass_new()
    a:draw_start()
    a:round_rect_cw(0, 0, w, h, r)
    a:round_rect_ccw(e, e, w - e, h - e, math.max(0, r - e))
    a:draw_stop()
    lines[#lines + 1] = string.format("{\\an7\\pos(%.1f,%.1f)\\bord0\\shad0\\1c&H%s&\\1a&H%s&%s\\p1}%s{\\p0}",
        x, y, color or M.GLASS.edge_color, alpha or M.GLASS.edge_alpha, extra_tags or "", a.text)
end

function M.draw_scrim(lines, ww, wh, alpha)
    M.draw_rect(lines, 0, 0, ww, wh, "000000", alpha or M.GLASS.scrim_alpha, 0)
end

-- Full ModernGlass Floating Panel (shadow + translucent dark tint + 1px specular border + top rim highlight)
function M.draw_glass_panel(lines, x, y, w, h, r, opts)
    opts = opts or {}
    r = r or M.GLASS.r_panel
    local blur_on = M.is_glass_blur_active()
    if opts.shadow ~= false then
        local sa = assdraw.ass_new()
        sa:draw_start()
        sa:round_rect_cw(0, opts.shadow_y or 5, w, h + (opts.shadow_y or 5), r)
        sa:draw_stop()
        lines[#lines + 1] = string.format("{\\an7\\pos(%.1f,%.1f)\\bord0\\shad0\\blur%g\\1c&H000000&\\1a&H%s&\\p1}%s{\\p0}",
            x, y, opts.shadow_blur or 14, opts.shadow_alpha or (blur_on and "A8" or "88"), sa.text)
    end
    local fill_a = opts.fill_alpha or (blur_on and M.GLASS.fill_alpha or M.GLASS.fill_solid)
    M.draw_rect(lines, x, y, w, h, opts.color or M.GLASS.base, fill_a, r)
    local edge_w = opts.edge_w or 1
    M.draw_ring(lines, x, y, w, h, r, edge_w, M.GLASS.edge_color, opts.edge_alpha or M.GLASS.edge_alpha)
    if opts.rim ~= false then
        local cut = math.min(r, h / 2)
        M.draw_ring(lines, x, y, w, h, r, edge_w, "FFFFFF", M.GLASS.rim_alpha1,
            string.format("\\blur0.5\\clip(%.1f,%.1f,%.1f,%.1f)", x - 2, y - 2, x + w + 2, y + cut * 0.5))
        M.draw_ring(lines, x, y, w, h, r, edge_w, "FFFFFF", M.GLASS.rim_alpha2,
            string.format("\\blur0.5\\clip(%.1f,%.1f,%.1f,%.1f)", x - 2, y + cut * 0.5, x + w + 2, y + cut))
    end
end

-- Inner Frosted Sub-Card inside a Glass Panel
function M.draw_glass_card(lines, x, y, w, h, r, opts)
    opts = opts or {}
    r = r or M.GLASS.r_card
    local ac = opts.accent or M.GLASS.accent
    local fill_c = opts.fill_color or M.GLASS.card_color
    local fill_a = opts.fill_alpha or (opts.hovered and M.GLASS.card_hover or M.GLASS.card_alpha)
    M.draw_rect(lines, x, y, w, h, fill_c, fill_a, r)
    local bd_c = opts.border_color or (opts.selected and ac or M.GLASS.edge_color)
    local bd_a = opts.border_alpha or (opts.selected and "40" or (opts.hovered and "CC" or M.GLASS.card_border))
    M.draw_ring(lines, x, y, w, h, r, opts.border_w or 1, bd_c, bd_a)
end

function M.draw_glass_divider(lines, x, y, w)
    M.draw_rect(lines, x, y, w, 1, "FFFFFF", M.GLASS.divider_alpha, 0)
end

function M.draw_text(lines, x, y, text, opts)
    opts = opts or {}
    lines[#lines + 1] = string.format("{\\an%d\\pos(%.1f,%.1f)\\fn%s\\fs%d\\b%d\\bord%.1f\\shad0\\1c&H%s&\\1a&H%s&}%s",
        opts.an or 7, x, y, opts.font or M.GLASS.font, opts.fs or 16,
        opts.bold and 1 or 0, opts.bord or 0, opts.color or "FFFFFF", opts.alpha or "00",
        opts.raw and tostring(text or "") or M.ass_escape(text))
end

-- ModernGlass Button (variant: "primary" | "secondary" | "soft_accent" | "ghost" | "danger")
function M.draw_glass_button(lines, x, y, w, h, label, opts)
    opts = opts or {}
    local r = opts.r or M.GLASS.r_btn
    local v = opts.variant or "secondary"
    local hov, sel = opts.hovered, opts.selected
    local ac = opts.accent or M.GLASS.accent
    local ach = opts.accent_hover or M.GLASS.accent_hover
    local tcol = opts.text_color or M.GLASS.text
    local bold = opts.bold

    if v == "primary" or (v == "secondary" and sel) then
        local bg = hov and ach or ac
        M.draw_rect(lines, x, y, w, h, bg, "0D", r)
        M.draw_ring(lines, x, y, w, h, r, 1, "FFFFFF", "C8")
        tcol = "FFFFFF"
        bold = true
    elseif v == "soft_accent" then
        M.draw_rect(lines, x, y, w, h, ac, hov and "B8" or "CC", r)
        M.draw_ring(lines, x, y, w, h, r, 1, ac, hov and "20" or "55")
        tcol = hov and "FFFFFF" or ac
        bold = true
    elseif v == "danger" then
        M.draw_rect(lines, x, y, w, h, hov and M.GLASS.danger or "FFFFFF", hov and "40" or M.GLASS.card_alpha, r)
        M.draw_ring(lines, x, y, w, h, r, 1, hov and M.GLASS.danger or "FFFFFF", hov and "40" or M.GLASS.card_border)
        tcol = hov and "FFFFFF" or M.GLASS.text_muted
    elseif v == "ghost" then
        if hov or sel then
            M.draw_rect(lines, x, y, w, h, "FFFFFF", sel and M.GLASS.press_pill or M.GLASS.hover_pill, r)
        end
        tcol = (hov or sel) and "FFFFFF" or (opts.text_color or M.GLASS.text_muted)
    else
        M.draw_rect(lines, x, y, w, h, "FFFFFF", hov and M.GLASS.hover_pill or M.GLASS.card_alpha, r)
        M.draw_ring(lines, x, y, w, h, r, 1, "FFFFFF", hov and "BA" or M.GLASS.card_border)
        tcol = hov and "FFFFFF" or (opts.text_color or "EDEFF2")
    end

    if label and label ~= "" then
        M.draw_text(lines, x + math.floor(w / 2), y + math.floor(h / 2), label, {
            an = 5, font = opts.font or M.GLASS.font, fs = opts.fs or 13,
            bold = bold or hov, color = tcol
        })
    end
end

-- ModernGlass Circular Close Button (X)
function M.draw_glass_close_btn(lines, cx, cy, size, hovered)
    local r = size / 2
    local x, y = cx - r, cy - r
    M.draw_rect(lines, x, y, size, size, hovered and M.GLASS.danger or "FFFFFF", hovered and "33" or "EE", r)
    M.draw_ring(lines, x, y, size, size, r, 1, hovered and M.GLASS.danger or "FFFFFF", hovered and "55" or "E0")
    M.draw_text(lines, cx, cy, "✕", {
        an = 5, font = M.GLASS.font, fs = math.floor(size * 0.52),
        bold = hovered, color = hovered and "FFFFFF" or M.GLASS.text_muted
    })
end

-- ModernGlass Capsule Toggle Switch
function M.draw_glass_switch(lines, x, y, w, h, on, hovered, accent, accent_hover)
    local ac = type(accent) == "table" and accent.accent or (accent or M.GLASS.accent)
    local ach = type(accent) == "table" and accent.accent_hover or (accent_hover or M.GLASS.accent_hover)
    if on then
        M.draw_rect(lines, x, y, w, h, hovered and ach or ac, "08", h / 2)
        M.draw_ring(lines, x, y, w, h, h / 2, 1, "FFFFFF", "C8")
    else
        M.draw_rect(lines, x, y, w, h, "FFFFFF", hovered and "D4" or "E2", h / 2)
        M.draw_ring(lines, x, y, w, h, h / 2, 1, "FFFFFF", "CC")
    end
    local pad = math.max(3, math.floor(h * 0.14))
    local ks = h - pad * 2
    local kx = on and (x + w - ks - pad) or (x + pad)
    M.draw_rect(lines, kx, y + pad, ks, ks, "FFFFFF", "00", ks / 2)
end

-- ModernGlass Slider (matches ModernZ warm orange seekbar & handle)
function M.draw_glass_slider(lines, xs, xe, ym, ratio, opts)
    opts = opts or {}
    ratio = math.max(0, math.min(1, ratio or 0))
    local ac = opts.accent or M.GLASS.accent
    local th = opts.track_h or 4
    local w = xe - xs
    local xt = xs + ratio * w
    M.draw_rect(lines, xs, ym - th / 2, w, th, "FFFFFF", "D4", th / 2)
    if xt > xs then
        M.draw_rect(lines, xs, ym - th / 2, math.max(th, xt - xs), th, ac, "00", th / 2)
    end
    if opts.dots then
        for _, dr in ipairs(opts.dots) do
            local dx = xs + dr * w
            local filled = dr <= ratio + 0.001
            M.draw_rect(lines, dx - 2, ym - 2, 4, 4, "FFFFFF", filled and "10" or "88", 2)
        end
    end
    local tr = (opts.hovered or opts.dragging) and 8 or 7
    M.draw_rect(lines, xt - tr, ym - tr, tr * 2, tr * 2, "FFFFFF", "00", tr)
    M.draw_ring(lines, xt - tr, ym - tr, tr * 2, tr * 2, tr, 2, ac, "00")
end

-- ModernGlass Vector Rounded Checkbox (clean checkmark, no jagged Unicode glyphs)
function M.draw_glass_checkbox(lines, x, y, size, checked, hovered, accent, accent_hover)
    local ac = type(accent) == "table" and accent.accent or (accent or M.GLASS.accent)
    local ach = type(accent) == "table" and accent.accent_hover or (accent_hover or M.GLASS.accent_hover)
    local r = math.max(4, math.floor(size * 0.28))
    if checked then
        M.draw_rect(lines, x, y, size, size, hovered and ach or ac, "08", r)
        M.draw_ring(lines, x, y, size, size, r, 1, "FFFFFF", "C0")
        M.draw_text(lines, x + size / 2, y + size / 2, "✓", {
            an = 5, font = M.GLASS.font, fs = math.floor(size * 0.78), bold = true, color = "FFFFFF"
        })
    else
        M.draw_rect(lines, x, y, size, size, "FFFFFF", hovered and "DB" or "EE", r)
        M.draw_ring(lines, x, y, size, size, r, 1, "FFFFFF", hovered and "90" or "C8")
    end
end

-- Legacy helpers kept for backward compatibility
function M.draw_toggle(lines, x, y, w, h, on, hovered, accent)
    M.draw_glass_switch(lines, x, y, w, h, on, hovered, accent)
end

function M.draw_slider(lines, x, y, w, h, ratio, hovered, accent)
    M.draw_glass_slider(lines, x, x + w, y + h / 2, ratio, { hovered = hovered, accent = accent })
end

function M.hit_test(zones, mx, my)
    if not mx or not my then return nil end
    for i = #zones, 1, -1 do
        local z = zones[i]
        if mx >= z.x1 and mx <= z.x2 and my >= z.y1 and my <= z.y2 then return z end
    end
    return nil
end

function M.modal_drag_lock(lock, saved)
    saved = saved or {}
    if lock then
        saved.win = mp.get_property("window-dragging") or "yes"
        mp.set_property("window-dragging", "no")
    else
        mp.set_property("window-dragging", saved.win or "yes")
    end
    return saved
end

return M
