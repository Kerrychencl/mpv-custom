-- Windows-native file browser for mpv (consolidated from mpv-file-browser)

local mp = require 'mp'
local msg = require 'mp.msg'
local opt = require 'mp.options'
local utils = require 'mp.utils'
local input_ok, input = pcall(require, 'mp.input')
local ok_fb, fb_glass = pcall(require, 'file_browser_glass')
if not ok_fb then
    local base = debug.getinfo(1, 'S').source:match('^@(.+)[/\\]scripts[/\\]')
    if base then package.path = base .. '/script-modules/?.lua;' .. package.path end
    ok_fb, fb_glass = pcall(require, 'file_browser_glass')
end
if not ok_fb then fb_glass = nil end

--------------------------------------------------------------------------------
-- Options
--------------------------------------------------------------------------------
local o = {
    root = "~/",
    auto_detect_windows_drives = true,
    root_separators = ",",
    num_entries = 20,
    history_size = 100,
    wrap = false,
    filter_files = true,
    extension_blacklist = "",
    extension_whitelist = "",
    audio_extensions = "mka,dts,dtshd,dts-hd,truehd,true-hd",
    subtitle_extensions = "etf,etf8,utf-8,idx,sub,srt,rt,ssa,ass,mks,vtt,sup,scc,smi,lrc,pgs",
    filter_dot_dirs = 'auto',
    filter_dot_files = 'auto',
    substitute_backslash = false,
    normalise_backslash = 'auto',
    autoload = false,
    autoload_save_current = true,
    default_to_working_directory = false,
    default_to_last_opened_directory = false,
    save_last_opened_directory = false,
    last_opened_directory_file = '~~state/file_browser-last_opened_directory',
    skip_protocol_schemes = true,
    cursor_follows_playing_item = false,
    home_label = true,
    map_bd_device = true,
    map_dvd_device = true,
    map_cdda_device = true,
    map_archive_paths = true,
    folder_icon = [[{\p1}m 6.52 0 l 1.63 0 b 0.73 0 0.01 0.73 0.01 1.63 l 0 11.41 b 0 12.32 0.73 13.05 1.63 13.05 l 14.68 13.05 b 15.58 13.05 16.31 12.32 16.31 11.41 l 16.31 3.26 b 16.31 2.36 15.58 1.63 14.68 1.63 l 8.15 1.63{\p0}\h]],
    cursor_icon = [[{\p1}m 14.11 6.86 l 0.34 0.02 b 0.25 -0.02 0.13 -0 0.06 0.08 b -0.01 0.16 -0.02 0.28 0.04 0.36 l 3.38 5.55 l 3.38 5.55 3.67 6.15 3.81 6.79 3.79 7.45 3.61 8.08 3.39 8.5l 0.04 13.77 b -0.02 13.86 -0.01 13.98 0.06 14.06 b 0.11 14.11 0.17 14.13 0.24 14.13 b 0.27 14.13 0.31 14.13 0.34 14.11 l 14.11 7.28 b 14.2 7.24 14.25 7.16 14.25 7.07 b 14.25 6.98 14.2 6.9 14.11 6.86{\p0}\h]],
    cursor_icon_flipped = [[{\p1}m 0.13 6.86 l 13.9 0.02 b 14 -0.02 14.11 -0 14.19 0.08 b 14.26 0.16 14.27 0.28 14.21 0.36 l 10.87 5.55 l 10.87 5.55 10.44 6.79 10.64 8.08 10.86 8.5l 14.21 13.77 b 14.27 13.86 14.26 13.98 14.19 14.06 b 14.14 14.11 14.07 14.13 14.01 14.13 b 13.97 14.13 13.94 14.13 13.9 14.11 l 0.13 7.28 b 0.05 7.24 0 7.16 0 7.07 b 0 6.98 0.05 6.9 0.13 6.86{\p0}\h]],
    toggle_idlescreen = false,
    set_user_data = true,
    align_x = 'left',
    align_y = 'top',
    format_string_header = [[{\fnMonospace}[%i/%x]%^ %q\N------------------------------------------------------------------]],
    format_string_topwrapper = '...',
    format_string_bottomwrapper = '...',
    font_bold_header = true,
    font_opacity_selection_marker = "99",
    scaling_factor_base = 1,
    scaling_factor_header = 1.4,
    scaling_factor_wrappers = 1,
    font_name_header = "",
    font_name_body = "",
    font_name_wrappers = "",
    font_name_folder = "",
    font_name_cursor = "",
    font_colour_header = "00ccff",
    font_colour_body = "ffffff",
    font_colour_wrappers = "00ccff",
    font_colour_cursor = "00ccff",
    font_colour_escape_chars = "413eff",
    font_colour_multiselect = "fcad88",
    font_colour_selected = "fce788",
    font_colour_playing = "33ff66",
    font_colour_playing_multiselected = "22b547",
}
opt.read_options(o, 'file_browser')

--------------------------------------------------------------------------------
-- Constants, Styles & State
--------------------------------------------------------------------------------
local API_VERSION = "1.9.0"
local BASE_FONT_SIZE = 25
local ISOLATE_START = '\226\129\168' -- U+2068
local ISOLATE_END = '\226\129\169'   -- U+2069
local PLATFORM = mp.get_property_native('platform') or 'windows'

local ALIGN_MATRIX = {
    top    = { left = 7, center = 8, right = 9 },
    center = { left = 4, center = 5, right = 6 },
    bottom = { left = 1, center = 2, right = 3 },
}

local align_x = o.align_x == 'auto' and mp.get_property('osd-align-x', 'left') or o.align_x
local align_y = o.align_y == 'auto' and mp.get_property('osd-align-y', 'top') or o.align_y

local overlay = mp.create_osd_overlay("ass-events")
overlay.res_y = 720 / o.scaling_factor_base

local style = {
    global           = ([[{\an%d}]]):format(ALIGN_MATRIX[align_y][align_x]),
    header           = ([[{\r\q2\b%s\fs%d\fn%s\c&H%s&}]]):format(o.font_bold_header and "1" or "0", o.scaling_factor_header * BASE_FONT_SIZE, o.font_name_header, o.font_colour_header),
    body             = ([[{\r\q2\fs%d\fn%s\c&H%s&}]]):format(BASE_FONT_SIZE, o.font_name_body, o.font_colour_body),
    wrapper          = ([[{\r\q2\fs%d\fn%s\c&H%s&}]]):format(o.scaling_factor_wrappers * BASE_FONT_SIZE, o.font_name_wrappers, o.font_colour_wrappers),
    multiselect      = ([[{\c&H%s&}]]):format(o.font_colour_multiselect),
    selected         = ([[{\c&H%s&}]]):format(o.font_colour_selected),
    playing          = ([[{\c&H%s&}]]):format(o.font_colour_playing),
    playing_selected = ([[{\c&H%s&}]]):format(o.font_colour_playing_multiselected),
    warning          = ([[{\c&H%s&}]]):format(o.font_colour_escape_chars),
    indent           = [[{\alpha&Hff}]],
    cursor           = ([[{\fn%s\c&H%s&}]]):format(o.font_name_cursor, o.font_colour_cursor),
    cursor_select    = ([[{\fn%s\c&H%s&}]]):format(o.font_name_cursor, o.font_colour_multiselect),
    cursor_deselect  = ([[{\fn%s\c&H%s&}]]):format(o.font_name_cursor, o.font_colour_selected),
    folder           = ([[{\fn%s}]]):format(o.font_name_folder),
    selection_marker = ([[{\alpha&H%s}]]):format(o.font_opacity_selection_marker),
}

local COMPATIBLE_EXTS = {
    "264","265","3g2","3ga","3ga2","3gp","3gp2","3gpp","3iv","a52","aac","adt","adts","ahn","aif","aifc","aiff","amr","ape","asf","au","avc","avi","awb","ay",
    "bmp","cue","divx","dts","dtshd","dts-hd","dv","dvr","dvr-ms","eac3","evo","evob","f4a","flac","flc","fli","flic","flv","gbs","gif","gxf","gym",
    "h264","h265","hdmov","hdv","hes","hevc","jpeg","jpg","kss","lpcm","m1a","m1v","m2a","m2t","m2ts","m2v","m3u","m3u8","m4a","m4v","mk3d","mka","mkv",
    "mlp","mod","mov","mp1","mp2","mp2v","mp3","mp4","mp4v","mpa","mpe","mpeg","mpeg2","mpeg4","mpg","mpg4","mpv","mpv2","mts","mtv","mxf","nsf",
    "nsfe","nsv","nut","oga","ogg","ogm","ogv","ogx","opus","pcm","pls","png","qt","ra","ram","rm","rmvb","sap","snd","spc","spx","svg","thd","thd+ac3",
    "tif","tiff","tod","trp","truehd","true-hd","ts","tsa","tsv","tta","tts","vfw","vgm","vgz","vob","vro","wav","weba","webm","webp","wm","wma","wmv","wtv",
    "wv","x264","x265","xvid","y4m","yuv",
}

local extensions, sub_extensions, audio_extensions = {}, {}, {}
local root_items = {}
local history = { list = {}, position = 0 }
local dir_stack = { stack = {}, position = 0 }
local current_file = { directory = nil, name = nil, path = nil }

local state = {
    list = {},
    selected = 1,
    hidden = true,
    flag_update = false,
    directory = nil,
    directory_label = nil,
    prev_directory = '',
    empty_text = 'empty directory',
    multiselect_start = nil,
    initial_selection = nil,
    selection = {},
}

local search_state = { results = nil, index = 0, dir = nil }
local last_dir_file = mp.command_native({ 'expand-path', o.last_opened_directory_file }) or ''

--------------------------------------------------------------------------------
-- Path, String & Extension Helpers
--------------------------------------------------------------------------------
local function pattern_escape(str)
    return (str:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1"))
end

local function iterate_opt(str, sep)
    return str:gmatch("([^" .. pattern_escape(sep or o.root_separators) .. "]+)")
end

local function get_extension(filename)
    return filename:lower():match("%.([^%./]+)$") or ""
end

local function get_protocol(path)
    return path:lower():match("^(%a[%w+-.]*)://")
end

local function fix_path(str, is_dir)
    if not str or str == '' then return '' end
    if o.normalise_backslash == 'yes' or (o.normalise_backslash == 'auto' and PLATFORM == 'windows') then
        str = str:gsub('\\', '/')
    end
    str = str:gsub('/%./', '/')
    if is_dir and str:sub(-1) ~= '/' then str = str .. '/' end
    return str
end

local function absolute_path(path)
    local joined = get_protocol(path) and path or utils.join_path(mp.get_property('working-directory', ''), path)
    return fix_path(joined)
end

local function resolve_path_sub(path)
    if not path then return path end
    if o.map_dvd_device and path:find('^dvd://') then
        return fix_path(absolute_path(mp.get_property('dvd-device', '') .. '/'), true)
    elseif o.map_bd_device and path:find('^bd://') then
        return fix_path(absolute_path(mp.get_property('bd-device', '') .. '/'), true)
    elseif o.map_cdda_device and path:find('^cdda://') then
        return fix_path(absolute_path(mp.get_property('cdda-device', '') .. '/'), true)
    elseif o.map_archive_paths then
        local arc = path:match('^archive://(.*)|/.*$')
        if arc then
            arc = arc:gsub('%%(%x%x)', function(h) return string.char(tonumber(h, 16)) end)
            return fix_path(absolute_path(arc))
        end
    end
    return path
end

local function get_full_path(item, dir)
    if item.path then return item.path end
    return (dir or state.directory or '') .. item.name
end

local function get_new_dir(item, dir)
    if item.path and item.redirect ~= false then return item.path, true end
    if dir == '' then return item.name end
    if dir:sub(-1) == '/' then return dir .. item.name end
    return dir .. '/' .. item.name
end

local function ass_escape(str, replace_nl)
    if replace_nl == true then replace_nl = "\\\239\187\191n" end
    str = str:gsub('[\\{}\n]', {
        ['\\'] = '\\\239\187\191',
        ['{']  = '\\{',
        ['}']  = '\\}',
        ['\n'] = '\239\187\191\\N',
    })
    str = str:gsub('\\N ', '\\N\\h'):gsub('^ ', '\\h')
    if replace_nl then str = str:gsub('\\N', replace_nl) end
    return str
end

local function natural_sort(list)
    local function padnum(n, d)
        return #d > 0 and ("%03d%s%.12f"):format(#n, n, tonumber(d) / (10 ^ #d))
            or ("%03d%s"):format(#n, n)
    end
    local tuples = {}
    for i, item in ipairs(list) do
        tuples[i] = { item.type:sub(1, 1) .. (item.label or item.name):lower():gsub("0*(%d+)%.?(%d*)", padnum), item }
    end
    table.sort(tuples, function(a, b) return a[1] < b[1] end)
    for i, t in ipairs(tuples) do list[i] = t[2] end
    return list
end

local function valid_dir(name)
    if o.filter_dot_dirs == 'yes' or (o.filter_dot_dirs == 'auto' and PLATFORM ~= 'windows') then
        return name:sub(1, 1) ~= '.'
    end
    return true
end

local function valid_file(name)
    if o.filter_dot_files == 'yes' or (o.filter_dot_files == 'auto' and PLATFORM ~= 'windows') then
        if name:sub(1, 1) == '.' then return false end
    end
    if o.filter_files and not extensions[get_extension(name)] then return false end
    return true
end

local function setup_extensions()
    for ext in iterate_opt(o.subtitle_extensions:lower(), ',') do
        sub_extensions[ext] = true
        extensions[ext] = true
    end
    for ext in iterate_opt(o.audio_extensions:lower(), ',') do
        audio_extensions[ext] = true
        extensions[ext] = true
    end
    for _, ext in ipairs(COMPATIBLE_EXTS) do extensions[ext] = true end
    for ext in iterate_opt(o.extension_whitelist:lower(), ',') do extensions[ext] = true end
    for ext in iterate_opt(o.extension_blacklist:lower(), ',') do extensions[ext] = nil end
end

local home_dir = fix_path(mp.command_native({ 'expand-path', '~/' }) or '', true)

local function register_root_item(path, label)
    path = fix_path(path, true)
    for _, item in ipairs(root_items) do
        if item.name:lower() == path:lower() then return end
    end
    local lbl = label or path
    root_items[#root_items + 1] = {
        name = path,
        type = 'dir',
        label = lbl,
        ass = ass_escape(lbl, true),
    }
end

local function import_windows_drives()
    if not o.auto_detect_windows_drives or PLATFORM ~= 'windows' then return end
    local res = mp.command_native({
        name = 'subprocess',
        playback_only = false,
        capture_stdout = true,
        args = { 'fsutil', 'fsinfo', 'drives' },
    })
    if not res or res.status ~= 0 then return end
    for drive in (res.stdout or ''):gmatch("(%a:)\\") do
        register_root_item(drive .. '/')
    end
end

local function setup_root()
    for str in iterate_opt(o.root) do
        local expanded = mp.command_native({ 'expand-path', str }) or str
        register_root_item(expanded, str)
    end
    import_windows_drives()
    if PLATFORM == 'windows' then register_root_item('C:/') end
end

local function save_last_dir(dir)
    if not o.save_last_opened_directory or last_dir_file == '' then return end
    local f = io.open(last_dir_file, 'w+')
    if not f then return end
    f:write(dir or state.directory or '')
    f:close()
end

--------------------------------------------------------------------------------
-- Directory Scanning
--------------------------------------------------------------------------------
local function scan_directory(directory)
    if directory == '' then
        return root_items, { directory = '', API_VERSION = API_VERSION }
    end

    local dirs = utils.readdir(directory, 'dirs')
    local files = utils.readdir(directory, 'files')
    if not dirs or not files then return nil, {} end

    local list = {}
    for _, name in ipairs(dirs) do
        local dname = name .. '/'
        if valid_dir(dname) then
            list[#list + 1] = { name = dname, type = 'dir' }
        end
    end
    for _, name in ipairs(files) do
        if valid_file(name) then
            list[#list + 1] = { name = name, type = 'file' }
        end
    end
    natural_sort(list)

    local label = nil
    if o.home_label and home_dir ~= '' and directory:sub(1, #home_dir):lower() == home_dir:lower() then
        label = '~/' .. directory:sub(#home_dir + 1)
    end
    return list, { directory = directory, directory_label = label, API_VERSION = API_VERSION }
end

--------------------------------------------------------------------------------
-- ASS Rendering
--------------------------------------------------------------------------------
local function highlight_entry(item)
    if not current_file.path or not item then return false end
    local full = get_full_path(item)
    local alt = item.name and ((state.directory or '') .. item.name) or nil
    if item.type == 'dir' then
        local cdir = current_file.directory or ''
        return cdir:find(full, 1, true) ~= nil or (alt ~= nil and cdir:find(alt, 1, true) ~= nil)
    end
    return current_file.path == full or (alt ~= nil and current_file.path == alt)
end

local function format_template(tmpl, extra, style_reset)
    local count = #state.list
    local width = math.max(1, #tostring(count))
    local q = state.directory == '' and 'ROOT' or state.directory_label or state.directory or ''
    local map = {
        ['%'] = '%',
        ['^'] = style.header,
        i = count == 0 and '0' or ('%0' .. width .. 'd'):format(state.selected),
        x = tostring(count),
        p = state.directory or '',
        q = q,
        d = q:match("([^/]+)/?$") or '',
    }
    if extra then
        for k, v in pairs(extra) do map[k] = tostring(v) end
    end
    return (tmpl:gsub('%%(.)', function(code)
        local val = map[code]
        if not val then return '%' .. code end
        if code == '^' then return val end
        return ass_escape(val, style_reset and (style.warning .. '␊' .. style_reset) or true)
    end))
end

local function calculate_window()
    local total = #state.list
    local start = 1
    local finish = o.num_entries
    local mid = math.ceil(o.num_entries / 2) + 1
    if state.selected + mid > finish then
        local offset = state.selected - finish + mid
        if finish + offset > total then offset = offset - ((finish + offset) - total) end
        start = start + offset
        finish = finish + offset
    end
    if start < 1 then start = 1 end
    local overflow = finish < total
    if not overflow then finish = total end
    return start, finish, overflow
end

local function update_ass()
    if state.hidden then state.flag_update = true; return end

    if fb_glass and fb_glass.render(overlay, state, calculate_window, highlight_entry) then return end

    local buf = {
        style.global,
        style.header,
        format_template(o.format_string_header, nil, style.header),
        '\\N',
    }

    if #state.list < 1 then
        buf[#buf + 1] = state.empty_text
        overlay.data = table.concat(buf)
        overlay:update()
        return
    end

    local start, finish, overflow = calculate_window()
    local wrap_vars = { ['<'] = start - 1, ['>'] = #state.list - finish }

    if o.format_string_topwrapper ~= '' and start > 1 then
        buf[#buf + 1] = style.wrapper
        buf[#buf + 1] = format_template(o.format_string_topwrapper, wrap_vars)
        buf[#buf + 1] = '\\N'
    end

    local function push_cursor(i, icon)
        if i == state.selected or i == state.multiselect_start then
            if i ~= state.selected then buf[#buf + 1] = style.selection_marker end
            if not state.multiselect_start then
                buf[#buf + 1] = style.cursor
            elseif state.selection[state.multiselect_start] then
                buf[#buf + 1] = style.cursor_select
            else
                buf[#buf + 1] = style.cursor_deselect
            end
        else
            buf[#buf + 1] = style.indent
        end
        buf[#buf + 1] = icon
        buf[#buf + 1] = '\\h'
        buf[#buf + 1] = style.body
    end

    for i = start, finish do
        local item = state.list[i]
        buf[#buf + 1] = style.body
        if align_x ~= 'right' then push_cursor(i, o.cursor_icon) end

        local multi = state.selection[i]
        local item_style = style.body
        if multi then item_style = item_style .. style.multiselect
        elseif i == state.selected then item_style = item_style .. style.selected end
        if highlight_entry(item) then
            item_style = item_style .. (multi and style.playing_selected or style.playing)
        end
        buf[#buf + 1] = item_style

        if item.type == 'dir' then
            buf[#buf + 1] = style.folder
            buf[#buf + 1] = o.folder_icon
            buf[#buf + 1] = '\\h'
            buf[#buf + 1] = style.body
            buf[#buf + 1] = item_style
        end

        local text = item.ass or ass_escape(ISOLATE_START .. (item.label or item.name) .. ISOLATE_END, style.warning .. '␊' .. item_style)
        buf[#buf + 1] = text
        buf[#buf + 1] = '\\h'
        if align_x == 'right' then push_cursor(i, o.cursor_icon_flipped) end
        buf[#buf + 1] = '\\N'
    end

    if o.format_string_bottomwrapper ~= '' and overflow then
        buf[#buf + 1] = style.wrapper
        buf[#buf + 1] = format_template(o.format_string_bottomwrapper, wrap_vars)
    end

    overlay.data = table.concat(buf)
    overlay:update()
end

--------------------------------------------------------------------------------
-- Cursor & Selection
--------------------------------------------------------------------------------
local function disable_select_mode()
    state.multiselect_start = nil
    state.initial_selection = nil
end

local function drag_select(orig, dest)
    if orig == dest then return end
    local val = state.selection[state.multiselect_start or -1]
    local step = dest > orig and 1 or -1
    for i = orig, dest, step do
        if i > state.multiselect_start then
            if dest > orig then state.selection[i] = val
            elseif i ~= dest then state.selection[i] = state.initial_selection[i] end
        elseif i < state.multiselect_start then
            if dest < orig then state.selection[i] = val
            elseif i ~= dest then state.selection[i] = state.initial_selection[i] end
        end
    end
end

local function scroll(n, wrap)
    local total = #state.list
    if total == 0 then return end
    local orig = state.selected
    if orig + n > total then
        state.selected = wrap and 1 or total
    elseif orig + n < 1 then
        state.selected = wrap and total or 1
    else
        state.selected = orig + n
    end
    if state.multiselect_start then drag_select(orig, state.selected) end
    update_ass()
end

local function select_playing_item()
    for i, item in ipairs(state.list) do
        if highlight_entry(item) then state.selected = i; return end
    end
end

local function select_prev_directory()
    local down = dir_stack.stack[dir_stack.position + 1]
    if down then
        for i, item in ipairs(state.list) do
            if get_new_dir(item, state.directory) == down then state.selected = i; return end
        end
    end
    if state.prev_directory:find(state.directory, 1, true) == 1 then
        for i, item in ipairs(state.list) do
            if state.prev_directory:find(get_full_path(item), 1, true)
                or state.prev_directory:find(get_new_dir(item, state.directory), 1, true)
            then
                state.selected = i
                return
            end
        end
    end
    select_playing_item()
end

local function toggle_selection()
    if not state.list[state.selected] then return end
    state.selection[state.selected] = not state.selection[state.selected] or nil
    update_ass()
end

local function toggle_select_mode()
    if state.multiselect_start == nil then
        state.multiselect_start = state.selected
        state.initial_selection = {}
        for k, v in pairs(state.selection) do state.initial_selection[k] = v end
        toggle_selection()
    else
        disable_select_mode()
        update_ass()
    end
end

local function select_all()
    for i = 1, #state.list do state.selection[i] = true end
    update_ass()
end

--------------------------------------------------------------------------------
-- Navigation & History
--------------------------------------------------------------------------------
local function rescan(moving_adjacent)
    if not state.directory then return end
    if state.directory == '' then import_windows_drives() end
    disable_select_mode()
    state.selection = {}
    state.selected = 1
    search_state.results = nil

    local list, opts = scan_directory(state.directory)
    if not list then
        msg.warn("could not read directory", state.directory)
        state.list = {}
        state.empty_text = style.warning .. 'Error: could not parse directory'
    else
        state.list = list
        state.empty_text = 'empty directory'
        state.directory_label = opts.directory_label
    end

    if moving_adjacent then select_prev_directory() else select_playing_item() end
    state.prev_directory = state.directory
    save_last_dir(state.directory)
    update_ass()
end

local function append_history(dir)
    if o.history_size <= 0 or history.list[history.position] == dir then return end
    for i = #history.list, history.position + 1, -1 do history.list[i] = nil end
    history.list[#history.list + 1] = dir
    history.position = #history.list
    if #history.list > o.history_size then
        table.remove(history.list, 1)
        history.position = history.position - 1
    end
end

local function goto_directory(dir, adjacent, store_history)
    state.directory = dir
    if not adjacent then
        state.directory_label = nil
        dir_stack.stack = { dir }
        dir_stack.position = 1
    end
    if store_history ~= false then append_history(dir) end
    rescan(adjacent)
end

local function goto_root()
    goto_directory('')
end

local function goto_current_dir()
    goto_directory(current_file.directory or fix_path(mp.get_property('working-directory', ''), true))
end

local function up_dir()
    if not state.directory or state.directory == '' then return end
    local cached = dir_stack.stack[dir_stack.position - 1]
    if cached then
        dir_stack.position = dir_stack.position - 1
        return goto_directory(cached, true)
    end
    local parent = state.directory:match("^(.-/+)[^/]+/*$") or ''
    if o.skip_protocol_schemes and parent:find("^(%a[%w+-.]*)://$") then
        return goto_root()
    end
    table.insert(dir_stack.stack, 1, parent)
    dir_stack.position = 1
    goto_directory(parent, true)
end

local function down_dir()
    local item = state.list[state.selected]
    if not item or item.type ~= 'dir' then return end
    local next_dir, redirected = get_new_dir(item, state.directory)
    if dir_stack.stack[dir_stack.position + 1] == next_dir then
        dir_stack.position = dir_stack.position + 1
    else
        for i = #dir_stack.stack, dir_stack.position + 1, -1 do dir_stack.stack[i] = nil end
        dir_stack.stack[#dir_stack.stack + 1] = next_dir
        dir_stack.position = #dir_stack.stack
    end
    goto_directory(next_dir, not redirected)
end

local function goto_history(pos)
    if pos < 1 or pos > #history.list then return end
    history.position = pos
    goto_directory(history.list[pos], false, false)
end

--------------------------------------------------------------------------------
-- Search (Ctrl+f / Ctrl+F / n / N)
--------------------------------------------------------------------------------
local function start_search(advanced)
    if not input_ok or #state.list == 0 then return end
    local prompt = advanced and "Find: enter advanced search string\n>" or "Find: enter search string\n>"
    input.get({
        prompt = prompt,
        id = "file-browser/find",
        submit = function(query)
            input.terminate()
            if not query or query == '' then return end
            local pat = advanced and query or pattern_escape(query)
            local pat_lower = pat:lower()
            local results = {}
            for i, item in ipairs(state.list) do
                local name = item.label or item.name
                if pcall(string.find, name, pat) and (name:find(pat) or name:lower():find(pat_lower)) then
                    results[#results + 1] = i
                end
            end
            if #results == 0 then
                msg.warn("No matching items for '" .. query .. "'")
                return
            end
            search_state = { results = results, index = 1, dir = state.directory }
            state.selected = results[1]
            update_ass()
        end,
    })
end

local function step_search(delta)
    if not search_state.results or search_state.dir ~= state.directory then return end
    local n = #search_state.results
    search_state.index = ((search_state.index - 1 + delta) % n) + 1
    state.selected = search_state.results[search_state.index]
    update_ass()
end

--------------------------------------------------------------------------------
-- Playlist / File Opening
--------------------------------------------------------------------------------
local close_browser

local function loadfile_item(path, load_opts)
    if o.substitute_backslash and not get_protocol(path) then
        path = path:gsub('/', '\\')
    end
    mp.command_native({ 'loadfile', path, load_opts.flag })
    if load_opts.flag == 'replace' and mp.get_property_bool('pause') then
        mp.set_property_bool('pause', false)
    end
    load_opts.flag = 'append-play'
    load_opts.count = load_opts.count + 1
end

local function load_dir_recursive(dir, load_opts, seen)
    if seen[dir] or dir == '' then return end
    seen[dir] = true
    local list = scan_directory(dir)
    if not list then
        loadfile_item(dir, load_opts)
        return
    end
    for _, item in ipairs(list) do
        local ext = get_extension(item.name)
        if not sub_extensions[ext] and not audio_extensions[ext] then
            if item.type == 'dir' then
                load_dir_recursive(get_new_dir(item, dir), load_opts, seen)
            else
                loadfile_item(get_full_path(item, dir), load_opts)
            end
        end
    end
end

local function autoload_dir(path, load_opts)
    if o.autoload_save_current and path == current_file.path then
        mp.commandv('write-watch-later-config')
    end
    loadfile_item(path, load_opts)
    local pos, count = 0, 0
    for _, item in ipairs(state.list) do
        local ext = get_extension(item.name)
        if item.type == 'file' and not sub_extensions[ext] and not audio_extensions[ext] then
            local p = get_full_path(item)
            if p == path then pos = count else loadfile_item(p, load_opts) end
            count = count + 1
        end
    end
    mp.commandv('playlist-move', 0, pos + 1)
end

local function open_item(item, load_opts)
    if item.type == 'dir' then
        load_dir_recursive(get_full_path(item, load_opts.dir), load_opts, {})
        return
    end
    local path = get_full_path(item, load_opts.dir)
    local ext = get_extension(item.name)
    if sub_extensions[ext] then
        mp.commandv('sub-add', path, load_opts.flag == 'replace' and 'select' or 'auto')
    elseif audio_extensions[ext] then
        mp.commandv('audio-add', path, load_opts.flag == 'replace' and 'select' or 'auto')
    elseif load_opts.autoload then
        autoload_dir(path, load_opts)
    else
        loadfile_item(path, load_opts)
    end
end

local function open_file(flag, autoload_toggle)
    if not state.list[state.selected] then return end
    if flag == 'replace' then close_browser() end

    local prev_idle = mp.get_property('idle', 'once')
    mp.set_property('idle', 'yes')

    local load_opts = {
        flag = flag,
        autoload = (autoload_toggle ~= o.autoload) and (flag == 'replace'),
        dir = state.directory,
        count = 0,
    }

    if next(state.selection) then
        local indices = {}
        for idx in pairs(state.selection) do indices[#indices + 1] = idx end
        table.sort(indices)
        local items_to_open = {}
        for _, idx in ipairs(indices) do
            if state.list[idx] then items_to_open[#items_to_open + 1] = state.list[idx] end
        end
        state.selection = {}
        disable_select_mode()
        update_ass()
        for _, item in ipairs(items_to_open) do open_item(item, load_opts) end
    else
        local item = state.list[state.selected]
        if flag == 'replace' and item.type == 'dir' then down_dir() end
        open_item(item, load_opts)
    end

    if mp.get_property('idle') == 'yes' then mp.set_property('idle', prev_idle) end
end

--------------------------------------------------------------------------------
-- Browser Open / Close / Keybinds
--------------------------------------------------------------------------------
local function escape_action()
    if next(state.selection) or state.multiselect_start then
        state.selection = {}
        disable_select_mode()
        update_ass()
        return
    end
    close_browser()
end

local function click_action()
    local item = state.list[state.selected]
    if not item then return end
    if item.type == 'dir' then down_dir() else open_file('replace', false) end
end

local dynamic_keybinds = {
    { 'ENTER',       'play',            function() open_file('replace', false) end },
    { 'Shift+ENTER', 'play_append',     function() open_file('append-play', false) end },
    { 'Alt+ENTER',   'play_autoload',   function() open_file('replace', true) end },
    { 'ESC',         'close',           escape_action },
    { 'RIGHT',       'down_dir',        down_dir },
    { 'LEFT',        'up_dir',          up_dir },
    { 'Alt+RIGHT',   'history_forward', function() goto_history(history.position + 1) end },
    { 'Alt+LEFT',    'history_back',    function() goto_history(history.position - 1) end },
    { 'DOWN',        'scroll_down',     function() scroll(1, o.wrap) end, { repeatable = true } },
    { 'UP',          'scroll_up',       function() scroll(-1, o.wrap) end, { repeatable = true } },
    { 'WHEEL_DOWN',  'wheel_down',      function() scroll(1, o.wrap) end },
    { 'WHEEL_UP',    'wheel_up',        function() scroll(-1, o.wrap) end },
    { 'MBTN_LEFT',   'mouse_open',      click_action },
    { 'PGDWN',       'page_down',       function() scroll(o.num_entries) end, { repeatable = true } },
    { 'PGUP',        'page_up',         function() scroll(-o.num_entries) end, { repeatable = true } },
    { 'Shift+PGDWN', 'list_bottom',     function() scroll(math.huge) end },
    { 'Shift+PGUP',  'list_top',        function() scroll(-math.huge) end },
    { 'HOME',        'goto_current',    goto_current_dir },
    { 'Shift+HOME',  'goto_root',       goto_root },
    { 'Ctrl+r',      'reload',          function() rescan(false) end },
    { 's',           'select_mode',     toggle_select_mode },
    { 'S',           'select_item',     toggle_selection },
    { 'Ctrl+a',      'select_all',      select_all },
    { 'Ctrl+f',      'find',            function() start_search(false) end },
    { 'Ctrl+F',      'find_advanced',   function() start_search(true) end },
    { 'n',           'find_next',       function() step_search(1) end },
    { 'N',           'find_prev',       function() step_search(-1) end },
}

local function open_browser()
    if not state.hidden then return end
    for _, kb in ipairs(dynamic_keybinds) do
        mp.add_forced_key_binding(kb[1], 'dynamic/' .. kb[2], kb[3], kb[4])
    end
    if o.set_user_data then mp.set_property_bool('user-data/file_browser/open', true) end
    if o.toggle_idlescreen then mp.commandv('script-message', 'osc-idlescreen', 'no', 'no_osd') end
    state.hidden = false

    if state.directory == nil then
        if mp.get_property('path') or o.default_to_working_directory then goto_current_dir() else goto_root() end
        return
    end
    if state.flag_update then
        state.flag_update = false
        update_ass()
    else
        overlay:update()
    end
end

close_browser = function()
    if state.hidden then return end
    for _, kb in ipairs(dynamic_keybinds) do
        mp.remove_key_binding('dynamic/' .. kb[2])
    end
    if o.set_user_data then mp.set_property_bool('user-data/file_browser/open', false) end
    if o.toggle_idlescreen then mp.commandv('script-message', 'osc-idlescreen', 'yes', 'no_osd') end
    state.hidden = true
    if fb_glass then fb_glass.clear() end
    overlay:remove()
end

local function toggle_browser()
    if state.hidden then open_browser() else close_browser() end
end

local function browse_directory(directory, open_flag)
    if not directory then return end
    if open_flag == nil then open_flag = true end
    directory = mp.command_native({ 'expand-path', directory }, '') or ''
    if directory ~= '' then
        directory = resolve_path_sub(fix_path(directory, true))
    end
    goto_directory(directory)
    if open_flag then open_browser() end
end

--------------------------------------------------------------------------------
-- Observers, Script-Messages & Initialization
--------------------------------------------------------------------------------
setup_extensions()
setup_root()

if o.default_to_last_opened_directory and last_dir_file ~= '' then
    local f = io.open(last_dir_file, 'r')
    if f then
        local dir = f:read('*a')
        f:close()
        if dir then browse_directory(dir, false) end
    end
end

mp.observe_property('path', 'string', function(_, filepath)
    if not filepath then
        current_file.directory = fix_path(mp.get_property('working-directory', ''), true)
        current_file.name = nil
        current_file.path = nil
        return
    end
    local resolved = resolve_path_sub(absolute_path(filepath))
    current_file.directory, current_file.name = utils.split_path(resolved)
    current_file.path = resolved
    if o.cursor_follows_playing_item then select_playing_item() end
    update_ass()
end)

local function on_osd_align(prop, val)
    if prop == 'osd-align-x' then align_x = val
    elseif prop == 'osd-align-y' then align_y = val end
    style.global = ([[{\an%d}]]):format(ALIGN_MATRIX[align_y][align_x])
    update_ass()
end
if o.align_x == 'auto' then mp.observe_property('osd-align-x', 'string', on_osd_align) end
if o.align_y == 'auto' then mp.observe_property('osd-align-y', 'string', on_osd_align) end

mp.register_event('shutdown', function() save_last_dir(); if fb_glass then fb_glass.clear() end end)
mp.observe_property('osd-dimensions', 'native', function() if not state.hidden then update_ass() end end)

mp.register_script_message('browse-directory', browse_directory)
mp.register_script_message('get-directory-contents', function(directory, response_str)
    if not directory or not response_str then return end
    directory = mp.command_native({ 'expand-path', directory }, '') or ''
    if directory ~= '' then
        directory = resolve_path_sub(fix_path(directory, true))
    end
    local list, opts = scan_directory(directory)
    local ok1, list_str = pcall(utils.format_json, list)
    local ok2, opts_str = pcall(utils.format_json, opts)
    mp.commandv('script-message', response_str, ok1 and list_str or '', ok2 and opts_str or '')
end)

mp.add_key_binding('MENU', 'browse-files', toggle_browser)
mp.add_key_binding('Ctrl+o', 'open-browser', open_browser)
if input_ok then
    mp.add_key_binding('Alt+o', 'browse-directory/get-user-input', function()
        input.get({
            prompt = "open directory:",
            id = "file-browser/browse-directory",
            submit = function(text)
                browse_directory(text)
                input.terminate()
            end,
        })
    end)
end
