-- SmartCopyPaste 3.2.1 (Windows optimized)
local o = {
    device = 'auto',
    linux_copy = 'xclip -silent -selection clipboard -in',
    linux_paste = 'xclip -selection clipboard -o',
    mac_copy = 'pbcopy',
    mac_paste = 'pbpaste',
    windows_copy = 'powershell',
    windows_paste = 'powershell',
    resume_offset = -0.65,
    osd_messages = true,
    time_seperator = ' 🕒 ',
    prefer_filename_over_title = 'local',
    copy_time_method = 'all',
    specific_time_attributes = '[ ["twitter", "?t=", ""], ["twitch", "?t=", "s"], ["youtube", "&t=", "s"] ]',
    protocols_time_attribute = '&t=',
    local_time_attribute = '&time=',
    pastable_time_attributes = '[" | time="]',
    copy_keybind = '["ctrl+c", "ctrl+C", "meta+c", "meta+C"]',
    running_paste_behavior = 'playlist',
    paste_keybind = '["ctrl+v", "ctrl+V", "meta+v", "meta+V"]',
    copy_specific_behavior = 'path',
    copy_specific_keybind = '["ctrl+alt+c", "ctrl+alt+C", "meta+alt+c", "meta+alt+C"]',
    paste_specific_behavior = 'playlist',
    paste_specific_keybind = '["ctrl+alt+v", "ctrl+alt+V", "meta+alt+v", "meta+alt+V"]',
    paste_protocols = '["https?://", "magnet:", "rtmp:", "file:"]',
    paste_extensions = '["ac3","a52","eac3","mlp","dts","dts-hd","dtshd","true-hd","thd","truehd","thd+ac3","tta","pcm","wav","aiff","aif","aifc","amr","awb","au","snd","lpcm","yuv","y4m","ape","wv","shn","m2ts","m2t","mts","mtv","ts","tsv","tsa","tts","trp","adts","adt","mpa","m1a","m2a","mp1","mp2","mp3","mpeg","mpg","mpe","mpeg2","m1v","m2v","mp2v","mpv","mpv2","mod","tod","vob","vro","evob","evo","mpeg4","m4v","mp4","mp4v","mpg4","m4a","aac","h264","avc","x264","264","hevc","h265","x265","265","flac","oga","ogg","opus","spx","ogv","ogm","ogx","mkv","mk3d","mka","webm","weba","avi","vfw","divx","3iv","xvid","nut","flic","fli","flc","nsv","gxf","mxf","wma","wm","wmv","asf","dvr-ms","dvr","wtv","dv","hdv","flv","f4v","f4a","qt","mov","hdmov","rm","rmvb","ra","ram","3ga","3ga2","3gpp","3gp","3gp2","3g2","ay","gbs","gym","hes","kss","nsf","nsfe","sap","spc","vgm","vgz","m3u","m3u8","pls","cue","ase","art","bmp","blp","cd5","cit","cpt","cr2","cut","dds","dib","djvu","egt","exif","gif","gpl","grf","icns","ico","iff","jng","jpeg","jpg","jfif","jp2","jps","lbm","max","miff","mng","msp","nitf","ota","pbm","pc1","pc2","pc3","pcf","pcx","pdn","pgm","PI1","PI2","PI3","pict","pct","pnm","pns","ppm","psb","psd","pdd","psp","px","pxm","pxr","qfx","raw","rle","sct","sgi","rgb","int","bw","tga","tiff","tif","vtf","xbm","xcf","xpm","3dv","amf","ai","awg","cgm","cdr","cmx","dxf","e2d","egt","eps","fs","gbr","odg","svg","stl","vrml","x3d","sxd","v2d","vnd","wmf","emf","xar","png","webp","jxr","hdp","wdp","cur","ecw","liff","nrrd","pam","pgf","rgba","inta","sid","ras","sun","torrent"]',
    paste_subtitles = '["aqt","gsub","jss","sub","ttxt","pjs","psb","rt","smi","slt","ssf","srt","ssa","ass","usf","idx","vtt"]',
    copy_time_format = '["timestamp-concise"]',
    osd_time_format = '["default", "truncate"]',
}

require('mp.options').read_options(o)
local utils = require 'mp.utils'
local msg = require 'mp.msg'

for _, k in ipairs({
    'copy_keybind', 'paste_keybind', 'copy_specific_keybind', 'paste_specific_keybind',
    'paste_protocols', 'paste_extensions', 'paste_subtitles',
    'specific_time_attributes', 'pastable_time_attributes', 'copy_time_format', 'osd_time_format',
}) do
    o[k] = utils.parse_json(o[k]) or {}
end

local PROTOCOLS = { 'https?:', 'magnet:', 'rtmps?:', 'smb:', 'ftps?:', 'sftp:' }
local NAKED_URL_PATS = {
    "(www%.[%w%-_%.%?%.:/%+=&#%%@~%(%),!]+)",
    "(b23%.tv/[%w%-_]+)",
    "(bilibili%.com/[%w%-_%.%?%.:/%+=&#%%@~%(%),!]+)",
    "(youtu%.be/[%w%-_]+)",
    "(youtube%.com/[%w%-_%.%?%.:/%+=&#%%@~%(%),!]+)",
}

local clip, clip_time, clip_file, clip_table, filePath, fileTitle
local clipboard_pasted = false

local function has_value(tab, val)
    if not tab then return false end
    for _, v in ipairs(tab) do if v == val then return true end end
    return false
end

local function starts_protocol(tab, val)
    if not tab or not val then return false end
    for _, v in ipairs(tab) do if val:find(v) == 1 then return true end end
    return false
end

local function contains_ci(pat, val)
    return pat and val and val:lower():match(pat:lower()) ~= nil
end

local function file_exists(name)
    if not name or name == "" then return false end
    local f = io.open(name, "r")
    if f then f:close(); return true end
    return false
end

local function notify(osd_text, log_text)
    if o.osd_messages then mp.osd_message(osd_text) end
    msg.info(log_text or osd_text)
end

local function make_raw(s)
    if not s then return nil end
    return s:gsub('^%s+', ''):gsub('%s+$', ''):gsub('[\n\r]+', ' ')
end

local function get_extension(path)
    return path and (path:match('%.([^%.]+)$') or 'nomatch') or 'nomatch'
end

-- Merge configured time attributes into pastable_time_attributes
table.insert(o.pastable_time_attributes, o.protocols_time_attribute)
table.insert(o.pastable_time_attributes, o.local_time_attribute)
for _, spec in ipairs(o.specific_time_attributes) do
    if not has_value(o.pastable_time_attributes, spec[2]) then
        table.insert(o.pastable_time_attributes, spec[2])
    end
end

local function format_time(seconds, sep, decimals, style)
    if decimals == nil then decimals = 3 end
    local h = math.floor(seconds / 3600)
    local m = math.floor((seconds % 3600) / 60)
    local s = seconds % 60
    if decimals == 'truncate' then
        s, decimals = math.floor(s), 0
        if style == 'timestamp' then seconds = math.floor(seconds) end
    end
    if not style or style == '' or style == 'default' then
        local sf = string.format("%%0%d.%df", 2 + (decimals > 0 and decimals + 1 or 0), decimals)
        return string.format("%02d%s%02d%s" .. sf, h, sep or ":", m, sep or ":", s)
    elseif style == 'hms' or style == 'hms-full' then
        sep = sep ~= nil and sep or " "
        local fmt = "%." .. tostring(decimals) .. "fs"
        if style == 'hms-full' or h > 0 then return string.format("%dh%s%dm%s" .. fmt, h, sep, m, sep, s)
        elseif m > 0 then return string.format("%dm%s" .. fmt, m, sep, s)
        else return string.format(fmt, s) end
    elseif style == 'timestamp' then
        return string.format("%." .. tostring(decimals) .. "f", seconds)
    elseif style == 'timestamp-concise' then
        return seconds
    end
end

local function fmt_osd(t) return format_time(t, o.osd_time_format[3], o.osd_time_format[2], o.osd_time_format[1]) end
local function fmt_copy(t) return format_time(t, o.copy_time_format[3], o.copy_time_format[2], o.copy_time_format[1]) end

local function get_path()
    local path = mp.get_property('path')
    if not path then return end
    local is_proto = starts_protocol(PROTOCOLS, path)
    local use_fn = o.prefer_filename_over_title == 'all'
        or (is_proto and o.prefer_filename_over_title == 'protocols')
        or (not is_proto and o.prefer_filename_over_title == 'local')
    local title = (mp.get_property(use_fn and 'filename' or 'media-title') or ''):gsub('"', '')
    return path, title
end

local function get_specific_attribute(target)
    if not starts_protocol(PROTOCOLS, target) then return o.local_time_attribute, '' end
    for _, spec in ipairs(o.specific_time_attributes) do
        if contains_ci(spec[1], target) then return spec[2], spec[3] end
    end
    return o.protocols_time_attribute, ''
end

local function get_time_attribute(target)
    for _, attr in ipairs(o.pastable_time_attributes) do
        if contains_ci(attr, target) then return attr end
    end
    return ''
end

local function get_clipboard()
    local native = mp.get_property("clipboard/text")
    if native and native:match("%S") then return native end
    if o.windows_paste == 'powershell' then
        local res = mp.command_native({
            name = 'subprocess', playback_only = false, capture_stdout = true,
            args = { 'powershell', '-NoProfile', '-Command', [[& {
                Trap { Write-Error -ErrorRecord $_; Exit 1 }
                $clip = Get-Clipboard -Raw -Format Text -TextFormatType UnicodeText
                if (-not $clip) { $clip = Get-Clipboard -Raw -Format FileDropList }
                $u8 = [System.Text.Encoding]::UTF8.GetBytes($clip)
                [Console]::OpenStandardOutput().Write($u8, 0, $u8.Length)
            }]] },
        })
        if res and not res.error and res.status == 0 then return res.stdout or '' end
        msg.error("Error getting Windows clipboard: " .. tostring(res and (res.error or res.status)))
        return ''
    end
    local f = io.popen(o.windows_paste, 'r')
    if not f then return '' end
    local s = f:read('*a') or ''
    f:close()
    return s
end

local function set_clipboard(text)
    local str = tostring(text or "")
    if mp.set_property("clipboard/text", str) then return end
    if o.windows_copy == 'powershell' then
        mp.command_native({
            name = 'subprocess', playback_only = false,
            args = { 'powershell', '-NoProfile', '-Command', string.format(
                "Add-Type -AssemblyName PresentationCore; [System.Windows.Clipboard]::SetText('%s')",
                str:gsub("'", "''")) },
        })
    else
        local pipe = io.popen(o.windows_copy, 'w')
        if pipe then pipe:write(str); pipe:close() end
    end
end

local function split_item(str, attr)
    if attr ~= '' and str:match('(.*)' .. attr) then
        return str:match('(.*)' .. attr), tonumber(str:match(attr .. '(%d*%.?%d*)'))
    end
    return str:match('^"(.*)"$') or str, nil
end

local function extract_embedded_url(line)
    local url = line:match("(https?://[%w%-_%.%?%.:/%+=&#%%@~%(%),!]+)")
    if url then return url end
    for _, pat in ipairs(NAKED_URL_PATS) do
        local naked = line:match(pat)
        if naked then return "https://" .. naked end
    end
    return line
end

local function parse_clipboard(text)
    if not text then return end
    local items = {}
    for line in text:gmatch("[^\n\r]+") do
        local c = extract_embedded_url(make_raw(line))
        if starts_protocol(PROTOCOLS, c) then
            for tok in c:gmatch("[^%s]+") do
                if starts_protocol(PROTOCOLS, tok) then
                    local f, t = split_item(tok, get_time_attribute(c))
                    items[#items + 1] = { f, t, get_extension(f) }
                end
            end
        else
            local f, t = split_item(c, get_time_attribute(c))
            items[#items + 1] = { f, t, get_extension(f) }
        end
    end
    if #items == 1 then return text, items[1][1], items[1][2], items end
    local raw = make_raw(text)
    local f, t = split_item(raw, get_time_attribute(raw))
    return raw, f, t, items
end

local function is_media(path, ext)
    return (file_exists(path) and has_value(o.paste_extensions, ext)) or starts_protocol(o.paste_protocols, path)
end

local function is_sub(path, ext)
    return file_exists(path) and has_value(o.paste_subtitles, ext)
end

local function seek_to_time(t, announce)
    local dur = mp.get_property_number('duration')
    local target = t + o.resume_offset
    if dur and target > dur then
        notify('Time Paste Exceeds Video Length' .. o.time_seperator .. fmt_osd(t), "The time pasted exceeds the video length:\n" .. format_time(t))
        return
    end
    if target < 0 then target = 0 end
    if announce then notify('Resumed to Pasted Time' .. o.time_seperator .. fmt_osd(t), "Resumed to the pasted time" .. o.time_seperator .. format_time(t)) end
    mp.commandv('seek', target, 'absolute', 'exact')
end

local function copy_specific(action)
    if not action then return end
    if not filePath then return notify('Failed to Copy\nNo Video Found', 'Failed to copy, no video found') end
    local payload, osd_text
    if action == 'title' then
        payload, osd_text = fileTitle, "Copied:\n" .. fileTitle
    elseif action == 'path' then
        payload, osd_text = filePath, "Copied:\n" .. filePath
    else
        local pre, post = get_specific_attribute(filePath)
        local t = mp.get_property_number('time-pos') or 0
        if action == 'timestamp' then
            payload = pre .. fmt_copy(t) .. post
            osd_text = "Copied" .. o.time_seperator .. fmt_osd(t)
        elseif action == 'path&timestamp' then
            payload = filePath .. pre .. fmt_copy(t) .. post
            osd_text = "Copied:\n" .. fileTitle .. o.time_seperator .. fmt_osd(t)
        end
    end
    if payload then
        set_clipboard(payload)
        notify(osd_text, "Copied the below into clipboard:\n" .. payload)
    end
end

local function copy()
    if not filePath then return notify('Failed to Copy\nNo Video Found', 'Failed to copy, no video found') end
    local is_proto = starts_protocol(PROTOCOLS, filePath)
    if o.copy_time_method == 'none' or o.copy_time_method == ''
        or (o.copy_time_method == 'protocols' and not is_proto)
        or (o.copy_time_method == 'local' and is_proto) then
        return copy_specific('path')
    elseif o.copy_time_method == 'specifics' then
        if is_proto then
            for _, spec in ipairs(o.specific_time_attributes) do
                if contains_ci(spec[1], filePath) then return copy_specific('path&timestamp') end
            end
        end
        return copy_specific('path')
    end
    copy_specific('path&timestamp')
end

local function report_invalid(path, ext)
    if not has_value(o.paste_extensions, ext) and not has_value(o.paste_subtitles, ext) then
        notify('Paste of this item is unsupported possibly due to configuration:\n' .. clip)
    elseif not file_exists(path) then
        notify("File Doesn't Exist:\n" .. path)
    else
        notify('Paste was ignored due to an error:\n' .. clip)
    end
end

local function load_clip_file()
    filePath = clip_file
    local suffix = clip_time and (o.time_seperator .. fmt_osd(clip_time)) or ''
    notify("Pasted:\n" .. clip_file .. suffix, "Pasted the below file into mpv:\n" .. clip_file .. (clip_time and format_time(clip_time) or ''))
    mp.commandv('loadfile', clip_file)
    clipboard_pasted = true
end

local function multipaste()
    local ignored, subs, loaded_first, added_pl = 0, 0, false, false
    if not filePath then
        for i, item in ipairs(clip_table) do
            if is_media(item[1], item[3]:lower()) then
                filePath = item[1]
                mp.commandv('loadfile', item[1])
                clipboard_pasted, loaded_first = true, true
                table.remove(clip_table, i)
                break
            end
        end
    end
    if filePath then
        for _, item in ipairs(clip_table) do
            local p, ext = item[1], item[3]:lower()
            if is_media(p, ext) then
                mp.commandv('loadfile', p, 'append-play')
                added_pl = true
            elseif is_sub(p, ext) then
                mp.commandv('sub-add', p)
                subs = subs + 1
            else
                msg.warn('Ignored item:\n' .. p)
                ignored = ignored + 1
            end
        end
    end
    local lines = {}
    if loaded_first then lines[#lines + 1] = 'Pasted: ' .. filePath end
    if subs > 0 then lines[#lines + 1] = 'Added ' .. subs .. ' Subtitle/s' end
    if added_pl then lines[#lines + 1] = 'Added Into Playlist ' .. (#clip_table - ignored - subs) .. ' item/s' end
    if ignored > 0 then lines[#lines + 1] = 'Ignored ' .. ignored .. ' Item/s' end
    notify(#lines > 0 and table.concat(lines, '\n') or ('Pasted Items Ignored or Unable To Append Into Video:\n' .. clip))
end

local function do_paste(mode, specific)
    notify("Pasting...")
    clip = get_clipboard()
    if not clip then msg.error('Error: clip is null'); return end
    clip, clip_file, clip_time, clip_table = parse_clipboard(clip)
    if #clip_table > 1 then return multipaste() end

    local ext = get_extension(clip_file):lower()
    local media, sub = is_media(clip_file, ext), is_sub(clip_file, ext)

    if not specific then
        if not filePath then
            if media then return load_clip_file()
            elseif sub then return notify('Subtitle Paste Requires Running Video:\n' .. clip_file)
            else return report_invalid(clip_file, ext) end
        end
        if sub then
            mp.commandv('sub-add', clip_file, 'select')
            return notify("Pasted Subtitle:\n" .. clip_file)
        end
    end

    if mode == 'playlist' then
        if media and (specific or filePath ~= clip_file or clip_time == nil) then
            mp.commandv('loadfile', clip_file, 'append-play')
            return notify('Pasted Into Playlist:\n' .. clip_file)
        elseif not specific and clip_time ~= nil then
            return seek_to_time(clip_time, true)
        end
    elseif mode == 'timestamp' then
        if specific and not filePath then
            return notify('Time Paste Requires Running Video' .. (clip_time and (o.time_seperator .. fmt_osd(clip_time)) or ''))
        elseif clip_time ~= nil then
            return seek_to_time(clip_time, true)
        elseif specific then
            return notify('Clipboard does not contain time for seeking:\n' .. clip)
        elseif media then
            mp.commandv('loadfile', clip_file, 'append-play')
            return notify('Pasted Into Playlist:\n' .. clip_file)
        end
    elseif mode == 'force' then
        if media and filePath ~= clip_file then return load_clip_file()
        elseif not specific and clip_time ~= nil then return seek_to_time(clip_time, true)
        elseif media and filePath == clip_file then
            if specific then return notify('Pasted file is already running:\n' .. clip) end
            mp.commandv('loadfile', clip_file, 'append-play')
            return notify('Pasted Into Playlist:\n' .. clip_file)
        end
    end
    report_invalid(clip_file, ext)
end

mp.register_event('file-loaded', function()
    filePath, fileTitle = get_path()
    if not clipboard_pasted then return end
    clipboard_pasted = false
    clip = get_clipboard()
    if not clip then return end
    clip, clip_file, clip_time, clip_table = parse_clipboard(clip)
    if #clip_table > 1 then
        for _, item in ipairs(clip_table) do
            if is_media(item[1], item[3]:lower()) then clip_file, clip_time = item[1], item[2]; break end
        end
    end
    if filePath == clip_file and clip_time ~= nil then seek_to_time(clip_time, false) end
end)

local function bind_keys(keys, name, func)
    if not keys or #keys == 0 then mp.add_key_binding(nil, name, func); return end
    for i, k in ipairs(keys) do mp.add_forced_key_binding(k, i == 1 and name or (name .. i), func) end
end

bind_keys(o.copy_keybind, 'copy', copy)
bind_keys(o.copy_specific_keybind, 'copy-specific', function() copy_specific(o.copy_specific_behavior) end)
bind_keys(o.paste_keybind, 'paste', function() do_paste(o.running_paste_behavior, false) end)
bind_keys(o.paste_specific_keybind, 'paste-specific', function() do_paste(o.paste_specific_behavior, true) end)
