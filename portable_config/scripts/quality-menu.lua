-- quality-menu.lua: Stream video & audio quality switcher (ASS OSD menu)
local mp = require 'mp'
local utils = require 'mp.utils'
local msg = require 'mp.msg'
local assdraw = require 'mp.assdraw'
local opt = require 'mp.options'
local ok_ui, ui = pcall(require, 'ui_kit')
if not ok_ui then
    local base = debug.getinfo(1, 'S').source:match('^@(.+)[/\\]scripts[/\\]')
    if base then package.path = base .. '/script-modules/?.lua;' .. package.path end
    ok_ui, ui = pcall(require, 'ui_kit')
end

local opts = {
    up_binding = 'UP WHEEL_UP',
    down_binding = 'DOWN WHEEL_DOWN',
    select_binding = 'ENTER MBTN_LEFT',
    close_menu_binding = 'ESC MBTN_RIGHT',
    selected_and_active = '▶  - ',
    selected_and_inactive = '●  - ',
    unselected_and_active = '▷ - ',
    unselected_and_inactive = '○ - ',
    scale_playlist_by_window = true,
    style_ass_tags = '{\\fnmonospace\\fs25\\bord1}',
    shift_x = 0,
    shift_y = 0,
    text_padding_x = 5,
    text_padding_y = 10,
    curtain_opacity = 0.7,
    menu_timeout = 6,
    fetch_formats = true,
    quality_strings_video = '[ {"4320p":"bestvideo[height<=?4320p]"},{"2160p":"bestvideo[height<=?2160]"},{"1440p":"bestvideo[height<=?1440]"},{"1080p":"bestvideo[height<=?1080]"},{"720p":"bestvideo[height<=?720]"},{"480p":"bestvideo[height<=?480]"},{"360p":"bestvideo[height<=?360]"},{"240p":"bestvideo[height<=?240]"},{"144p":"bestvideo[height<=?144]"} ]',
    quality_strings_audio = '[ {"default":"bestaudio/best"} ]',
    start_with_menu = false,
    include_unknown = false,
    hide_identical_columns = true,
    columns_video = '-resolution,frame_rate,dynamic_range|language,bitrate_total,size,-codec_video,-codec_audio',
    columns_audio = 'audio_sample_rate,bitrate_total|size,language,-codec_audio',
    sort_video = 'height,fps,tbr,size,format_id',
    sort_audio = 'asr,tbr,size,format_id',
}
opt.read_options(opts, 'quality-menu')

local function str_split(input, sep)
    local t = {}
    for s in (input or ''):gmatch('([^' .. (sep or '%s') .. ']+)') do t[#t + 1] = s end
    return t
end

local function strip_minus(list)
    local out, minus = {}, {}
    for i, v in ipairs(list) do
        if v:sub(1, 1) == '-' then v = v:sub(2); minus[v] = true end
        out[i] = v
    end
    return out, minus
end

local function parse_predefined(str, name)
    local json, err = utils.parse_json(str)
    if err or type(json) ~= 'table' then
        msg.error('Error while parsing JSON of option ' .. name .. ': ' .. tostring(err))
        return {}
    end
    local fmts = {}
    for i, f in ipairs(json) do
        local label, id = next(f)
        fmts[i] = { label = label, id = id }
    end
    return fmts
end

opts.predefined_data = {
    video_formats = parse_predefined(opts.quality_strings_video, 'quality_strings_video'),
    audio_formats = parse_predefined(opts.quality_strings_audio, 'quality_strings_audio'),
}
opts.font_size = tonumber(opts.style_ass_tags:match('\\fs(%d+%.?%d*)')) or mp.get_property_number('osd-font-size') or 25
opts.curtain_opacity = math.max(math.min(opts.curtain_opacity, 1), 0)

local function parse_columns(def)
    local cols, align_left = strip_minus(str_split(def, '|,'))
    return { all = cols, align_left = align_left }
end
opts.columns_video = parse_columns(opts.columns_video)
opts.columns_audio = parse_columns(opts.columns_audio)

local function scale_unit(val, base, units)
    if val == nil then return '' end
    local idx = 1
    while val > base and idx < #units do
        val = val / base
        idx = idx + 1
    end
    return string.format('%.1f%s', val, units[idx])
end

local function reload_resume()
    local dur = mp.get_property_native('duration')
    local time_pos = mp.get_property('time-pos')
    mp.command('playlist-play-index current')
    if dur and dur > 0 and time_pos then
        local reload_path = mp.get_property('path')
        local seeker, clear_seeker
        seeker = function()
            mp.unregister_event(seeker)
            mp.unregister_event(clear_seeker)
            if mp.get_property('path') == reload_path then
                mp.commandv('seek', time_pos, 'absolute+exact')
            end
        end
        clear_seeker = function(ev)
            if ev and ev.reason ~= 'redirect' and mp.get_property('path') ~= reload_path then
                mp.unregister_event(seeker)
                mp.unregister_event(clear_seeker)
            end
        end
        mp.register_event('file-loaded', seeker)
        mp.register_event('end-file', clear_seeker)
    end
end

local open_kind, is_fetching_msg, current_url, destructor = nil, false, nil, nil
local url_data = {}
local menu_open, menu_close

local osd = mp.create_osd_overlay('ass-events')
local osd_timer = mp.add_timeout(1, function() menu_close() end)
osd_timer:kill()

local function hide_osd()
    osd.data = ''; osd:update()
    osd.hidden = true; osd:update()
end

local function osd_message(message, duration)
    osd.res_x, osd.res_y, osd.hidden, osd.data = 1280, 720, false, message
    osd:update()
    osd_timer.timeout = duration
    osd_timer:kill()
    osd_timer:resume()
end

local function process_json(json)
    local function is_video(f) return (opts.include_unknown or f.vcodec) and f.vcodec ~= 'none' or false end
    local function is_audio(f) return (opts.include_unknown or f.acodec) and f.acodec ~= 'none' or false end

    local req_v, req_a
    for _, f in ipairs(json.requested_formats or json.requested_downloads or {}) do
        if is_video(f) then req_v = f.format_id
        elseif is_audio(f) then req_a = f.format_id end
    end

    local v_fmts, a_fmts, all = {}, {}, {}
    for i = #json.formats, 1, -1 do
        local f = json.formats[i]
        if is_video(f) then v_fmts[#v_fmts + 1] = f; all[#all + 1] = f
        elseif is_audio(f) then a_fmts[#a_fmts + 1] = f; all[#all + 1] = f end
    end

    for _, f in ipairs(all) do
        f.size = f.filesize or f.filesize_approx
        f.frame_rate, f.bitrate_total, f.bitrate_video, f.bitrate_audio = f.fps, f.tbr, f.vbr, f.abr
        f.codec_video, f.codec_audio, f.audio_sample_rate = f.vcodec, f.acodec, f.asr
    end

    local function sort_by(list, spec)
        local keys, rev = strip_minus(str_split(spec, ','))
        if #keys == 0 then return end
        table.sort(list, function(a, b)
            for _, prop in ipairs(keys) do
                local av, bv = a[prop], b[prop]
                if av and bv and type(av) ~= 'table' and av ~= bv then
                    return rev[prop] and (av < bv) or (av > bv)
                end
            end
            return false
        end)
    end
    sort_by(v_fmts, opts.sort_video)
    sort_by(a_fmts, opts.sort_audio)

    local raw_v = {}
    for i, f in ipairs(v_fmts) do
        raw_v[i] = {
            id = tostring(f.format_id or ''),
            width = tonumber(f.width) or 0,
            height = tonumber(f.height) or 0,
            fps = tonumber(f.fps) or 0,
            tbr = tonumber(f.tbr) or 0,
            vbr = tonumber(f.vbr) or 0,
            vcodec = type(f.vcodec) == 'string' and f.vcodec or '',
            dynamic_range = type(f.dynamic_range) == 'string' and f.dynamic_range or '',
            format_note = type(f.format_note) == 'string' and f.format_note or '',
        }
    end

    local size_units = { 'B  ', 'KiB', 'MiB', 'GiB' }
    local br_units = { 'Kbps', 'Mbps', 'Gbps' }
    for _, f in ipairs(all) do
        local approx = (not f.filesize and f.filesize_approx) and '~' or ''
        f.size = approx .. scale_unit(f.size, 1024, size_units)
        f.frame_rate = f.fps and (f.fps .. 'fps') or ''
        f.bitrate_total = scale_unit(f.tbr, 1000, br_units)
        f.bitrate_video = scale_unit(f.vbr, 1000, br_units)
        f.bitrate_audio = scale_unit(f.abr, 1000, br_units)
        f.codec_video = f.vcodec == nil and 'unknown' or (f.vcodec == 'none' and '' or f.vcodec)
        f.codec_audio = f.acodec == nil and 'unknown' or (f.acodec == 'none' and '' or f.acodec)
        f.audio_sample_rate = f.asr and (tostring(f.asr) .. 'Hz') or ''
    end

    local function convert(raw, cols)
        local out = {}
        for i, f in ipairs(raw) do
            local props = {}
            for _, p in ipairs(cols) do props[p] = tostring(f[p] or '') end
            out[i] = { properties = props, id = f.format_id }
        end
        return out
    end

    return {
        video_formats = convert(v_fmts, opts.columns_video.all),
        audio_formats = convert(a_fmts, opts.columns_audio.all),
        video_active_id = req_v,
        audio_active_id = req_a,
        raw_video_formats = raw_v,
    }
end

local function publish_quality_state()
    local d = current_url and url_data[current_url] or nil
    if not (current_url and d and d.raw_video_formats) then
        mp.set_property_native('user-data/quality-menu/state', nil)
        return
    end
    mp.set_property_native('user-data/quality-menu/state', {
        url = current_url,
        active_id = d.video_active_id or '',
        formats = d.raw_video_formats,
    })
end

local function get_url()
    local path = mp.get_property('path')
    if not path then return nil end
    local stripped, n = path:gsub('^ytdl://', '')
    if n > 0 then return stripped end
    if path:match('^[%w]-://[-a-zA-Z0-9@:%._\\+~#=]+%.[a-zA-Z0-9()][a-zA-Z0-9()]?[a-zA-Z0-9()]?[a-zA-Z0-9()]?[a-zA-Z0-9()]?[a-zA-Z0-9()]?[-a-zA-Z0-9()@:%_\\+.~#?&/=]*') then
        return path
    end
end

local function sanitize_id(id, fmts)
    return id or (fmts[1] and fmts[1].id) or ''
end

local function format_string(vid, aid)
    if #vid > 0 and #aid > 0 then return vid .. '+' .. aid end
    return #vid > 0 and vid or aid
end

local function set_format(url, v_id, a_id)
    local d = url_data[url]
    if not d or (d.video_active_id == v_id and d.audio_active_id == a_id) then return end
    d.video_active_id, d.audio_active_id = v_id, a_id
    publish_quality_state()
    local cur = mp.get_property('path') or ''
    if url == cur or url == cur:gsub('^ytdl://', '') then reload_resume() end
end

local function format_table(fmts, cols, align_left)
    local widths, identical = {}, {}
    for _, f in ipairs(fmts) do
        for col, prop in ipairs(cols) do
            local w = #f.properties[prop]
            if not widths[col] or widths[col] < w then widths[col] = w end
        end
    end
    if #fmts >= 2 and opts.hide_identical_columns then
        for _, prop in ipairs(cols) do
            local first = fmts[1].properties[prop]
            local same = true
            for i = 2, #fmts do
                if fmts[i].properties[prop] ~= first then same = false; break end
            end
            identical[prop] = same
        end
    end

    local shown = {}
    for i, w in ipairs(widths) do
        local prop = cols[i]
        if w > 0 and not identical[prop] then
            shown[#shown + 1] = { prop = prop, width = w, left = align_left[prop] }
        end
    end

    local rows = {}
    for i, f in ipairs(fmts) do
        local row = {}
        for j, c in ipairs(shown) do
            local w = math.min(c.width * (c.left and -1 or 1), 99)
            row[j] = string.format('%' .. w .. 's', f.properties[c.prop] or '')
        end
        rows[i] = table.concat(row, '  '):gsub('%s+$', '')
    end
    return rows
end

local function for_each_key(keys, name, fn)
    if not keys then fn(nil, name); return end
    local i = 1
    for key in keys:gmatch('[^%s]+') do
        fn(key, name .. (i == 1 and '' or i))
        i = i + 1
    end
end

local function text_menu_open(fmts, active_id, kind)
    local is_video = kind == 'video'
    local other_kind = is_video and 'audio' or 'video'
    local title_zh = is_video and '串流視訊畫質' or '串流音訊音軌'
    local other_zh = is_video and '切換至音訊軌 ›' or '切換至視訊畫質 ›'
    local active, selected = 0, 1
    for i, f in ipairs(fmts) do
        if f.id == active_id then active, selected = i, i; break end
    end
    if active_id == '' then active, selected = #fmts + 1, #fmts + 1 end

    local G = ui and ui.GLASS or {
        font = 'Microsoft JhengHei', accent = '3282FF', text = 'FFFFFF',
        text_muted = 'C4B7AE', text_dim = '94877E', hover_pill = 'DB', r_panel = 20,
    }
    local BLUR_OWNER = 'quality-menu'
    local width, height = 1280, 720
    local num_options = #fmts > 0 and (#fmts + 2) or 1
    local max_vis = math.min(num_options, 11)
    local max_scroll = math.max(num_options - max_vis, 0)
    local scroll_offset = math.min(math.max(selected - math.ceil(max_vis / 2), 0), max_scroll)
    local row_zones, card_rect, sb_rect = {}, nil, nil
    local dragging_sb, sb_hovered, drag_grab_offset, drag_ratio = false, false, 0, nil
    local prev_win_drag, prev_builtin_drag = 'yes', 'yes'

    local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end

    local function reset_timer()
        osd_timer:kill()
        if opts.menu_timeout > 0 and not dragging_sb then
            osd_timer.timeout = opts.menu_timeout
            osd_timer:resume()
        end
    end

    local function in_rect(r, x, y)
        return r and x >= r.x1 and x <= r.x2 and y >= r.y1 and y <= r.y2
    end

    local function draw_menu()
        local ok, err = pcall(function()
        local lines = {}
        row_zones = {}
        sb_rect = nil

        local header_h, footer_h, row_h, pad = 54, 16, 36, 18
        local card_w = math.min(620, width - 40)
        local card_h = header_h + max_vis * row_h + footer_h
        local x0 = math.floor((width - card_w) / 2)
        local y0 = math.floor((height - card_h) / 2)
        card_rect = { x1 = x0, y1 = y0, x2 = x0 + card_w, y2 = y0 + card_h }
        scroll_offset = clamp(scroll_offset, 0, max_scroll)

        if ui then
            ui.set_glass_blur(BLUR_OWNER, { { x = x0, y = y0, w = card_w, h = card_h, r = G.r_panel, rx = width, ry = height } })
            ui.draw_scrim(lines, width, height)
            ui.draw_glass_panel(lines, x0, y0, card_w, card_h, G.r_panel)
            ui.draw_text(lines, x0 + pad + 4, y0 + 28, title_zh, { an = 4, font = G.font, fs = 18, bold = true, color = G.text })
            ui.draw_text(lines, x0 + card_w - pad - 4, y0 + 28, string.format('%d 個選項 ｜ Esc 關閉', #fmts), {
                an = 6, font = G.font, fs = 12, color = G.text_muted,
            })
            ui.draw_glass_divider(lines, x0 + pad, y0 + header_h - 4, card_w - pad * 2)

            local has_sb = max_scroll > 0
            local row_right = has_sb and (x0 + card_w - 24) or (x0 + card_w - 10)
            local row_w = row_right - (x0 + 10)
            local list_top = y0 + header_h + 2

            for r = 1, max_vis do
                local idx = scroll_offset + r
                if idx > num_options then break end
                local ry = list_top + (r - 1) * row_h
                local is_sel = (idx == selected)
                local is_act = (idx == active)
                if is_sel then
                    ui.draw_rect(lines, x0 + 10, ry + 2, row_w, row_h - 4, 'FFFFFF', G.hover_pill, 10)
                end
                local label
                if #fmts > 0 then
                    if idx <= #fmts then label = fmts[idx].label
                    elseif idx == #fmts + 1 then label = '停用此軌道 (Disabled)'
                    else label = other_zh end
                else
                    label = other_zh
                end
                local dot_x = x0 + pad + 10
                if is_act then
                    ui.draw_text(lines, dot_x, ry + row_h / 2, '●', { an = 5, font = G.font, fs = 11, color = G.accent })
                elseif is_sel then
                    ui.draw_text(lines, dot_x, ry + row_h / 2, '›', { an = 5, font = G.font, fs = 15, bold = true, color = G.accent })
                end
                local is_switch = (idx == num_options)
                ui.draw_text(lines, x0 + pad + 26, ry + row_h / 2, label, {
                    an = 4, font = is_switch and G.font or 'Consolas',
                    fs = is_switch and 14 or 15, bold = is_sel or is_act,
                    color = is_act and G.accent or (is_sel and G.text or (is_switch and G.text_muted or 'E6E9EE')),
                })
                row_zones[#row_zones + 1] = { idx = idx, x1 = x0 + 10, y1 = ry, x2 = row_right, y2 = ry + row_h }
            end

            if has_sb then
                local sb_w = 8
                local sb_x = x0 + card_w - 16
                local track_y = list_top + 4
                local track_h = max_vis * row_h - 8
                local thumb_h = clamp(math.floor(track_h * (max_vis / num_options) + 0.5), 36, track_h)
                local thumb_travel = math.max(track_h - thumb_h, 0)
                local ratio = (dragging_sb and drag_ratio ~= nil) and drag_ratio or (scroll_offset / max_scroll)
                local thumb_y = track_y + math.floor(thumb_travel * clamp(ratio, 0, 1) + 0.5)

                ui.draw_rect(lines, sb_x, track_y, sb_w, track_h, 'FFFFFF', 'E8', 4)
                local thumb_col = dragging_sb and G.accent or 'FFFFFF'
                local thumb_alpha = dragging_sb and '20' or (sb_hovered and '60' or 'A0')
                ui.draw_rect(lines, sb_x, thumb_y, sb_w, thumb_h, thumb_col, thumb_alpha, 4)

                sb_rect = {
                    x1 = sb_x - 8, y1 = track_y - 4, x2 = x0 + card_w - 2, y2 = track_y + track_h + 4,
                    track_y = track_y, track_h = track_h,
                    thumb_y = thumb_y, thumb_h = thumb_h, thumb_travel = thumb_travel,
                }
            end

            osd.z = 2500
            osd.data = table.concat(lines, '\n')
        else
            osd.data = ''
        end
        osd:update()
        end)
        if not ok then
            if ui then ui.clear_glass_blur(BLUR_OWNER) end
            msg.error('[quality-menu] draw_menu error: ' .. tostring(err))
        end
    end

    local function update_dimensions()
        local ww, wh = mp.get_osd_size()
        width, height = (ww and ww > 0) and ww or 1280, (wh and wh > 0) and wh or 720
        osd.res_x, osd.res_y = width, height
        draw_menu()
    end

    if open_kind and not is_fetching_msg and destructor then destructor() end

    pcall(function()
        prev_win_drag = mp.get_property('window-dragging') or 'yes'
        prev_builtin_drag = mp.get_property('input-builtin-dragging') or 'yes'
        mp.set_property('window-dragging', 'no')
        mp.set_property('input-builtin-dragging', 'no')
    end)

    mp.observe_property('osd-dimensions', 'native', update_dimensions)
    update_dimensions()

    local function move(delta)
        selected = ((selected - 1 + delta) % num_options) + 1
        if selected <= scroll_offset then
            scroll_offset = selected - 1
        elseif selected > scroll_offset + max_vis then
            scroll_offset = selected - max_vis
        end
        reset_timer()
        draw_menu()
    end

    local function scroll_wheel(delta)
        if max_scroll <= 0 then return move(delta) end
        local step = max_scroll >= 4 and 2 or 1
        local new_scroll = clamp(scroll_offset + delta * step, 0, max_scroll)
        if new_scroll ~= scroll_offset then
            scroll_offset = new_scroll
            local mx, my = mp.get_mouse_pos()
            if mx and my then
                for i, z in ipairs(row_zones) do
                    if mx >= z.x1 and mx <= z.x2 and my >= z.y1 and my <= z.y2 then
                        selected = clamp(scroll_offset + i, 1, num_options)
                        break
                    end
                end
            end
            draw_menu()
        end
        reset_timer()
    end

    local function apply_sb_drag(my)
        if not sb_rect or max_scroll <= 0 then return end
        local travel = sb_rect.thumb_travel
        local ratio = travel > 0 and clamp((my - drag_grab_offset - sb_rect.track_y) / travel, 0, 1) or 0
        drag_ratio = ratio
        scroll_offset = clamp(math.floor(ratio * max_scroll + 0.5), 0, max_scroll)
        draw_menu()
    end

    local function confirm_selection()
        if selected == num_options then
            mp.unobserve_property(update_dimensions)
            if ui then ui.clear_glass_blur(BLUR_OWNER) end
            menu_open(other_kind)
            return
        end
        menu_close()
        if selected == active or not current_url then return end
        local id = fmts[selected] and fmts[selected].id or ''
        local d = url_data[current_url]
        if is_video then set_format(current_url, id, sanitize_id(d.audio_active_id, d.audio_formats))
        else set_format(current_url, sanitize_id(d.video_active_id, d.video_formats), id) end
    end

    local function on_mouse_move()
        local mx, my = mp.get_mouse_pos()
        if not mx or not my then return end
        if dragging_sb then
            if ui then ui.set_cursor(true) end
            apply_sb_drag(my)
            return
        end
        reset_timer()
        local new_sb_h = in_rect(sb_rect, mx, my)
        local hit = nil
        if not new_sb_h then
            for _, z in ipairs(row_zones) do
                if mx >= z.x1 and mx <= z.x2 and my >= z.y1 and my <= z.y2 then hit = z.idx; break end
            end
        end
        if ui then ui.set_cursor(new_sb_h or hit ~= nil) end
        local changed = (new_sb_h ~= sb_hovered) or (hit ~= nil and hit ~= selected)
        sb_hovered = new_sb_h
        if hit then selected = hit end
        if changed then draw_menu() end
    end

    local function on_mouse_btn(e)
        if e.event == 'up' then
            if dragging_sb then
                dragging_sb, drag_ratio = false, nil
                local mx, my = mp.get_mouse_pos()
                sb_hovered = (mx and my) and in_rect(sb_rect, mx, my) or false
                reset_timer()
                draw_menu()
            end
            return
        end
        if e.event ~= 'down' then return end
        local mx, my = mp.get_mouse_pos()
        if not mx or not my then return end
        if card_rect and not in_rect(card_rect, mx, my) then
            menu_close(); return
        end
        if in_rect(sb_rect, mx, my) then
            dragging_sb = true
            sb_hovered = true
            osd_timer:kill()
            if my >= sb_rect.thumb_y and my <= sb_rect.thumb_y + sb_rect.thumb_h then
                drag_grab_offset = my - sb_rect.thumb_y
                drag_ratio = max_scroll > 0 and (scroll_offset / max_scroll) or 0
                draw_menu()
            else
                drag_grab_offset = sb_rect.thumb_h / 2
                apply_sb_drag(my)
            end
            return
        end
        for _, z in ipairs(row_zones) do
            if mx >= z.x1 and mx <= z.x2 and my >= z.y1 and my <= z.y2 then
                selected = z.idx
                confirm_selection()
                return
            end
        end
    end

    local binds = {
        { opts.up_binding, 'move_up', function(k) if k == 'WHEEL_UP' then scroll_wheel(-1) else move(-1) end end, { repeatable = true } },
        { opts.down_binding, 'move_down', function(k) if k == 'WHEEL_DOWN' then scroll_wheel(1) else move(1) end end, { repeatable = true } },
        { opts.close_menu_binding, 'close', menu_close },
        { 'MOUSE_MOVE', 'qm_mouse_move', on_mouse_move },
        { 'ENTER', 'select_enter', confirm_selection },
        { 'MBTN_LEFT', 'select_click', on_mouse_btn, { complex = true } },
    }

    destructor = function()
        dragging_sb, drag_ratio = false, nil
        for _, b in ipairs(binds) do for_each_key(b[1], b[2], function(_, n) mp.remove_key_binding(n) end) end
        mp.unobserve_property(update_dimensions)
        pcall(function()
            mp.set_property('window-dragging', prev_win_drag or 'yes')
            mp.set_property('input-builtin-dragging', prev_builtin_drag or 'yes')
        end)
        if ui then ui.set_cursor(false); ui.clear_glass_blur(BLUR_OWNER) end
    end

    reset_timer()
    for _, b in ipairs(binds) do
        for_each_key(b[1], b[2], function(k, n)
            local cb = b[3]
            if b[2] == 'move_up' or b[2] == 'move_down' then
                local fn = cb
                cb = function() fn(k) end
            end
            mp.add_forced_key_binding(k, n, cb, b[4])
        end)
    end
    osd.hidden = false
    draw_menu()
end

menu_open = function(kind)
    if not current_url then return end
    local data = url_data[current_url]
    if not data then
        if opts.fetch_formats then
            osd_message('fetching available ' .. kind .. ' formats...', 60)
            open_kind, is_fetching_msg = kind, true
            return
        end
        data = { video_formats = opts.predefined_data.video_formats, audio_formats = opts.predefined_data.audio_formats }
        url_data[current_url] = data
    end
    local is_video = kind == 'video'
    local fmts = is_video and data.video_formats or data.audio_formats
    local active_id = is_video and data.video_active_id or data.audio_active_id
    if fmts[1] and fmts[1].label == nil then
        local cols = is_video and opts.columns_video or opts.columns_audio
        local labels = format_table(fmts, cols.all, cols.align_left)
        for i, f in ipairs(fmts) do f.label = labels[i] end
    end
    text_menu_open(fmts, active_id, kind)
    open_kind, is_fetching_msg = kind, false
end

menu_close = function()
    if destructor then destructor(); destructor = nil end
    if not osd.hidden then hide_osd() end
    open_kind, is_fetching_msg = nil, false
end

local function toggle_menu(kind)
    if open_kind == kind then return menu_close() end
    if current_url then menu_open(kind) end
end

mp.add_key_binding(nil, 'video_formats_toggle', function() toggle_menu('video') end)
mp.add_key_binding(nil, 'audio_formats_toggle', function() toggle_menu('audio') end)
mp.add_key_binding(nil, 'reload', reload_resume)

mp.register_event('start-file', function()
    local new_url = get_url()
    local changed = current_url ~= new_url
    current_url = new_url
    publish_quality_state()
    if not new_url then return menu_close() end
    if (opts.start_with_menu and changed) or open_kind then
        menu_open(open_kind or 'video')
    end
end)

mp.add_hook('on_load', 9, function()
    local path = mp.get_property('path') or ''
    local d = url_data[path] or url_data[path:gsub('^ytdl://', '')]
    if not (d and d.video_active_id and d.audio_active_id) then return end
    local fmt = format_string(d.video_active_id, d.audio_active_id)
    msg.verbose('setting ytdl-format: ' .. fmt)
    mp.set_property('file-local-options/ytdl-format', fmt)
end)

mp.register_script_message('video-format-set', function(url, id)
    menu_close()
    local d = url_data[url]
    if d then set_format(url, id, sanitize_id(d.audio_active_id, d.audio_formats)) end
end)
mp.register_script_message('audio-format-set', function(url, id)
    menu_close()
    local d = url_data[url]
    if d then set_format(url, sanitize_id(d.video_active_id, d.video_formats), id) end
end)

mp.observe_property('user-data/mpv/ytdl/json-subprocess-result', 'native', function(_, res)
    if not res then return end
    if not current_url then osd_message('current_url is nil', 2); msg.error('current_url is nil'); return end
    if res.status ~= 0 or not res.stdout or res.stdout == '' then
        osd_message('fetching formats failed...', 2)
        return
    end
    local json_tbl, err = utils.parse_json(res.stdout)
    if not json_tbl then
        osd_message('fetching formats failed...', 2)
        msg.error('failed to parse JSON data: ' .. (err or 'unexpected error'))
        return
    end
    if not json_tbl.formats then return end
    local prev = url_data[current_url]
    local data = process_json(json_tbl)
    if prev and prev.video_active_id and prev.audio_active_id then
        data.video_active_id = sanitize_id(prev.video_active_id, data.video_formats)
        data.audio_active_id = sanitize_id(prev.audio_active_id, data.audio_formats)
    end
    url_data[current_url] = data
    publish_quality_state()
    if open_kind and is_fetching_msg then menu_open(open_kind) end
end)

mp.register_event('end-file', function()
    menu_close()
    mp.set_property_native('user-data/quality-menu/state', nil)
end)
mp.register_event('shutdown', menu_close)
mp.register_script_message('sync-browser-cookies', function() url_data = {} end)
