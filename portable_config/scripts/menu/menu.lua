-- Windows mpv cascading context menu, dynamic menu engine & native dialogs
local mp = require('mp')
local msg = require('mp.msg')
local opts = require('mp.options')
local utils = require('mp.utils')
local assdraw = require('mp.assdraw')

local BACKEND_NAME = 'menu'
local MENU_PROP = 'user-data/menu/items'
local UTF8_CHAR = '[%z\1-\127\194-\244][\128-\191]*'

--------------------------------------------------------------------------------
-- Options (menu_style.conf, dyn_menu.conf, dialog_config.conf)
--------------------------------------------------------------------------------
local o_defaults = {
    font = '', font_name = '', font_size = 29, bold = false, italic = false,
    background = '#2C2C2E', border = '#5A5A5F', text = '#F2F2F7', disabled_text = '#8E8E93',
    hover = '#505050', hover_bg = '#505050', hover_text = '#FFFFFF',
    hover_corner_radius = 0, hover_margin_x = 2, hover_margin_y = 0,
    hover_border_width = 0, hover_border = '#00000000',
    shortcut = '#D1D1D6', hover_shortcut = '#FFFFFF', separator = '#636366',
    submenu_arrow = '#E5E5EA', arrow = '#E5E5EA', arrow_alpha = 0,
    hover_arrow = '#FFFFFF', hover_arrow_alpha = 0, check = '#F2F2F7',
    shadow = '#000000', bg_alpha = 0, shadow_alpha = 90, shadow_blur = 7,
    radius = 13, border_width = 2,
    menu_item_height = 47, menu_item_height_fullscreen = 50, menu_font_scale = 1,
    separator_height = 13, padding_x = 12, padding_y = 13,
    shortcut_gap = 7, shortcut_right_gap = 4, playlist_shortcut_right_gap = 4,
    arrow_width = 32, arrow_font_size = 43, arrow_char = '›',
    submenu_gap = 7, screen_margin = 11, min_width = 350, max_width = 1080,
    max_visible_rows = 0, scroll_threshold = 0.80,
    scrollbar_width = 9, scrollbar_gap = 0, scrollbar_min_thumb = 36, scrollbar_right_gap = 2,
    scrollbar_track = '#48484A', scrollbar_thumb = '#8E8E93',
    scrollbar_track_alpha = 70, scrollbar_thumb_alpha = 145, scroll_step = 2,
    click_to_show_submenus = false, hide_root_separators = true,
    child_indent_chars = 1, root_indent_chars = 1, playlist_header_indent_chars = 2,
    modal_mask = false, modal_mask_alpha = 255, modal_z = 1000000, macos_font_scale = 1.4,
}
local o = {}

local dyn_o = {
    uosc_syntax = false,
    escape_title = true,
    max_title_length = 80,
    max_playlist_items = 0,
}
opts.read_options(dyn_o, 'dyn_menu')

local dlg_o = {
    video_exts = '*.mp4;*.m4v;*.mkv;*.h264;*.h265;*.m2ts;*.mpeg;*.wmv;*.webm;*.avi;*.flv;*.mov;*.rm;*.rmvb;*.3gp',
    audio_exts = '*.mp3;*.m4a;*.aac;*.flac;*.ac3;*.ogg;*.wav;*.dts;*.tta;*.amr;*.ape;*.wv;*.mka;*.weba;*.wma;*.f4a',
    image_exts = '*.jpg;*.jpeg;*.bmp;*.png;*.apng;*.gif;*.tiff;*.webp',
    subtitle_exts = '*.srt;*.ass;*.idx;*.sub;*.sup;*.txt;*.ssa;*.smi;*.mks',
    playlist_exts = '*.m3u;*.m3u8;*.pls;*.cue',
}
opts.read_options(dlg_o, 'dialog_config')

local function load_style_options()
    for k in pairs(o) do o[k] = nil end
    for k, v in pairs(o_defaults) do o[k] = v end
    opts.read_options(o, 'menu_style')

    if o.font_name ~= '' then o.font = o.font_name end
    if o.font == '' then o.font = 'Microsoft YaHei UI' end
    if o.hover_bg ~= '' then o.hover = o.hover_bg end
    if o.hover_text == '' then o.hover_text = o.text end
    if o.arrow ~= '' then o.submenu_arrow = o.arrow end
    if o.hover_arrow == '' then o.hover_arrow = o.submenu_arrow end
    if o.hover_shortcut == '' then o.hover_shortcut = o.shortcut end
end

load_style_options()

--------------------------------------------------------------------------------
-- Dynamic Menu Engine (input.conf parsing, #@state expressions, dynamic lists)
--------------------------------------------------------------------------------
local dyn_items = {}
local dyn_items_dirty = false
local dyn_menus = {}
local keyword_to_menu = {}

local watched_props, cached_props, props_to_menus = {}, {}, {}
local have_dirty_menus = false
local current_eval_menu = nil

local property_set = {}
for _, prop in pairs(mp.get_property_native('property-list') or {}) do
    property_set[prop] = true
end

local function on_prop_change(name, val)
    cached_props[name] = val
    local deps = props_to_menus[name]
    if deps then
        for m in pairs(deps) do
            m.dirty = true
            have_dirty_menus = true
        end
    end
end

function get(name, default)
    if not watched_props[name] then
        watched_props[name] = true
        local res, err = mp.get_property_native(name)
        if err == 'property not found' and property_set[name:match('^([^/]+)')] == nil then
            msg.error("Property '" .. name .. "' was not found.")
            return default
        end
        cached_props[name] = res
        mp.observe_property(name, 'native', on_prop_change)
    end
    if current_eval_menu then
        local map = props_to_menus[name]
        if not map then map = {}; props_to_menus[name] = map end
        map[current_eval_menu] = true
    end
    local val = cached_props[name]
    return val == nil and default or val
end

local function magic_get(name)
    if name:match('^ud_') then
        local rest = name:sub(4)
        local us = rest:find('_')
        local path = us and ('user-data/' .. rest:sub(1, us - 1) .. '-' .. rest:sub(us + 1):gsub('_', '-'))
            or ('user-data/' .. rest)
        return get(path, nil)
    end
    return get((name:gsub('_', '-')), nil)
end

local expr_env = setmetatable({}, {
    __index = function(_, key)
        local v = _G[key]
        if v ~= nil then return v end
        return magic_get(key)
    end,
})

p = setmetatable({}, { __index = function(_, key) return magic_get(key) end })

local function compile_expr(name, s)
    local code, chunkname = 'return ' .. s, 'expr ' .. name
    local chunk, err
    if setfenv then
        chunk, err = loadstring(code, chunkname)
        if chunk then setfenv(chunk, expr_env) end
    else
        chunk, err = load(code, chunkname, 't', expr_env)
    end
    if not chunk then
        msg.error("expr '" .. name .. "' : " .. tostring(err))
        return function() return false end
    end
    return chunk
end

local CODEC_MAP = {
    { 'mpeg2', 'mpeg2' }, { 'dvvideo', 'dv' }, { 'pcm', 'pcm' }, { 'pgs', 'pgs' },
    { 'subrip', 'srt' }, { 'vtt', 'vtt' }, { 'dvd_sub', 'vob' }, { 'dvb_sub', 'dvb' },
    { 'dvb_tele', 'teletext' }, { 'arib', 'arib' },
}

local function escape_codec(str)
    if not str or str == '' then return '' end
    for _, pair in ipairs(CODEC_MAP) do
        if str:find(pair[1]) then return pair[2] end
    end
    return str
end

local function abbr_title(str)
    if not str or str == '' then return '' end
    if dyn_o.max_title_length > 0 and #str > dyn_o.max_title_length then
        local out, idx = {}, 0
        for ch in str:gmatch(UTF8_CHAR) do
            idx = idx + 1
            if idx > dyn_o.max_title_length then return table.concat(out) .. '...' end
            out[idx] = ch
        end
    end
    return str
end

local function build_track_title(track, prefix, filename)
    local ttype = track.type
    local title = track.title or ''
    local lang = track.lang or ''
    local codec = escape_codec(track.codec)

    if track.external and title ~= '' then
        if filename ~= '' then title = title:gsub(filename .. '%.?', '') end
        if title:lower() == codec:lower() then title = '' end
    end
    if title == '' then
        title = string.format('%s %d', ttype:sub(1, 1):upper() .. ttype:sub(2), track.id)
    else
        title = abbr_title(title)
    end

    local hints = {}
    if codec ~= '' then hints[#hints + 1] = codec end
    if track['demux-h'] then
        hints[#hints + 1] = track['demux-w'] and (track['demux-w'] .. 'x' .. track['demux-h']) or (track['demux-h'] .. 'p')
    end
    if track['demux-fps'] then hints[#hints + 1] = string.format('%.5g fps', track['demux-fps']) end
    if track['audio-channels'] then hints[#hints + 1] = track['audio-channels'] .. ' ch' end
    if track['demux-samplerate'] then hints[#hints + 1] = string.format('%.5g kHz', track['demux-samplerate'] / 1000) end
    if track['demux-bitrate'] then hints[#hints + 1] = string.format('%.5g kbps', track['demux-bitrate'] / 1000) end
    if #hints > 0 then title = string.format('%s [%s]', title, table.concat(hints, ', ')) end

    if track.forced then title = title .. ' (forced)' end
    if track.external then title = title .. ' (external)' end
    if track.default then title = title .. ' (*)' end
    if lang ~= '' then title = string.format('%s\t%s', title, lang:upper()) end
    if prefix then title = string.format('%s: %s', ttype:sub(1, 1):upper(), title) end
    return title
end

local function is_danmaku_track(tr)
    if not tr or tr.type ~= 'sub' then return false end
    local dm_id = get('user-data/danmaku/track-id', '')
    if dm_id ~= '' and tostring(tr.id) == tostring(dm_id) then return true end
    local ext = (tr['external-filename'] or ''):lower()
    if ext:match('_danmaku_active%.ass$') then return true end
    if (tr.lang or ''):lower() == 'danmaku' then return true end
    return false
end

local function build_track_items(list, ttype, prop, prefix)
    local out = {}
    local fname = get('filename/no-ext', ''):gsub('[%(%)%.%%%+%-%*%?%[%]%^%$]', '%%%0')
    local pos = tonumber(get(prop)) or -1
    for _, tr in ipairs(list) do
        if tr.type == ttype and not (ttype == 'sub' and is_danmaku_track(tr)) then
            local st = {}
            if tr.selected then
                st[#st + 1] = 'checked'
                if tr.id ~= pos then st[#st + 1] = 'disabled' end
            end
            out[#out + 1] = {
                title = build_track_title(tr, prefix, fname),
                cmd = string.format('set %s %d', prop, tr.id),
                state = st,
            }
        end
    end
    if #out > 0 then
        local label = pos > 0 and 'Off' or 'Auto'
        if prefix then label = string.format('%s: %s', ttype:sub(1, 1):upper(), label) end
        out[#out + 1] = { title = label, cmd = string.format('set %s %s', prop, pos > 0 and 'no' or 'auto') }
    end
    return out
end

local function to_submenu(item)
    item.type = 'submenu'
    item.submenu = {}
    item.cmd = nil
    dyn_items_dirty = true
    return item.submenu
end

local function update_tracks_menu(m)
    local sub = to_submenu(m.item)
    local list = get('track-list', {})
    if #list == 0 then return end
    local groups = {
        build_track_items(list, 'video', 'vid', true),
        build_track_items(list, 'audio', 'aid', true),
        build_track_items(list, 'sub', 'sid', true),
    }
    for _, grp in ipairs(groups) do
        if #sub > 0 and #grp > 0 then sub[#sub + 1] = { type = 'separator' } end
        for _, it in ipairs(grp) do sub[#sub + 1] = it end
    end
end

local function update_track_menu(m, ttype, prop)
    local sub = to_submenu(m.item)
    local list = get('track-list', {})
    if #list == 0 then return end
    for _, it in ipairs(build_track_items(list, ttype, prop, false)) do sub[#sub + 1] = it end
end

local function update_chapters_menu(m)
    local sub = to_submenu(m.item)
    local list = get('chapter-list', {})
    if #list == 0 then return end
    local pos = get('chapter', -1)
    for id, ch in ipairs(list) do
        local title = abbr_title(ch.title)
        if title == '' then title = 'Chapter ' .. id end
        local t = string.format('%02d:%02d:%02d', ch.time / 3600, ch.time / 60 % 60, ch.time % 60)
        sub[#sub + 1] = {
            title = string.format('%s\t[%s]', title, t),
            cmd = string.format('seek %f absolute', ch.time),
            state = id == pos + 1 and { 'checked' } or {},
        }
    end
end

local function update_editions_menu(m)
    local sub = to_submenu(m.item)
    local list = get('edition-list', {})
    if #list == 0 then return end
    local cur = get('current-edition', -1)
    for id, ed in ipairs(list) do
        local title = abbr_title(ed.title)
        if title == '' then title = 'Edition ' .. id end
        if ed.default then title = title .. ' [default]' end
        sub[#sub + 1] = {
            title = title,
            cmd = string.format('set edition %d', id - 1),
            state = id == cur + 1 and { 'checked' } or {},
        }
    end
end

local function update_audio_devices_menu(m)
    local sub = to_submenu(m.item)
    local list = get('audio-device-list', {})
    if #list == 0 then return end
    local cur = get('audio-device', '')
    for _, dev in ipairs(list) do
        sub[#sub + 1] = {
            title = dev.description or dev.name,
            cmd = string.format('set audio-device %s', dev.name),
            state = dev.name == cur and { 'checked' } or {},
        }
    end
end

local function update_playlist_menu(m)
    local sub = to_submenu(m.item)
    m.item._playlist_header = nil
    m.item._playlist_current_menu_index = nil
    m.item._playlist_total = 0
    m.item._playlist_current_index = 0

    local playlist = get('playlist', {})
    local total = #playlist
    if total == 0 then return end

    local pos = get('playlist-playing-pos', -1)
    if type(pos) ~= 'number' or pos < 0 then pos = get('playlist-pos', -1) end
    if type(pos) ~= 'number' then pos = -1 end
    local cur = (pos >= 0 and pos < total) and (pos + 1) or 0

    m.item._playlist_header = total > 1 and string.format('%d/%d', cur, total) or nil
    m.item._playlist_current_index = cur
    m.item._playlist_total = total

    local from, to = 1, total
    if dyn_o.max_playlist_items > 0 then
        local mid = math.floor(dyn_o.max_playlist_items / 2)
        local center = cur > 0 and cur or 1
        from = center - mid
        to = center + (dyn_o.max_playlist_items - mid - 1)
        if from < 1 then from, to = 1, dyn_o.max_playlist_items end
        if to > total then to = total; from = math.max(1, total - dyn_o.max_playlist_items + 1) end
    end

    if from > 1 then
        sub[#sub + 1] = { title = string.format('...\t[%d]', from - 1), cmd = 'ignore' }
    end
    for id = from, to do
        local item = playlist[id]
        if item then
            local title, ext = item.title or '', ''
            if item.filename and item.filename ~= '' then
                local _, fname = utils.split_path(item.filename)
                local n, e = fname:match('^(.+)%.([%w-_]+)$')
                if title == '' then title = n or fname end
                if e then ext = e end
            end
            title = title ~= '' and abbr_title(title) or ('Item ' .. (id - 1))
            if ext ~= '' then title = title .. '\t' .. ext:upper() end

            local idx = #sub + 1
            sub[idx] = {
                title = title,
                cmd = string.format('playlist-play-index %d', id - 1),
                state = (item.playing or item.current) and { 'checked' } or {},
            }
            if id == cur then m.item._playlist_current_menu_index = idx end
        end
    end
    if to < total then
        sub[#sub + 1] = { title = string.format('...\t[%d]', total - to), cmd = 'ignore' }
    end
end

local function update_profiles_menu(m)
    local sub = to_submenu(m.item)
    for _, prof in ipairs(get('profile-list', {})) do
        if prof.name ~= 'default' and not prof.name:find('gui')
            and prof.name ~= 'encoding' and prof.name ~= 'libmpv'
        then
            sub[#sub + 1] = {
                title = prof.name,
                cmd = string.format('show-text %s; apply-profile %s', prof.name, prof.name),
            }
        end
    end
end

local function update_menu_state(m)
    if not m.state then return end
    local ok, res = pcall(m.state)
    if not ok then msg.verbose('state expr error: ' .. tostring(res)); return end
    local st = {}
    if type(res) == 'string' then
        for s in res:gmatch('[^,%s]+') do st[#st + 1] = s end
    end
    m.item.state = st
    dyn_items_dirty = true
end

local dyn_updaters = {
    ['tracks'] = update_tracks_menu,
    ['tracks/video'] = function(m) update_track_menu(m, 'video', 'vid') end,
    ['tracks/audio'] = function(m) update_track_menu(m, 'audio', 'aid') end,
    ['tracks/sub'] = function(m) update_track_menu(m, 'sub', 'sid') end,
    ['tracks/sub-secondary'] = function(m) update_track_menu(m, 'sub', 'secondary-sid') end,
    ['chapters'] = update_chapters_menu,
    ['editions'] = update_editions_menu,
    ['audio-devices'] = update_audio_devices_menu,
    ['playlist'] = update_playlist_menu,
    ['profiles'] = update_profiles_menu,
}

local function update_dyn_menu(m)
    if not m.updater then return end
    current_eval_menu = m
    m.updater(m)
    current_eval_menu = nil
end

local function scan_dyn_menus(list)
    if not list then return end
    for _, item in ipairs(list) do
        if item.type == 'submenu' then
            scan_dyn_menus(item.submenu)
        elseif item.type ~= 'separator' and item.cmd then
            local kw = item.cmd:match('%s*#@(.-)%s*$') or ''
            if kw ~= '' then
                local m = { item = item, dirty = false }
                dyn_menus[#dyn_menus + 1] = m
                keyword_to_menu[kw] = m
                local expr = kw:match('^state=(.-)%s*$')
                if expr then
                    m.updater = update_menu_state
                    m.state = compile_expr(string.format('[%s]:%s', item.title, kw), expr)
                else
                    m.updater = dyn_updaters[kw:match('^([%S]+)')]
                end
                if m.updater then update_dyn_menu(m) end
            end
        end
    end
end

local function refresh_dynamic_menus()
    for _, m in ipairs(dyn_menus) do
        if m.updater then
            update_dyn_menu(m)
            m.dirty = false
        end
    end
    dyn_items_dirty = false
    mp.set_property_native(MENU_PROP, dyn_items)
end

local function parse_input_conf(conf)
    local root, by_id = {}, {}
    local function add(target, ttype, title, cmd, sub)
        target[#target + 1] = {
            type = ttype,
            title = (title and dyn_o.escape_title) and title:gsub('&', '&&') or title,
            cmd = cmd,
            submenu = sub,
        }
    end
    for line in conf:gmatch('[^\r\n]+') do
        if not line:match('^%s*#') then
            local key, cmd = line:match('%s*([%S]+)%s+(.-)%s*$')
            local raw = cmd and cmd:match('#menu:%s*(.*)%s*')
            if raw then raw = raw:match('(.-)%s*#.*$') or raw end
            if raw and raw ~= '' then
                local parts, pos = {}, 1
                while true do
                    local s, e, m = raw:find('(.-)%s*>%s*', pos)
                    if not s then break end
                    parts[#parts + 1] = m
                    pos = e + 1
                end
                if pos <= #raw then parts[#parts + 1] = raw:sub(pos) end

                local sub_id, target = '', root
                for i, name in ipairs(parts) do
                    if i < #parts then
                        sub_id = sub_id .. name
                        if not by_id[sub_id] then
                            local sub = {}
                            by_id[sub_id] = sub
                            add(target, 'submenu', name, nil, sub)
                        end
                        target = by_id[sub_id]
                    elseif name == '-' then
                        add(target, 'separator')
                    else
                        local title = (key ~= '' and key ~= '_') and (name .. '\t' .. key) or name
                        add(target, nil, title, cmd)
                    end
                end
            end
        end
    end
    return root
end

local function load_input_conf_menu()
    local prop = mp.get_property_native('input-conf') or ''
    local conf
    if prop:sub(1, 9) == 'memory://' then
        conf = prop:sub(10)
    else
        local path = mp.command_native({ 'expand-path', prop == '' and '~~/input.conf' or prop })
        local f = path and io.open(path, 'rb')
        if not f then msg.error('failed to open input.conf: ' .. tostring(path)); return end
        conf = f:read('*all')
        f:close()
    end
    dyn_items = parse_input_conf(conf)
    dyn_items_dirty = true
    scan_dyn_menus(dyn_items)
    mp.set_property_native(MENU_PROP, dyn_items)
    mp.commandv('script-message', 'menu-ready', mp.get_script_name())
end

--------------------------------------------------------------------------------
-- Menu Renderer & Interaction
--------------------------------------------------------------------------------
local BASE_ROW_HEIGHT = 32
local WINDOW_ITEM_HEIGHT_1080 = 32
local FULLSCREEN_ITEM_HEIGHT_1080 = 38
local AUTO_SCALE_MIN, AUTO_SCALE_MAX = 0.4, 2.8
local REF_W, REF_H = 1280, 720

local overlay = mp.create_osd_overlay('ass-events')
overlay.res_x, overlay.res_y = REF_W, REF_H
pcall(function() overlay.z = tonumber(o.modal_z) or 1000000 end)

local visible = false
local items = {}
local items_dirty = true
local open_path, rects, scroll_offsets, key_bindings = {}, {}, {}, {}
local hover_level, hover_index = nil, nil
local selected_level, selected_index = 1, nil
local anchor_x, anchor_y = nil, nil
local last_osd_w, last_osd_h = 0, 0
local show_timer = nil

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function ass_color(c)
    c = tostring(c or '#FFFFFF'):gsub('#', '')
    if #c == 3 then c = c:sub(1,1):rep(2) .. c:sub(2,2):rep(2) .. c:sub(3,3):rep(2) end
    if #c ~= 6 then c = 'FFFFFF' end
    return string.format('&H%02X%02X%02X&', tonumber(c:sub(5,6),16) or 255, tonumber(c:sub(3,4),16) or 255, tonumber(c:sub(1,2),16) or 255)
end

local function ass_text(s)
    return tostring(s or ''):gsub('\\', '\\\\'):gsub('{', '\\{'):gsub('}', '\\}'):gsub('[\r\n]', ' '):gsub('^%s+', ''):gsub('%s+$', '')
end

local function numeric_or_nil(v)
    if v == nil or v == 'auto' or v == '' then return nil end
    local n = tonumber(v)
    return (n and n > 0) and n or nil
end

local function resolve_item_height(ow, oh)
    local h = tonumber(oh) or 1080
    if h <= 0 then h = 1080 end
    local f = clamp(h / 1080, AUTO_SCALE_MIN, AUTO_SCALE_MAX)
    if mp.get_property_native('fullscreen') then
        local explicit = numeric_or_nil(o.menu_item_height_fullscreen)
        if explicit then return explicit * f end
        return FULLSCREEN_ITEM_HEIGHT_1080 * f
    else
        local explicit = numeric_or_nil(o.menu_item_height)
        if explicit then return explicit * f end
        return WINDOW_ITEM_HEIGHT_1080 * f
    end
end

local function ui_scale(ow, oh)
    if not ow or not oh or ow <= 0 or oh <= 0 then return 1 end
    return resolve_item_height(ow, oh) / BASE_ROW_HEIGHT
end

local function font_scale_factor()
    local m = tonumber(o.menu_font_scale)
    return (m and m > 0) and m or 1
end

local function text_width(s, scale)
    local fs = o.font_size * (scale or 1) * font_scale_factor()
    local w = 0
    for ch in tostring(s or ''):gmatch(UTF8_CHAR) do
        if ch:match('%s') then w = w + 0.32
        elseif ch:match('[%w]') then w = w + 0.56
        elseif ch:byte(1) < 128 then w = w + 0.50
        else w = w + 1.0 end
    end
    return w * fs
end

local function truncate_text(text, maxw, scale)
    text = tostring(text or '')
    if maxw <= 0 then return '' end
    if text_width(text, scale) <= maxw then return text end
    local ellipsis = '…'
    if text_width(ellipsis, scale) >= maxw then return ellipsis end
    local out = ''
    for ch in text:gmatch(UTF8_CHAR) do
        if text_width(out .. ch .. ellipsis, scale) > maxw then break end
        out = out .. ch
    end
    return out .. ellipsis
end

local function round_rect(x, y, w, h, r)
    r = math.min(r, w / 2, h / 2)
    local k = 0.55228475 * r
    return string.format(
        'm %.2f %.2f l %.2f %.2f b %.2f %.2f %.2f %.2f %.2f %.2f l %.2f %.2f b %.2f %.2f %.2f %.2f %.2f %.2f l %.2f %.2f b %.2f %.2f %.2f %.2f %.2f %.2f l %.2f %.2f b %.2f %.2f %.2f %.2f %.2f %.2f c',
        x+r, y, x+w-r, y,
        x+w-r+k, y, x+w, y+r-k, x+w, y+r, x+w, y+h-r,
        x+w, y+h-r+k, x+w-r+k, y+h, x+w-r, y+h, x+r, y+h,
        x+r-k, y+h, x, y+h-r+k, x, y+h-r, x, y+r,
        x, y+r-k, x+r-k, y, x+r, y)
end

local function draw_path(path, color, alpha, bord, blur, border_color)
    local a = clamp(alpha or 0, 0, 255)
    return string.format('{\\an7\\pos(0,0)\\p1\\1c%s\\3c%s\\1a&H%02X&\\3a&H%02X&\\bord%.1f\\blur%.1f\\shad0}%s{\\p0}',
        ass_color(color), ass_color(border_color or color), a, a, bord or 0, blur or 0, path)
end

local function draw_line(x1, y1, x2, y2, color, alpha, width)
    return draw_path(string.format('m %.2f %.2f l %.2f %.2f', x1, y1, x2, y2), color, alpha, width or 1, 0)
end

local function text_tag(x, y, text, color, size, align, alpha)
    return string.format('{\\an%s\\pos(%.2f,%.2f)\\fn%s\\fs%.1f\\b%s\\i%s\\bord0\\shad0\\1c%s\\1a&H%02X&}%s',
        align or '5', x, y, o.font, size * font_scale_factor(), o.bold and '1' or '0', o.italic and '1' or '0',
        ass_color(color), clamp(alpha or 0, 0, 255), ass_text(text))
end

local function get_osd()
    local d = mp.get_property_native('osd-dimensions')
    if type(d) == 'table' and tonumber(d.w) and tonumber(d.h) and d.w > 0 and d.h > 0 then
        return tonumber(d.w), tonumber(d.h)
    end
    return nil, nil
end

local function get_mouse()
    local p = mp.get_property_native('mouse-pos')
    local mx = (type(p) == 'table' and tonumber(p.x)) or mp.get_property_number('mouse-pos-x', 0)
    local my = (type(p) == 'table' and tonumber(p.y)) or mp.get_property_number('mouse-pos-y', 0)
    return mx, my
end

local function is_hidden(item) return type(item) == 'table' and item.hidden == true end

local function split_title(title)
    local a, b = tostring(title or ''):match('^(.-)\t(.*)$')
    return a or tostring(title or ''), b or ''
end

local function state_has(item, val)
    if is_hidden(item) then return false end
    for _, s in ipairs(item.state or {}) do if s == val then return true end end
    return false
end

local function normalize_menu(list)
    if type(list) ~= 'table' then return 0 end
    for _, it in ipairs(list) do
        it.hidden = false
        if it.type == 'submenu' then
            if normalize_menu(it.submenu or {}) == 0 then it.hidden = true end
        elseif it.type ~= 'separator' then
            local title = split_title(it.title)
            if title:gsub('^%s+', ''):gsub('%s+$', '') == '' then it.hidden = true end
        end
    end
    local pending_sep, has_prev, count = nil, false, 0
    for _, it in ipairs(list) do
        if it.type == 'separator' then
            it.hidden = true
            pending_sep = it
        elseif not it.hidden then
            if pending_sep and has_prev then pending_sep.hidden = false end
            pending_sep, has_prev = nil, true
            count = count + 1
        end
    end
    return count
end

local function menu_at(level)
    local cur = items
    for i = 1, level - 1 do
        local it = cur[open_path[i]]
        if not it or it.type ~= 'submenu' then return {} end
        cur = it.submenu or {}
    end
    return cur
end

local function is_selectable(it)
    return it and not is_hidden(it) and it.type ~= 'separator' and it.type ~= 'header' and not state_has(it, 'disabled')
end

local function first_selectable(list)
    for i, it in ipairs(list or {}) do if is_selectable(it) then return i end end
    return nil
end

local function next_selectable(list, idx, dir)
    if not list or #list == 0 then return nil end
    local i = idx or (dir > 0 and 0 or #list + 1)
    for _ = 1, #list do
        i = ((i - 1 + dir) % #list) + 1
        if is_selectable(list[i]) then return i end
    end
    return nil
end

local function get_playlist_header(level)
    if not level or level <= 1 then return nil end
    local parent = menu_at(level - 1)[open_path[level - 1]]
    return (parent and type(parent._playlist_header) == 'string') and parent._playlist_header or nil
end

local function panel_max_height(oh, scale)
    local margin = o.screen_margin * scale
    return math.max(1, math.min(oh * tonumber(o.scroll_threshold or 0.80), math.max(1, oh - 2 * margin)))
end

local function build_layout(list, scale, level, playlist_header)
    local layout = {}
    local row_h = BASE_ROW_HEIGHT * scale
    local sep_h = o.separator_height * scale
    local pad_y = o.padding_y * scale
    local header_h = playlist_header and row_h or 0
    local total_h = pad_y + header_h

    for idx, it in ipairs(list or {}) do
        if not is_hidden(it) and not (it.type == 'separator' and level == 1 and o.hide_root_separators) then
            local h = it.type == 'separator' and sep_h or row_h
            layout[#layout + 1] = { index = idx, y = total_h, h = h }
            total_h = total_h + h
        end
    end
    return layout, total_h + pad_y, row_h, pad_y, header_h
end

local function measure(list, ow, oh, level, header_override)
    local scale = ui_scale(ow, oh)
    level = level or 1
    local px = o.padding_x * scale
    local indent = ((level > 1) and o.child_indent_chars or o.root_indent_chars) * o.font_size * scale
    local gap = o.shortcut_gap * scale
    local sr_gap = math.max(0, tonumber(o.shortcut_right_gap) or 0) * scale
    local arrow = o.arrow_width * scale
    local min_w, max_w = o.min_width * scale, o.max_width * scale
    local max_screen_w = math.max(min_w, ow - 2 * o.screen_margin * scale)
    local playlist_header = header_override ~= nil and header_override or get_playlist_header(level)

    local content_w = min_w
    for _, it in ipairs(list or {}) do
        if not is_hidden(it) and it.type ~= 'separator' then
            local title, shortcut = split_title(it.title)
            local w = text_width(title, scale) + px * 2 + indent
            if state_has(it, 'checked') then w = w + 20 * scale end
            if shortcut ~= '' then w = w + gap + text_width(shortcut, scale) + sr_gap end
            if it.type == 'submenu' then w = w + arrow end
            content_w = math.max(content_w, w)
        end
    end
    if playlist_header then content_w = math.max(content_w, text_width(playlist_header, scale) + px * 2) end

    local layout, desired_h, row_h, pad_y, header_h = build_layout(list, scale, level, playlist_header)
    local max_h = panel_max_height(oh, scale)
    local scrollable = desired_h > max_h + 0.01
    if scrollable then content_w = content_w + (o.scrollbar_width + o.scrollbar_gap) * scale end
    local w = clamp(content_w + scale, min_w, math.min(max_w, max_screen_w))
    local h = scrollable and max_h or desired_h
    local max_scroll = math.max(0, desired_h - h)
    local scroll_offset = scrollable and clamp(tonumber(scroll_offsets[level]) or 0, 0, max_scroll) or 0
    scroll_offsets[level] = scroll_offset

    return w, h, layout, scale, {
        scrollable = scrollable, scroll_offset = scroll_offset, max_scroll = max_scroll,
        row_h = row_h, pad_y = pad_y, header_h = header_h, desired_h = desired_h,
        playlist_header = playlist_header,
        scrollbar_width = o.scrollbar_width * scale,
        scrollbar_gap = o.scrollbar_gap * scale,
        scrollbar_right_gap = o.scrollbar_right_gap * scale,
    }
end

local function ensure_visible(level, index)
    local r = rects[level]
    if not r or not r.scrollable then return end
    for _, g in ipairs(r.layout or {}) do
        if g.index == index then
            local top = r.pad_y + r.header_h
            local bottom = r.h - r.pad_y
            local off = r.scroll_offset
            if g.y - off < top then off = g.y - top
            elseif g.y + g.h - off > bottom then off = g.y + g.h - bottom end
            r.scroll_offset = clamp(off, 0, r.max_scroll)
            scroll_offsets[level] = r.scroll_offset
            return
        end
    end
end

local function hit_test(x, y)
    for level = #rects, 1, -1 do
        local r = rects[level]
        if r and x >= r.x and x <= r.x + r.w and y >= r.y and y <= r.y + r.h then
            local ly = y - r.y
            if r.scrollable then
                local sb_left = r.x + r.w - r.padding_x - r.scrollbar_gap - r.scrollbar_width
                if x >= sb_left - r.scrollbar_gap then return level, nil end
            end
            for _, g in ipairs(r.layout) do
                local gy = g.y - r.scroll_offset
                if ly >= gy and ly < gy + g.h then
                    if r.items[g.index].type == 'separator' then return level, nil end
                    return level, g.index
                end
            end
            return level, nil
        end
    end
    return nil, nil
end

local function panel_level_at(x, y)
    for level = #rects, 1, -1 do
        local r = rects[level]
        if r and x >= r.x and x <= r.x + r.w and y >= r.y and y <= r.y + r.h then return level, r end
    end
    return nil, nil
end

local function scroll_panel(level, delta)
    local r = rects[level]
    if not r or not r.scrollable then return false end
    local step = (r.row_h or BASE_ROW_HEIGHT) * math.max(1, tonumber(o.scroll_step) or 1)
    local off = clamp(r.scroll_offset + delta * step, 0, r.max_scroll)
    if math.abs(off - r.scroll_offset) < 0.01 then return false end
    r.scroll_offset = off
    scroll_offsets[level] = off
    return true
end

local function draw_menu(list, x, y, level, ow, oh, w, h, layout, scale, meta)
    local margin = o.screen_margin * scale
    x = clamp(x, margin, ow - w - margin)
    y = clamp(y, margin, oh - h - margin)
    rects[level] = {
        x = x, y = y, w = w, h = h, items = list, layout = layout, scale = scale,
        scrollable = meta.scrollable, scroll_offset = meta.scroll_offset, max_scroll = meta.max_scroll,
        row_h = meta.row_h, pad_y = meta.pad_y, header_h = meta.header_h,
        scrollbar_width = meta.scrollbar_width, scrollbar_gap = meta.scrollbar_gap, padding_x = o.padding_x * scale,
    }

    local out = {}
    local radius = o.radius * scale
    local blur_on = mp.get_property_bool('user-data/modernz/glass_blur_active', false)
    local fill_alpha = blur_on and o.bg_alpha or math.min(o.bg_alpha, 45)
    out[#out + 1] = draw_path(round_rect(x + 1 * scale, y + 4 * scale, w, h, radius), o.shadow, o.shadow_alpha, 0, o.shadow_blur * scale)
    out[#out + 1] = draw_path(round_rect(x, y, w, h, radius), o.background, fill_alpha, 0, 0)
    -- ModernGlass crisp 1px white specular border + subtle top rim sheen
    local ew = math.max(1, scale)
    local ring_a = assdraw.ass_new()
    ring_a:draw_start()
    ring_a:round_rect_cw(x, y, x + w, y + h, radius)
    ring_a:round_rect_ccw(x + ew, y + ew, x + w - ew, y + h - ew, math.max(0, radius - ew))
    ring_a:draw_stop()
    out[#out + 1] = string.format('{\\an7\\pos(0,0)\\p1\\1c&HFFFFFF&\\1a&HE0&\\bord0\\shad0}%s{\\p0}', ring_a.text)
    local cut = math.min(radius, h / 2)
    out[#out + 1] = string.format('{\\an7\\pos(0,0)\\p1\\1c&HFFFFFF&\\1a&HB4&\\bord0\\shad0\\blur0.5\\clip(%.1f,%.1f,%.1f,%.1f)}%s{\\p0}',
        x - 2, y - 2, x + w + 2, y + cut * 0.5, ring_a.text)

    local content_top = y + meta.pad_y + meta.header_h
    local content_bottom = y + h - meta.pad_y
    local fs = o.font_size * scale
    local px = o.padding_x * scale
    local indent = ((level > 1) and o.child_indent_chars or o.root_indent_chars) * fs

    if meta.header_h > 0 and meta.playlist_header then
        local hx = x + px + o.playlist_header_indent_chars * fs
        out[#out + 1] = text_tag(hx, y + meta.pad_y + meta.header_h / 2, meta.playlist_header, o.text, fs, '4')
        local ly = y + meta.pad_y + meta.header_h - 0.5 * scale
        out[#out + 1] = draw_line(hx, ly, x + w - px, ly, o.separator, 110, math.max(1, scale))
    end

    local clip_tag = string.format('{\\clip(%.2f,%.2f,%.2f,%.2f)}', x, content_top, x + w, content_bottom)
    for _, g in ipairs(layout) do
        local ry = y + g.y - meta.scroll_offset
        if ry + g.h >= content_top and ry <= content_bottom then
            local idx = g.index
            local it = list[idx]
            if it.type == 'separator' then
                local sy = ry + g.h / 2
                local sep_left = x + px + (level > 1 and indent or 0)
                out[#out + 1] = clip_tag .. draw_line(sep_left, sy, x + w - px, sy, o.separator, 224, math.max(1, scale))
            else
                local ih = (open_path[level] == idx) or (hover_level == level and hover_index == idx)
                if ih then
                    local hmx = math.max(0, tonumber(o.hover_margin_x or 1) * scale)
                    local hmy = math.max(0, tonumber(o.hover_margin_y or 0) * scale)
                    local hr = tonumber(o.hover_corner_radius or o.radius or 0) * scale
                    local h_alpha = (o.hover:upper() == '#FFFFFF') and 218 or 0
                    out[#out + 1] = clip_tag .. draw_path(
                        round_rect(x + hmx, ry + hmy, math.max(0, w - 2 * hmx), math.max(0, g.h - 2 * hmy), hr),
                        o.hover, h_alpha, (tonumber(o.hover_border_width) or 0) * scale, 0, o.hover_border)
                end

                local title, shortcut = split_title(it.title)
                local disabled = state_has(it, 'disabled')
                local color = disabled and o.disabled_text or (ih and o.hover_text or o.text)
                local text_y = ry + g.h / 2
                local left_x = x + px + indent

                if state_has(it, 'checked') then
                    out[#out + 1] = clip_tag .. text_tag(left_x, text_y, '✓', disabled and o.disabled_text or (ih and o.hover_text or o.check), fs - scale, '4')
                    left_x = left_x + 20 * scale
                end

                local right_edge = x + w - px - (meta.scrollable and (meta.scrollbar_width + meta.scrollbar_gap) or 0)
                local sr_gap = math.max(0, tonumber(o.shortcut_right_gap or 0)) * scale
                if meta.playlist_header and shortcut ~= '' then
                    sr_gap = sr_gap + math.max(0, tonumber(o.playlist_shortcut_right_gap or 0)) * scale
                end

                local arrow_center, sc_right = nil, nil
                if it.type == 'submenu' then
                    arrow_center = right_edge - (o.arrow_width * scale) / 2
                    local arrow_left = right_edge - o.arrow_width * scale
                    if shortcut ~= '' then sc_right = arrow_left - sr_gap end
                    right_edge = arrow_left - o.shortcut_gap * scale
                elseif shortcut ~= '' then
                    sc_right = right_edge - sr_gap
                end

                if shortcut ~= '' and sc_right then
                    local disp_sc = truncate_text(shortcut, math.max(1, sc_right - left_x - o.shortcut_gap * scale), scale)
                    right_edge = sc_right - text_width(disp_sc, scale) - o.shortcut_gap * scale
                    out[#out + 1] = clip_tag .. text_tag(sc_right, text_y, disp_sc, disabled and o.disabled_text or (ih and o.hover_shortcut or o.shortcut), fs, '6')
                end

                out[#out + 1] = clip_tag .. text_tag(left_x, text_y, truncate_text(title, math.max(1, right_edge - left_x), scale), color, fs, '4')
                if it.type == 'submenu' then
                    out[#out + 1] = clip_tag .. text_tag(arrow_center, text_y, o.arrow_char, ih and o.hover_arrow or o.submenu_arrow, o.arrow_font_size * scale, '5', ih and o.hover_arrow_alpha or o.arrow_alpha)
                end
            end
        end
    end

    if meta.scrollable then
        local track_x = x + w - meta.scrollbar_width - meta.scrollbar_right_gap
        local track_h = math.max(1, content_bottom - content_top)
        local total_h = math.max(track_h, meta.desired_h - 2 * meta.pad_y - meta.header_h)
        local thumb_h = clamp(track_h * (track_h / total_h), o.scrollbar_min_thumb * scale, track_h)
        local ratio = meta.max_scroll > 0 and (meta.scroll_offset / meta.max_scroll) or 0
        local rr = math.max(1, meta.scrollbar_width / 2)
        out[#out + 1] = draw_path(round_rect(track_x, content_top, meta.scrollbar_width, track_h, rr), o.scrollbar_track, o.scrollbar_track_alpha)
        out[#out + 1] = draw_path(round_rect(track_x, content_top + (track_h - thumb_h) * ratio, meta.scrollbar_width, thumb_h, rr), o.scrollbar_thumb, o.scrollbar_thumb_alpha)
    end
    return table.concat(out, '\n')
end

local function submit_overlay(data, ow, oh)
    if overlay.data == data and overlay.res_x == ow and overlay.res_y == oh then return end
    overlay.res_x, overlay.res_y, overlay.data = ow, oh, data
    overlay:update()
end

local function clear_overlay()
    local ow, oh = get_osd()
    pcall(mp.commandv, 'script-message-to', 'modernz', 'glass-blur-clear', 'context-menu')
    submit_overlay('', ow or REF_W, oh or REF_H)
end

local function prepare_playlist_scroll(level, item, ow, oh)
    if not item or type(item._playlist_current_menu_index) ~= 'number' or level <= 1 or type(item.submenu) ~= 'table' then return end
    if not ow or not oh then ow, oh = get_osd() end
    if not ow or not oh then return end
    local _, _, layout, _, meta = measure(item.submenu, ow, oh, level, item._playlist_header or false)
    if not meta.scrollable then scroll_offsets[level] = 0; return end
    for _, g in ipairs(layout) do
        if g.index == item._playlist_current_menu_index then
            scroll_offsets[level] = clamp(g.y - (meta.pad_y + meta.header_h), 0, meta.max_scroll)
            return
        end
    end
end

local function prepare_all_playlist_scrolls(list, ow, oh, level)
    for _, it in ipairs(list or {}) do
        if type(it) == 'table' and not is_hidden(it) and it.type == 'submenu' then
            if type(it._playlist_total) == 'number' and it._playlist_total > 1 then
                prepare_playlist_scroll(level + 1, it, ow, oh)
            end
            prepare_all_playlist_scrolls(it.submenu, ow, oh, level + 1)
        end
    end
end

local function render()
    if not visible then clear_overlay(); return end
    local ow, oh = get_osd()
    if not ow or not oh then return end

    local mx, my = get_mouse()
    local hl, hi = hit_test(mx, my)
    if hl and hi then hover_level, hover_index = hl, hi
    elseif not hl then hover_level, hover_index = nil, nil end

    rects = {}
    if type(items) ~= 'table' or #items == 0 then clear_overlay(); return end
    if items_dirty then
        items_dirty = false
        if normalize_menu(items) == 0 then clear_overlay(); return end
    end

    local rw, rh, r_layout, r_scale, r_meta = measure(items, ow, oh, 1)
    local margin = o.screen_margin * r_scale
    local x = anchor_x or (mx + 2 * r_scale)
    local y = anchor_y or (my + 2 * r_scale)
    if x + rw > ow - margin then x = (anchor_x or mx) - rw - 2 * r_scale end
    if y + rh > oh - margin then y = (anchor_y or my) - rh - 2 * r_scale end

    local ass = { draw_menu(items, x, y, 1, ow, oh, rw, rh, r_layout, r_scale, r_meta) }
    for level = 2, #open_path + 1 do
        local parent = rects[level - 1]
        local pidx = open_path[level - 1]
        local pitem = menu_at(level - 1)[pidx]
        local child = pitem and pitem.submenu
        if parent and child then
            local cw, ch, c_layout, c_scale, c_meta = measure(child, ow, oh, level)
            local gap = o.submenu_gap * c_scale
            local cx = parent.x + parent.w + gap
            if cx + cw > ow - o.screen_margin * c_scale then cx = parent.x - cw - gap end
            local cy = parent.y + o.padding_y * c_scale
            for _, g in ipairs(parent.layout) do
                if g.index == pidx then cy = parent.y + g.y - parent.scroll_offset; break end
            end
            ass[#ass + 1] = draw_menu(child, cx, cy, level, ow, oh, cw, ch, c_layout, c_scale, c_meta)
        end
    end
    local blur_list = {}
    for _, r in ipairs(rects) do
        blur_list[#blur_list + 1] = { x = r.x, y = r.y, w = r.w, h = r.h, r = o.radius * r.scale, rx = ow, ry = oh }
    end
    local blur_json = utils.format_json(blur_list)
    if blur_json then pcall(mp.commandv, 'script-message-to', 'modernz', 'glass-blur-set', 'context-menu', blur_json) end
    submit_overlay(table.concat(ass, '\n'), ow, oh)
end

local saved_modernz_vis, saved_osd_level, osd_token = nil, nil, 0

local function set_osc_visibility(enable)
    if enable then
        if saved_osd_level ~= nil then
            local lvl = saved_osd_level
            saved_osd_level = nil
            osd_token = osd_token + 1
            local tok = osd_token
            mp.add_timeout(0.05, function()
                if tok == osd_token and mp.get_property_native('osd-level') == 0 then
                    mp.set_property_native('osd-level', lvl)
                end
            end)
        end
        return
    end
    osd_token = osd_token + 1
    pcall(mp.commandv, 'script-message-to', 'modernz', 'osc-hide')
    if saved_osd_level == nil then
        saved_osd_level = mp.get_property_native('osd-level')
        mp.set_property_native('osd-level', 0)
    end
end

local function remove_bindings()
    for name in pairs(key_bindings) do pcall(mp.remove_key_binding, name) end
    key_bindings = {}
end

local function hide()
    if show_timer then show_timer:kill(); show_timer = nil end
    if not visible then clear_overlay(); return end
    visible = false
    set_osc_visibility(true)
    open_path, scroll_offsets, rects = {}, {}, {}
    anchor_x, anchor_y, hover_level, hover_index = nil, nil, nil, nil
    selected_level, selected_index, last_osd_w, last_osd_h = 1, nil, 0, 0
    remove_bindings()
    clear_overlay()
end

local function actual_cmd(cmd)
    if type(cmd) ~= 'string' then return nil end
    local s = cmd:gsub('%s+#menu:.*$', ''):gsub('%s+#@.*$', ''):gsub('%s+#!.*$', '')
    return s:gsub('script%-message%-to%s+dialog(%s)', 'script-message-to ' .. BACKEND_NAME .. '%1')
end

local function open_submenu(level, idx, it)
    open_path[level] = idx
    for k = #open_path, level + 1, -1 do open_path[k] = nil end
    selected_level = level + 1
    selected_index = first_selectable(it.submenu)
    if it._playlist_current_menu_index then prepare_playlist_scroll(selected_level, it) end
    render()
end

local function activate_selected()
    local it = menu_at(selected_level)[selected_index]
    if not is_selectable(it) then return end
    if it.type == 'submenu' then open_submenu(selected_level, selected_index, it); return end
    local cmd = actual_cmd(it.cmd)
    hide()
    if not cmd or cmd == '' then return end
    local ok, err = pcall(mp.command, cmd)
    if not ok then
        msg.error('menu command failed: ' .. tostring(err))
        mp.osd_message('菜单命令执行失败: ' .. tostring(err), 2)
    end
end

local function setup_bindings()
    remove_bindings()
    local function bind(key, name, fn, opt)
        mp.add_forced_key_binding(key, name, fn, opt or { repeatable = false })
        key_bindings[name] = true
    end
    local function step(dir)
        selected_index = next_selectable(menu_at(selected_level), selected_index, dir)
        ensure_visible(selected_level, selected_index)
        render()
    end
    local function on_click()
        local mx, my = get_mouse()
        local l, i = hit_test(mx, my)
        local it = (l and i) and menu_at(l)[i] or nil
        if not is_selectable(it) then hide(); return end
        selected_level, selected_index = l, i
        activate_selected()
    end
    local function on_wheel(dir)
        local mx, my = get_mouse()
        local l, r = panel_level_at(mx, my)
        if l and r and r.scrollable then
            if scroll_panel(l, dir) then render() end
            return
        end
        step(dir)
    end

    bind('ESC', 'menu-esc', hide)
    bind('ENTER', 'menu-enter', activate_selected)
    bind('UP', 'menu-up', function() step(-1) end, { repeatable = true })
    bind('DOWN', 'menu-down', function() step(1) end, { repeatable = true })
    bind('RIGHT', 'menu-right', function()
        local it = menu_at(selected_level)[selected_index]
        if it and it.type == 'submenu' and not state_has(it, 'disabled') then open_submenu(selected_level, selected_index, it) end
    end)
    bind('LEFT', 'menu-left', function()
        if selected_level > 1 then
            selected_level = selected_level - 1
            selected_index = open_path[selected_level] or first_selectable(menu_at(selected_level))
            open_path[selected_level] = nil
            render()
        else
            hide()
        end
    end)
    bind('MBTN_LEFT', 'menu-left-click', on_click)
    bind('MBTN_LEFT_DBL', 'menu-left-dbl', on_click)
    bind('MBTN_RIGHT', 'menu-right-click', hide)
    bind('MBTN_RIGHT_DBL', 'menu-right-dbl', hide)
    bind('MBTN_MID', 'menu-mid-block', function() end)
    bind('MBTN_MID_DBL', 'menu-mid-dbl-block', function() end)
    bind('WHEEL_UP', 'menu-wheel-up', function() on_wheel(-1) end)
    bind('WHEEL_DOWN', 'menu-wheel-down', function() on_wheel(1) end)
end

local function refresh_snapshot()
    refresh_dynamic_menus()
    local data = mp.get_property_native(MENU_PROP)
    if type(data) == 'table' then
        items = data
        normalize_menu(items)
        items_dirty = false
    end
end

local function on_mouse_move()
    if not visible then return end
    local x, y = get_mouse()
    local l, i = hit_test(x, y)
    if not l or not i then return end
    local it = menu_at(l)[i]
    if not it or it.type == 'separator' or is_hidden(it) then return end

    local changed = (hover_level ~= l or hover_index ~= i)
    hover_level, hover_index = l, i
    selected_level, selected_index = l, i

    if open_path[l] ~= i then
        for k = #open_path, l + 1, -1 do open_path[k] = nil end
        open_path[l] = nil
    end

    if it.type == 'submenu' and not state_has(it, 'disabled') then
        if not o.click_to_show_submenus and changed then
            if it._playlist_total or it._playlist_current_menu_index then
                refresh_snapshot()
                it = menu_at(l)[i]
                if not it or it.type ~= 'submenu' then return end
            end
            open_submenu(l, i, it)
            return
        end
        open_path[l] = i
    else
        for k = #open_path, l, -1 do open_path[k] = nil end
    end
    if changed then render() end
end

local function show(attempt)
    attempt = attempt or 1
    if show_timer then show_timer:kill(); show_timer = nil end
    refresh_snapshot()

    if type(items) ~= 'table' or #items == 0 or not first_selectable(items) then
        if attempt < 6 then
            show_timer = mp.add_timeout(0.04, function() show(attempt + 1) end)
        else
            msg.warn('menu data is empty')
        end
        return
    end

    local mx, my = get_mouse()
    anchor_x, anchor_y = mx + 2, my + 2
    visible = true
    set_osc_visibility(false)
    open_path, scroll_offsets, rects = {}, {}, {}
    hover_level, hover_index = nil, nil
    selected_level, selected_index = 1, first_selectable(items)

    local ow, oh = get_osd()
    if ow and oh then
        last_osd_w, last_osd_h = ow, oh
        prepare_all_playlist_scrolls(items, ow, oh, 1)
    end
    setup_bindings()
    local ok, err = pcall(render)
    if not ok then
        msg.error('menu render failed: ' .. tostring(err))
        hide()
    end
end

--------------------------------------------------------------------------------
-- Windows Native Dialogs & Clipboard (single async PowerShell helper + native clipboard/text)
--------------------------------------------------------------------------------
local ps_exe_cache = nil
local function get_ps_exe()
    if ps_exe_cache then return ps_exe_cache end
    local windir = os.getenv('WINDIR') or os.getenv('windir')
    local full = windir and (windir .. '\\System32\\WindowsPowerShell\\v1.0\\powershell.exe')
    ps_exe_cache = (full and utils.file_info(full)) and full or 'powershell.exe'
    return ps_exe_cache
end

local function ps_quote(v)
    return "'" .. tostring(v or ''):gsub("'", "''") .. "'"
end

local function run_ps_async(script, hide_ontop, cb)
    local was_ontop = hide_ontop and mp.get_property_native('ontop')
    if was_ontop then mp.set_property_native('ontop', false) end
    mp.command_native_async({
        name = 'subprocess',
        args = { get_ps_exe(), '-NoLogo', '-NoProfile', '-STA', '-WindowStyle', 'Hidden', '-Command', script },
        capture_stdout = true,
        capture_stderr = true,
        playback_only = false,
    }, function(ok, res, err)
        if was_ontop then mp.set_property_native('ontop', true) end
        if not ok or not res then
            cb(nil, err or 'subprocess failed')
        elseif res.status ~= 0 then
            local e = (res.stderr or ''):gsub('[\r\n]+$', '')
            cb(nil, e ~= '' and e or ('exit status ' .. tostring(res.status)))
        else
            cb(res.stdout or '', nil)
        end
    end)
end

local function open_media_file(i, path, action)
    if action == 'add-sub' then mp.commandv('sub-add', path, 'select')
    elseif action == 'add-video' then mp.commandv('video-add', path, 'auto')
    elseif action == 'add-audio' then mp.commandv('audio-add', path, 'auto')
    elseif action == 'bd-iso' then mp.commandv('set', 'bluray-device', path); mp.commandv('loadfile', 'bd://')
    elseif action == 'dvd-iso' then mp.commandv('set', 'dvd-device', path); mp.commandv('loadfile', 'dvd://')
    elseif action == 'append' then mp.commandv('loadfile', path, 'append')
    else mp.commandv('loadfile', path, i > 1 and 'append-play' or 'replace') end
end

local function write_m3u8(path)
    local f, err = io.open(path, 'w')
    if not f then msg.error(err); mp.osd_message('error: ' .. tostring(err)); return end
    f:write('#EXTM3U\n')
    local pwd = mp.get_property('working-directory', '')
    for _, item in ipairs(mp.get_property_native('playlist') or {}) do
        local full = item.filename or ''
        if not (full:find('^%a[%w.+-]-://') or full:find('^%a[%w.+-]-:%?')) then
            full = utils.join_path(pwd, full)
        end
        if item.title and item.title ~= '' then f:write('#EXTINF:-1, ', item.title, '\n') end
        f:write(full, '\n')
    end
    f:close()
end

local function show_win_dialog(mode, filters, default_name, cb)
    local parts = {}
    for _, f in ipairs(filters or {}) do
        parts[#parts + 1] = f.name
        parts[#parts + 1] = f.spec
    end
    local filter_str = table.concat(parts, '|')
    local lines = {
        'Add-Type -AssemblyName System.Windows.Forms',
        '[System.Windows.Forms.Application]::EnableVisualStyles()',
        '$u8 = [System.Text.Encoding]::UTF8',
        '$out = [Console]::OpenStandardOutput()',
        'function Emit([string[]]$items) { foreach ($s in $items) { $b = $u8.GetBytes("$s`n"); $out.Write($b, 0, $b.Length) } }',
    }
    if mode == 'folder' then
        lines[#lines + 1] = '$d = New-Object System.Windows.Forms.FolderBrowserDialog'
        lines[#lines + 1] = '$d.ShowNewFolderButton = $true; $d.AutoUpgradeEnabled = $true'
        lines[#lines + 1] = 'if ($d.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { Emit @($d.SelectedPath) }'
    elseif mode == 'save' then
        lines[#lines + 1] = '$d = New-Object System.Windows.Forms.SaveFileDialog'
        lines[#lines + 1] = '$d.AutoUpgradeEnabled = $true; $d.OverwritePrompt = $true; $d.AddExtension = $true'
        lines[#lines + 1] = '$d.FileName = ' .. ps_quote(default_name or '')
        if filter_str ~= '' then lines[#lines + 1] = '$d.Filter = ' .. ps_quote(filter_str) end
        lines[#lines + 1] = 'if ($d.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { Emit @($d.FileName) }'
    else
        lines[#lines + 1] = '$d = New-Object System.Windows.Forms.OpenFileDialog'
        lines[#lines + 1] = '$d.AutoUpgradeEnabled = $true; $d.Multiselect = $true; $d.CheckFileExists = $true'
        if filter_str ~= '' then lines[#lines + 1] = '$d.Filter = ' .. ps_quote(filter_str) end
        lines[#lines + 1] = 'if ($d.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { Emit @($d.FileNames) }'
    end
    lines[#lines + 1] = '$d.Dispose()'

    run_ps_async(table.concat(lines, '\n'), true, function(out, err)
        if err then msg.error('dialog: ' .. err); mp.osd_message('打开文件对话框失败: ' .. err, 3); return end
        local res = {}
        for line in (out or ''):gmatch('[^\r\n]+') do res[#res + 1] = line end
        if #res > 0 then cb(res) end
    end)
end

--------------------------------------------------------------------------------
-- Script Messages, Keybindings, Observers & Events
--------------------------------------------------------------------------------
mp.register_script_message('show', show)
mp.register_script_message('hide', hide)
mp.register_script_message('menu-refresh-dynamic', refresh_dynamic_menus)

mp.register_script_message('open', function(action)
    action = action or ''
    local filters = {}
    if action == '' or action == 'append' then
        filters = {
            { name = 'Video Files', spec = dlg_o.video_exts },
            { name = 'Audio Files', spec = dlg_o.audio_exts },
            { name = 'Image Files', spec = dlg_o.image_exts },
            { name = 'Playlist Files', spec = dlg_o.playlist_exts },
        }
    elseif action == 'add-sub' then filters = { { name = 'Subtitle Files', spec = dlg_o.subtitle_exts } }
    elseif action == 'add-video' then filters = { { name = 'Video Files', spec = dlg_o.video_exts } }
    elseif action == 'add-audio' then filters = { { name = 'Audio Files', spec = dlg_o.audio_exts } }
    elseif action == 'bd-iso' or action == 'dvd-iso' then filters = { { name = 'ISO Files', spec = '*.iso' } }
    else mp.osd_message('unknown open action: ' .. action); return end
    if action ~= 'bd-iso' and action ~= 'dvd-iso' then
        filters[#filters + 1] = { name = 'All Files', spec = '*.*' }
    end
    show_win_dialog('open', filters, nil, function(paths)
        for i, p in ipairs(paths) do open_media_file(i, p, action) end
    end)
end)

mp.register_script_message('open-folder', function()
    show_win_dialog('folder', nil, nil, function(paths)
        local path = paths[1]
        if utils.file_info(utils.join_path(path, 'BDMV')) then
            mp.commandv('set', 'bluray-device', path); mp.commandv('loadfile', 'bd://')
        elseif utils.file_info(utils.join_path(path, 'VIDEO_TS')) then
            mp.commandv('set', 'dvd-device', path); mp.commandv('loadfile', 'dvd://')
        else
            mp.commandv('loadfile', path)
        end
    end)
end)

mp.register_script_message('save', function(action, arg1)
    action = action or ''
    local filters, def_name
    if action == 'screenshot' then
        if not mp.get_property_number('vid') then mp.osd_message('no video track'); return end
        filters = { { name = 'JPEG Image', spec = '*.jpg' }, { name = 'PNG Image', spec = '*.png' }, { name = 'WebP Image', spec = '*.webp' } }
        def_name = mp.get_property('filename/no-ext') or ('screenshot-' .. os.time())
    elseif action == 'playlist' then
        if mp.get_property_number('playlist-count', 0) == 0 then mp.osd_message('playlist is empty'); return end
        filters = { { name = 'M3U8 Playlist', spec = '*.m3u8' } }
        def_name = 'playlist-' .. os.time()
    else
        mp.osd_message('unknown save action: ' .. action)
        return
    end
    show_win_dialog('save', filters, def_name, function(paths)
        if action == 'screenshot' then
            local res, err
            if arg1 then res, err = mp.commandv('screenshot-to-file', paths[1], arg1)
            else res, err = mp.commandv('screenshot-to-file', paths[1]) end
            if not res then msg.error(err); mp.osd_message('error: ' .. tostring(err)) end
        else
            write_m3u8(paths[1])
        end
    end)
end)

mp.register_script_message('open-clipboard', function(action)
    local function handle(clip)
        if not clip or clip == '' then return end
        mp.osd_message('clipboard: ' .. clip)
        local i = 1
        for line in clip:gmatch('[^\r\n]+') do open_media_file(i, line, action); i = i + 1 end
    end
    local native = mp.get_property('clipboard/text')
    if native ~= nil then handle(native); return end
    run_ps_async(
        'Add-Type -AssemblyName System.Windows.Forms; $t=[System.Windows.Forms.Clipboard]::GetText(); if($t){$b=[System.Text.Encoding]::UTF8.GetBytes($t); [Console]::OpenStandardOutput().Write($b,0,$b.Length)}',
        false, function(out, err)
            if err then mp.osd_message('读取剪贴板失败: ' .. err, 3) else handle(out) end
        end)
end)

mp.register_script_message('set-clipboard', function(text)
    if text == nil then return end
    local value = tostring(text):gsub('\xFD.-\xFE', '')
    if value == '' then return end
    if mp.set_property('clipboard/text', value) then return end
    run_ps_async(
        'Add-Type -AssemblyName System.Windows.Forms; [System.Windows.Forms.Clipboard]::SetText(' .. ps_quote(value) .. ', [System.Windows.Forms.TextDataFormat]::UnicodeText)',
        false, function(_, err)
            if err then mp.osd_message('设置剪贴板失败: ' .. err, 3); msg.error('set-clipboard: ' .. err) end
        end)
end)

mp.register_script_message('get', function(keyword, src)
    if not src or src == '' then return end
    local m = keyword_to_menu[keyword]
    local reply = m and { keyword = keyword, item = m.item } or { keyword = keyword, error = 'keyword not found' }
    mp.commandv('script-message-to', src, 'menu-get-reply', utils.format_json(reply))
end)

mp.register_script_message('update', function(keyword, json)
    local m = keyword_to_menu[keyword]
    if not m then return end
    local data, err = utils.parse_json(json)
    if err or type(data) ~= 'table' or next(data) == nil then return end
    local item = m.item
    data.title = (data.title and data.title ~= '') and data.title or item.title
    data.type = (data.type and data.type ~= '') and data.type or item.type
    for k in pairs(item) do item[k] = nil end
    for k, v in pairs(data) do item[k] = v end
    dyn_items_dirty = true
end)

local function reload_menu()
    load_style_options()
    pcall(function() overlay.z = tonumber(o.modal_z) or 1000000 end)
    if visible then pcall(render) end
    pcall(mp.commandv, 'script-message', 'menu-reloaded', BACKEND_NAME)
end
mp.register_script_message('reload-menu', reload_menu)
mp.register_script_message('reload', reload_menu)

mp.add_key_binding('MBTN_RIGHT', 'show', function() show() end)

local function recompute_open_playlist_scrolls(ow, oh)
    for level = 2, #open_path + 1 do
        local parent = menu_at(level - 1)[open_path[level - 1]]
        if parent and parent.type == 'submenu' and (parent._playlist_total or parent._playlist_current_menu_index) then
            prepare_playlist_scroll(level, parent, ow, oh)
        end
    end
end

mp.observe_property(MENU_PROP, 'native', function(_, v)
    items = type(v) == 'table' and v or {}
    items_dirty = type(v) == 'table'
    if visible then render() end
end)
mp.observe_property('mouse-pos', 'native', on_mouse_move)
mp.observe_property('osd-dimensions', 'native', function()
    if not visible then return end
    local ow, oh = get_osd()
    if not ow or not oh then return end
    if ow ~= last_osd_w or oh ~= last_osd_h then
        last_osd_w, last_osd_h = ow, oh
        recompute_open_playlist_scrolls(ow, oh)
    end
    render()
end)
mp.observe_property('fullscreen', 'native', function()
    if not visible then return end
    local ow, oh = get_osd()
    if ow and oh then recompute_open_playlist_scrolls(ow, oh) end
    rects = {}
    render()
end)
mp.observe_property('playlist-playing-pos', 'number', function()
    if not visible then return end
    local ow, oh = get_osd()
    if not ow or not oh then return end
    refresh_snapshot()
    recompute_open_playlist_scrolls(ow, oh)
    render()
end)

local function schedule_dynamic_refreshes()
    mp.add_timeout(0.05, function() pcall(refresh_dynamic_menus) end)
    mp.add_timeout(0.20, function() pcall(refresh_dynamic_menus) end)
end
mp.register_event('file-loaded', schedule_dynamic_refreshes)
mp.register_event('start-file', schedule_dynamic_refreshes)
mp.register_event('end-file', hide)
mp.register_event('shutdown', hide)

mp.register_idle(function()
    if have_dirty_menus then
        for _, m in ipairs(dyn_menus) do
            if m.dirty then update_dyn_menu(m); m.dirty = false end
        end
        have_dirty_menus = false
    end
    if dyn_items_dirty then
        mp.set_property_native(MENU_PROP, dyn_items)
        dyn_items_dirty = false
    end
end)

load_input_conf_menu()
