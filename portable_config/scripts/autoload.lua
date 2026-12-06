-- Automatically loads playlist entries before and after the current local file (Windows).
local MAX_ENTRIES, MAX_DIR_STACK = 5000, 20

local msg = require 'mp.msg'
local options = require 'mp.options'
local utils = require 'mp.utils'

local o = {
    disabled = false,
    images = true,
    videos = true,
    audio = true,
    additional_image_exts = "",
    additional_video_exts = "",
    additional_audio_exts = "",
    ignore_hidden = true,
    same_type = false,
    directory_mode = "auto",
    ignore_patterns = "",
}

local function to_set(t)
    local s = {}
    for _, v in pairs(t) do s[v] = true end
    return s
end

local function union_into(dst, src)
    for k in pairs(src) do dst[k] = true end
    return dst
end

local DEFAULT_EXTS = {
    video = to_set { '3g2', '3gp', 'avi', 'flv', 'm2ts', 'm4v', 'mj2', 'mkv', 'mov', 'mp4', 'mpeg', 'mpg', 'ogv', 'rmvb', 'webm', 'wmv', 'y4m' },
    audio = to_set { 'aiff', 'ape', 'au', 'flac', 'm4a', 'mka', 'mp3', 'oga', 'ogg', 'ogm', 'opus', 'wav', 'wma' },
    image = to_set { 'avif', 'bmp', 'gif', 'j2k', 'jp2', 'jpeg', 'jpg', 'jxl', 'png', 'svg', 'tga', 'tif', 'tiff', 'webp' },
}

local EXTS, EXTS_VIDEO, EXTS_AUDIO, EXTS_IMAGES

local function split_escaped(list)
    local set, pos, item = {}, 1, ""
    while pos <= #list do
        local p1, p2 = list:find("%%*,", pos)
        p1, p2 = p1 or #list + 1, p2 or #list + 1
        local len = p2 - p1
        local escaped = len % 2
        item = item .. list:sub(pos, p1 - 1 + len - escaped)
        if escaped == 1 then
            item = item .. ","
        else
            set[item] = true
            item = ""
        end
        pos = p2 + 1
    end
    set[item] = true
    set[""] = nil
    return set
end

local function rebuild_extensions()
    EXTS, EXTS_VIDEO, EXTS_AUDIO, EXTS_IMAGES = {}, {}, {}, {}
    if o.videos then union_into(EXTS, union_into(union_into(EXTS_VIDEO, DEFAULT_EXTS.video), o.additional_video_exts)) end
    if o.audio then union_into(EXTS, union_into(union_into(EXTS_AUDIO, DEFAULT_EXTS.audio), o.additional_audio_exts)) end
    if o.images then union_into(EXTS, union_into(union_into(EXTS_IMAGES, DEFAULT_EXTS.image), o.additional_image_exts)) end
end

local function validate_dir_mode()
    if o.directory_mode ~= "recursive" and o.directory_mode ~= "lazy" and o.directory_mode ~= "ignore" then
        o.directory_mode = nil
    end
end

local function parse_lists(v, a, i, p)
    if v then o.additional_video_exts = split_escaped(o.additional_video_exts) end
    if a then o.additional_audio_exts = split_escaped(o.additional_audio_exts) end
    if i then o.additional_image_exts = split_escaped(o.additional_image_exts) end
    if p then o.ignore_patterns = split_escaped(o.ignore_patterns) end
end

options.read_options(o, nil, function(list)
    parse_lists(list.additional_video_exts, list.additional_audio_exts, list.additional_image_exts, list.ignore_patterns)
    if list.videos or list.additional_video_exts or list.audio or list.additional_audio_exts or list.images or list.additional_image_exts then
        rebuild_extensions()
    end
    if list.directory_mode then validate_dir_mode() end
end)

parse_lists(true, true, true, true)
rebuild_extensions()
validate_dir_mode()

local function get_ext(path)
    return (path:match("%.([^%.]+)$") or "nomatch"):lower()
end

local function is_ignored(file)
    for pat in pairs(o.ignore_patterns) do
        if file:match(pat) then return true end
    end
    return false
end

local function alphanumsort(names)
    local function padnum(n, d)
        return #d > 0 and ("%03d%s%.12f"):format(#n, n, tonumber(d) / (10 ^ #d)) or ("%03d%s"):format(#n, n)
    end
    local tuples = {}
    for i, f in ipairs(names) do
        tuples[i] = { f:lower():gsub("0*(%d+)%.?(%d*)", padnum), f }
    end
    table.sort(tuples, function(a, b)
        return a[1] == b[1] and #b[2] < #a[2] or a[1] < b[1]
    end)
    for i, t in ipairs(tuples) do names[i] = t[2] end
    return names
end

local function add_files(files)
    local oldcount = mp.get_property_number("playlist-count", 1)
    for i = 1, #files do
        mp.commandv("loadfile", files[i][1], "append")
        mp.commandv("playlist-move", oldcount + i - 1, files[i][2])
    end
end

local autoloaded, autoloaded_dir
local added_entries = {}

local function scan_dir(path, current_file, dir_mode, depth, total, extensions)
    if depth == MAX_DIR_STACK then return end
    msg.trace("scanning: " .. path)
    local prefix = path == "." and "" or path
    local files, dirs = {}, {}

    for _, v in ipairs(utils.readdir(path, "files") or {}) do
        if prefix .. v == current_file or (not (o.ignore_hidden and v:match("^%.")) and not is_ignored(v) and extensions[get_ext(v)]) then
            files[#files + 1] = v
        end
    end
    if dir_mode ~= "ignore" then
        for _, d in ipairs(utils.readdir(path, "dirs") or {}) do
            if not (o.ignore_hidden and d:match("^%.")) then dirs[#dirs + 1] = d end
        end
    end

    alphanumsort(files)
    alphanumsort(dirs)

    for _, f in ipairs(files) do total[#total + 1] = prefix .. f end
    if dir_mode == "recursive" then
        for _, d in ipairs(dirs) do
            scan_dir(prefix .. d .. "\\", current_file, dir_mode, depth + 1, total, extensions)
        end
    else
        for _, d in ipairs(dirs) do total[#total + 1] = prefix .. d end
    end
end

local function find_and_add_entries()
    if o.disabled or mp.get_property_native("playback-abort") then return end
    local path = mp.get_property("path", "")
    if path:find("^%a[%w%+%-%.]*://") then return end

    local dir, filename = utils.split_path(path)
    if #dir == 0 then return end
    local info = utils.file_info(path)
    if info and info.is_dir then return end

    local pl_count = mp.get_property_number("playlist-count", 1)
    if pl_count > 1 and autoloaded == nil then return end
    if pl_count == 1 then
        autoloaded, autoloaded_dir, added_entries = true, dir, {}
    end

    local ext = get_ext(filename)
    local extensions = EXTS
    if o.same_type then
        extensions = EXTS_VIDEO[ext] and EXTS_VIDEO or (EXTS_AUDIO[ext] and EXTS_AUDIO or (EXTS_IMAGES[ext] and EXTS_IMAGES or nil))
    end
    if not extensions then return end

    local pl = mp.get_property_native("playlist", {})
    local pl_current = mp.get_property_number("playlist-pos-1", 1)
    local files = {}
    scan_dir(autoloaded_dir, path, o.directory_mode or mp.get_property("directory-mode", "lazy"), 0, files, extensions)

    local current
    for i = 1, #files do
        if files[i] == path then current = i; break end
    end
    if not current then return end

    for _, entry in ipairs(pl) do added_entries[entry.filename] = true end
    added_entries[path] = true

    local append = { [-1] = {}, [1] = {} }
    for dir_step = -1, 1, 2 do
        for i = 1, MAX_ENTRIES do
            local file = files[current + i * dir_step]
            if not file or file[1] == "." then break end
            if not added_entries[file] then
                if dir_step == -1 then
                    table.insert(append[-1], 1, { file, pl_current - i + 1 })
                elseif pl_count > 1 then
                    append[1][#append[1] + 1] = { file, pl_current + i - 1 }
                else
                    mp.commandv("loadfile", file, "append")
                end
                added_entries[file] = true
            end
        end
        if pl_count == 1 and dir_step == -1 and #append[-1] > 0 then
            for _, item in ipairs(append[-1]) do mp.commandv("loadfile", item[1], "append") end
            mp.commandv("playlist-move", 0, current)
        end
    end

    if pl_count > 1 then
        add_files(append[1])
        add_files(append[-1])
    end
end

mp.register_event("start-file", find_and_add_entries)
mp.observe_property("idle-active", "bool", function(_, idle)
    if idle then autoloaded, autoloaded_dir, added_entries = nil, nil, {} end
end)
