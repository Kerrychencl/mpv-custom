-- hold-speed.lua: 長按右方向鍵 3 倍速播放（仿 B 站，含頂部毛玻璃膠囊提示）
local mp = require 'mp'
local opt = require 'mp.options'
local assdraw = require 'mp.assdraw'

local opts = {
    hold_speed = 3.0,
    hold_threshold = 0.25,
    short_seek = 5,
    show_osd = true,
}
opt.read_options(opts, 'hold-speed')

local is_down = false
local is_holding = false
local saved_speed = nil
local saved_pause = false
local active_speed = opts.hold_speed
local hold_timer = nil
local anim_timer = nil
local anim_phase = 0

local osd = mp.create_osd_overlay('ass-events')
osd.res_x = 1280
osd.res_y = 720
osd.hidden = true

local function format_speed(v)
    return (string.format('%.2f', v or 1):gsub('0$', '')) .. 'x'
end

local function kill_timer(t)
    if t then t:kill() end
    return nil
end

local function render_pill()
    if not opts.show_osd or not is_holding then return end
    local spd_txt = format_speed(active_speed)
    local suffix_txt = '倍速播放中'
    local cx, cy = 640, 48
    local pill_h = 34
    local pill_r = 17
    local spd_w = #spd_txt * 9.2
    local suf_w = 5 * 14.5
    local icon_w = 24
    local pad_x = 16
    local gap1, gap2 = 8, 6
    local content_w = icon_w + gap1 + spd_w + gap2 + suf_w
    local pill_w = math.max(156, math.ceil(content_w + pad_x * 2))
    local x0 = cx - pill_w / 2
    local y0 = cy - pill_h / 2

    local lines = {}
    local function add_box(x, y, w, h, r, color, alpha, bord, bcolor, balpha, blur)
        local a = assdraw.ass_new()
        a:draw_start()
        a:round_rect_cw(x, y, x + w, y + h, r)
        a:draw_stop()
        local tags = string.format(
            '{\\an7\\pos(0,0)\\1c&H%s&\\1a&H%s&\\bord%s\\3c&H%s&\\3a&H%s&\\shad0\\blur%s}',
            color, alpha, tostring(bord or 0), bcolor or color, balpha or 'FF', tostring(blur or 0)
        )
        lines[#lines + 1] = tags .. a.text
    end

    -- Soft drop shadow
    add_box(x0 - 1, y0 + 2, pill_w + 2, pill_h + 2, pill_r + 1, '000000', 'B8', 0, '000000', 'FF', 5)
    -- ModernGlass dark frosted pill + specular hairline border
    add_box(x0, y0, pill_w, pill_h, pill_r, '000000', '4C', 1, 'FFFFFF', 'D4', 0)

    -- Left pulsing double right-pointing arrows (ASS vector)
    local ax = x0 + pad_x
    local ay = cy
    local a1_alpha = (anim_phase == 0) and '00' or '8A'
    local a2_alpha = (anim_phase == 1) and '00' or '8A'
    local function add_arrow(x, alpha)
        local a = assdraw.ass_new()
        a:draw_start()
        a:move_to(x, ay - 5.5)
        a:line_to(x + 8.5, ay)
        a:line_to(x, ay + 5.5)
        a:line_to(x, ay - 5.5)
        a:draw_stop()
        lines[#lines + 1] = string.format(
            '{\\an7\\pos(0,0)\\bord0\\shad0\\1c&H3282FF&\\1a&H%s&}%s',
            alpha, a.text
        )
    end
    add_arrow(ax, a1_alpha)
    add_arrow(ax + 10, a2_alpha)

    -- Speed value + label text
    local tx_spd = ax + icon_w + gap1
    lines[#lines + 1] = string.format(
        '{\\an4\\pos(%.1f,%.1f)\\bord0\\shad0\\fnMicrosoft JhengHei\\fs15\\b1\\1c&HFFFFFF&\\1a&H00&}%s',
        tx_spd, cy, spd_txt
    )
    lines[#lines + 1] = string.format(
        '{\\an4\\pos(%.1f,%.1f)\\bord0\\shad0\\fnMicrosoft JhengHei\\fs13\\b0\\1c&HE4DCD4&\\1a&H14&}%s',
        tx_spd + spd_w + gap2, cy, suffix_txt
    )

    osd.res_x = 1280
    osd.res_y = 720
    osd.hidden = false
    osd.data = table.concat(lines, '\n')
    osd:update()
end

local function hide_pill()
    anim_timer = kill_timer(anim_timer)
    if not osd.hidden or osd.data ~= '' then
        osd.data = ''
        osd.hidden = true
        osd:update()
    end
end

local function show_pill(target_speed)
    active_speed = target_speed
    if not opts.show_osd then return end
    anim_phase = 0
    render_pill()
    anim_timer = kill_timer(anim_timer)
    anim_timer = mp.add_periodic_timer(0.35, function()
        if not is_holding then
            hide_pill()
            return
        end
        anim_phase = 1 - anim_phase
        render_pill()
    end)
end

local function restore_and_reset()
    hold_timer = kill_timer(hold_timer)
    local was_holding = is_holding
    local restore_spd = saved_speed
    local restore_pause = saved_pause
    is_down = false
    is_holding = false
    saved_speed = nil
    saved_pause = false
    hide_pill()
    if was_holding then
        if restore_spd and restore_spd > 0 then
            mp.set_property_number('speed', restore_spd)
        end
        if restore_pause then
            mp.set_property_bool('pause', true)
        end
    end
end

local function clear_without_restore()
    hold_timer = kill_timer(hold_timer)
    is_down = false
    is_holding = false
    saved_speed = nil
    saved_pause = false
    hide_pill()
end

local function is_blocked_media()
    return mp.get_property_bool('idle-active', false)
        or mp.get_property_bool('current-tracks/video/image', false)
end

local function on_right_key(ev)
    local kind = ev and ev.event or 'press'
    if kind == 'repeat' then
        return
    elseif kind == 'down' then
        if is_blocked_media() or is_down then return end
        is_down = true
        is_holding = false
        hold_timer = kill_timer(hold_timer)
        hold_timer = mp.add_timeout(opts.hold_threshold, function()
            hold_timer = nil
            if not is_down or is_blocked_media() then return end
            if mp.get_property_bool('focused', true) == false then
                is_down = false
                return
            end
            saved_speed = mp.get_property_number('speed', 1)
            saved_pause = mp.get_property_bool('pause', false)
            is_holding = true
            if saved_pause then
                mp.set_property_bool('pause', false)
            end
            local target = math.max(opts.hold_speed, saved_speed)
            mp.set_property_number('speed', target)
            show_pill(target)
        end)
    elseif kind == 'up' then
        hold_timer = kill_timer(hold_timer)
        if is_holding then
            restore_and_reset()
        elseif is_down then
            is_down = false
            mp.commandv('seek', tostring(opts.short_seek), 'relative+exact')
        end
    elseif kind == 'press' then
        if not is_blocked_media() then
            mp.commandv('seek', tostring(opts.short_seek), 'relative+exact')
        end
    end
end

mp.add_key_binding(nil, 'right', on_right_key, { complex = true })

mp.observe_property('focused', 'bool', function(_, focused)
    if focused == false then
        if is_holding then
            restore_and_reset()
        elseif is_down then
            clear_without_restore()
        end
    end
end)

mp.register_event('start-file', clear_without_restore)
mp.register_event('end-file', clear_without_restore)
mp.register_event('shutdown', clear_without_restore)
