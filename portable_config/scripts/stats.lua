-- Traditional Chinese OSD Media Stats Overlay (Windows MPV v0.42+)
local mp = require 'mp'
local utils = require 'mp.utils'
local input = require 'mp.input'

local o = {
    key_page_1 = "1", key_page_2 = "2", key_page_3 = "3", key_page_4 = "4", key_page_5 = "5", key_page_0 = "0",
    key_scroll_up = "UP", key_scroll_down = "DOWN", key_search = "/", key_exit = "ESC", scroll_lines = 1,
    duration = 4, redraw_delay = 1, filter_params_max_length = 100, file_tag_max_length = 128,
    file_tag_max_count = 16, track_info_selected_only = true,
    plot_cache = true, plot_bg_border_color = "3282FF", plot_bg_color = "141418", plot_color = "3282FF",
    plot_bg_border_width = 1.0, font = "Microsoft JhengHei", font_mono = "Consolas", font_size = 19, font_color = "F2F4F8",
    border_size = 1.35, border_color = "101014", shadow_x_offset = math.huge, shadow_y_offset = math.huge,
    shadow_color = "", alpha = "0A", vidscale = "auto",
    nl = "\\N", indent = "\\h\\h\\h\\h\\h", prefix_sep = "\\h\\h",
    b1 = "{\\b1}", b0 = "{\\b0}", it1 = "{\\i1}", it0 = "{\\i0}",
}

local update_scale
require "mp.options".read_options(o, nil, function() update_scale() end)

local format, max, min = string.format, math.max, math.min
local font_size, border_size = o.font_size, o.border_size
local shadow_x_offset, shadow_y_offset, plot_bg_border_width = o.shadow_x_offset, o.shadow_y_offset, o.plot_bg_border_width
local display_timer, cache_recorder_timer, cache_ahead_buf, cache_speed_buf, searched_text, kbinfo_lines
local curr_page, pages, scroll_bound, property_cache = o.key_page_1, {}, false, {}
local ass_start, ass_stop = mp.get_property_osd("osd-ass-cc/0"), mp.get_property_osd("osd-ass-cc/1")
local process_key_binding, add_page_bindings, remove_page_bindings

local function get_property_cached(name, def) return property_cache[name] ~= nil and property_cache[name] or def end
local function graph_add_value(g, v) g.pos = (g.pos % g.len) + 1; g[g.pos] = v; g.max = max(g.max, v) end
local function no_ASS(t) return ass_stop .. t .. ass_start end
local function bold(t) return o.b1 .. t .. o.b0 end
local function it(t) return o.it1 .. t .. o.it0 end

local function text_style()
    local s = "{\\r\\an7\\fs" .. font_size .. "\\bord" .. border_size
    if o.font ~= "" then s = s .. "\\fn" .. o.font end
    if o.font_color ~= "" then s = s .. "\\1c&H" .. o.font_color .. "&\\1a&H" .. o.alpha .. "&" end
    if o.border_color ~= "" then s = s .. "\\3c&H" .. o.border_color .. "&\\3a&H" .. o.alpha .. "&" end
    if o.shadow_color ~= "" then s = s .. "\\4c&H" .. o.shadow_color .. "&\\4a&H" .. o.alpha .. "&" end
    if o.shadow_x_offset < math.huge then s = s .. "\\xshad" .. shadow_x_offset end
    if o.shadow_y_offset < math.huge then s = s .. "\\yshad" .. shadow_y_offset end
    return s .. "}"
end

local function generate_graph(values, i, len, v_max, v_avg, scale, x_tics)
    if not values[i] then return "" end
    local x_max, y_max, x = (len - 1) * x_tics, font_size * 0.66, 0
    if v_max > 0 then
        if v_avg and v_avg > 0 then scale = min(scale, v_max / (2 * v_avg)) end
        scale = scale * y_max / v_max
    end
    local s = {format("m 0 0 n %f %f l ", x, y_max - scale * values[i])}
    i = ((i - 2) % len) + 1
    for _ = 1, len - 1 do
        if values[i] then x = x - x_tics; s[#s + 1] = format("%f %f ", x, y_max - scale * values[i]) end
        i = ((i - 2) % len) + 1
    end
    s[#s + 1] = format("%f %f %f %f", x, y_max, 0, y_max)
    local bg = format("{\\bord%f}{\\3c&H%s&}{\\1c&H%s&}m 0 %f l %f %f %f 0 0 0",
        plot_bg_border_width, o.plot_bg_border_color, o.plot_bg_color, y_max, x_max, y_max, x_max)
    return format("%s{\\rDefault}{\\pbo%f}{\\shad0}{\\alpha&H00}{\\p1}%s{\\p0}{\\bord0}{\\1c&H%s}{\\p1}%s{\\p0}%s",
        o.prefix_sep, border_size, bg, o.plot_color, table.concat(s), text_style())
end

local function append(s, str, attr)
    if not str then return false end
    attr = attr or {}
    local pfx = attr.prefix or ""
    pfx = attr.no_prefix_markup and pfx or bold(pfx)
    local nl = attr.nl or o.nl
    local idx = #s + (nl == "" and 0 or 1)
    s[idx] = (s[idx] or "") .. format("%s%s%s%s%s%s", nl, attr.indent or o.indent, pfx, attr.prefix_sep or o.prefix_sep, no_ASS(str), attr.suffix or "")
    return true
end

local function append_property(s, prop, attr, excluded, cached)
    excluded = excluded or {[""] = true}
    local ret = cached and get_property_cached(prop) or mp.get_property_osd(prop)
    if not ret or excluded[ret] then return false end
    return append(s, ret, attr)
end

local function sorted_keys(t, comp_fn)
    local keys = {}
    for k in pairs(t) do keys[#keys + 1] = k end
    table.sort(keys, comp_fn)
    return keys
end

local function scroll_hint(search)
    local hint = format("(滾動: %s/%s%s)", o.key_scroll_up, o.key_scroll_down, search and ("，搜尋: " .. o.key_search) or "")
    return format(" {\\fs%s}%s{\\fs%s}", font_size * 0.66, hint, font_size)
end

local function append_codec(s, track, attr)
    if not track or not append(s, track["codec-desc"], attr) then return false end
    local tag = {prefix = "[", nl = "", indent = " ", prefix_sep = "", no_prefix_markup = true, suffix = "]"}
    append(s, track["codec-profile"], tag)
    if track["codec"] ~= track["decoder"] then append(s, track["decoder"], tag) end
    return true
end

local function append_perfdata(header, s, dedicated_page)
    local vo_p = mp.get_property_native("vo-passes")
    if not vo_p then return end
    local last_s, avg_s, peak_s = {}, {}, {}
    for frame, data in pairs(vo_p) do
        last_s[frame], avg_s[frame], peak_s[frame] = 0, 0, 0
        for _, pass in ipairs(data) do
            last_s[frame], avg_s[frame], peak_s[frame] = last_s[frame] + pass["last"], avg_s[frame] + pass["avg"], peak_s[frame] + pass["peak"]
        end
    end
    local function pp(i) return format("%5d", i / 1000) end
    local function pct(n, m)
        local i = m > 0 and (tonumber(n) / m) or 0
        return format("{\\b%d}%3d%%{\\b0}", (700 * math.sqrt(i)) + 200, i * 100)
    end
    local fs_s, fs_n = format("{\\fs%s}", font_size * 0.66), format("{\\fs%s}", font_size)
    local fn, fn_m = format("{\\fn%s}", o.font), format("{\\fn%s}", o.font_mono)
    local h = dedicated_page and header or s
    h[#h + 1] = format("%s%s%s%s%s(last/average/peak μs)%s%s",
        dedicated_page and "" or o.nl, dedicated_page and "" or o.indent, bold("Frame Timings:"), o.prefix_sep, fs_s, fs_n, dedicated_page and scroll_hint() or "")
    for _, frame in ipairs(sorted_keys(vo_p)) do
        local f = "%s%s%s%s%s / %s / %s %s%s%s%s%s%s"
        if dedicated_page then
            s[#s + 1] = format("%s%s%s:", o.nl, o.indent, bold(frame:gsub("^%l", string.upper)))
            for _, pass in ipairs(vo_p[frame]) do
                s[#s + 1] = format(f, o.nl, o.indent, o.indent, fn_m, pp(pass["last"]), pp(pass["avg"]), pp(pass["peak"]),
                    o.prefix_sep .. "\\h", pct(pass["last"], last_s[frame]), fn, o.prefix_sep, o.prefix_sep, pass["desc"])
            end
            s[#s + 1] = format(f, o.nl, o.indent, o.indent, fn_m, pp(last_s[frame]), pp(avg_s[frame]), pp(peak_s[frame]), o.prefix_sep, bold("Total"), fn, "", "", "")
        else
            s[#s + 1] = format(f, o.nl, o.indent, o.indent, fn_m, pp(last_s[frame]), pp(avg_s[frame]), pp(peak_s[frame]), "", "", fn, o.prefix_sep, o.prefix_sep, frame:gsub("^%l", string.upper))
        end
    end
end

local cmd_prefixes = {
    osd_auto=1, no_osd=1, osd_bar=1, osd_msg=1, osd_msg_bar=1, raw=1, sync=1, async=1, expand_properties=1,
    repeatable=1, nonrepeatable=1, nonscalable=1, set=1, add=1, multiply=1, toggle=1, cycle=1, cycle_values=1, ["!reverse"]=1, change_list=1,
}
local name_prefixes = { define=1, delete=1, enable=1, disable=1, dump=1, write=1, drop=1, revert=1, ab=1, hr=1, secondary=1, current=1 }

local function cmd_subject(cmd)
    cmd = cmd:gsub(";.*", ""):gsub("%-", "_")
    local TOKEN, tok, subw = '^%s*["\']?([%w_!]*)'
    repeat tok, cmd = cmd:match(TOKEN .. '["\']?(.*)') until not cmd_prefixes[tok]
    local sname = tok == "script_message_to" and cmd:match(TOKEN) or tok == "script_binding" and cmd:match(TOKEN .. "/")
    if sname and sname ~= "" then return "script: " .. sname end
    repeat subw, tok = tok:match("([^_]*)_?(.*)") until tok == "" or not name_prefixes[subw]
    return #subw > 1 and subw or "[unknown]"
end

local function keyname_cells(k)
    local klen = #k
    if klen > 1 and k:byte(klen) >= 0x80 then
        repeat klen = klen - 1 until klen == 1 or k:byte(klen) >= 0xc0
    end
    return klen
end

local function get_kbinfo_lines()
    local active, ordered, kspaces = {}, {}, ""
    for _, b in pairs(mp.get_property_native("input-bindings", {})) do
        if b.priority >= 0 and (not active[b.key] or (active[b.key].is_weak and not b.is_weak)
            or (b.is_weak == active[b.key].is_weak and b.priority > active[b.key].priority))
            and not b.cmd:find("script-binding stats/__forced_", 1, true) and b.section ~= "input_forced_console" then
            active[b.key] = b
        end
    end
    for _, b in pairs(active) do
        b.subject = cmd_subject(b.cmd)
        if b.subject ~= "ignore" and (searched_text == nil or (b.key .. b.cmd .. (b.comment or "")):lower():find(searched_text, 1, true)) then
            ordered[#ordered + 1] = b
            _, _, b.mods = b.key:find("(.*)%+.")
            _, b.mods_count = b.key:gsub("%+.", "")
            if #b.key > #kspaces then kspaces = string.rep(" ", #b.key) end
        end
    end
    table.sort(ordered, function(a, b)
        if a.subject ~= b.subject then return a.subject < b.subject end
        if a.mods_count ~= b.mods_count then return a.mods_count < b.mods_count end
        if a.mods ~= b.mods then return a.mods < b.mods end
        if #a.key ~= #b.key then return #a.key < #b.key end
        if a.key:lower() ~= b.key:lower() then return a.key:lower() < b.key:lower() end
        return a.key > b.key
    end)
    local LTR = string.char(0xE2, 0x80, 0x8E)
    local kpre = format("{\\q2\\fn%s}%s", o.font_mono, LTR)
    local kpost = format(" {\\fn%s}", o.font)
    local spre = format("{\\q2\\fn%s}%s   {\\fn%s}{\\fs%d\\u1}", o.font_mono, kspaces, o.font, 1.3 * font_size)
    local spost = format("{\\u0\\fs%d}%s", font_size, text_style())
    local lines, subject = {}, nil
    for _, b in ipairs(ordered) do
        if b.subject ~= subject then
            subject = b.subject
            append(lines, "", {})
            append(lines, "", {prefix = spre .. subject .. spost})
        end
        local cmd = b.comment and (b.cmd .. "  # " .. b.comment) or b.cmd
        append(lines, cmd, {prefix = kpre .. no_ASS(kspaces:sub(keyname_cells(b.key)) .. b.key) .. kpost})
    end
    return lines
end

local function append_display_sync(s)
    if not mp.get_property_bool("display-sync-active", false) then return end
    local sp2 = o.prefix_sep .. o.prefix_sep
    if append_property(s, "video-speed-correction", {prefix = "DS:"}) then
        append_property(s, "audio-speed-correction", {prefix = "/", nl = "", indent = " ", prefix_sep = " ", no_prefix_markup = true})
    else
        append_property(s, "audio-speed-correction", {prefix = "DS:" .. o.prefix_sep .. " - / ", prefix_sep = ""})
    end
    append_property(s, "mistimed-frame-count", {prefix = "錯時幀:", nl = "", indent = sp2})
    append_property(s, "vo-delayed-frame-count", {prefix = "延遲幀:", nl = "", indent = sp2})
    local vr = append_property(s, "vsync-ratio", {prefix = "垂直同步比率:"})
    append_property(s, "vsync-jitter", {prefix = "垂直同步抖動:", nl = vr and "" or o.nl, indent = vr and sp2})
end

local function append_filters(s, prop, prefix)
    local length, filters = 0, {}
    for _, f in ipairs(mp.get_property_native(prop, {})) do
        local n = (f.label and ("@" .. f.label .. ": ") or "") .. f.name .. (f.enabled == false and " (disabled)" or "")
        local p = {}
        for _, k in ipairs(sorted_keys(f.params)) do p[#p + 1] = k .. "=" .. f.params[k] end
        local ps = #p > 0 and (" [" .. table.concat(p, " ") .. "]") or ""
        length = length + #n + #ps
        filters[#filters + 1] = no_ASS(n) .. it(no_ASS(ps))
    end
    if #filters > 0 then
        local sep = o.nl .. o.indent .. o.indent
        s[#s + 1] = o.nl .. o.indent .. bold(prefix) .. o.prefix_sep .. (length < o.filter_params_max_length and table.concat(filters, ", ") or (sep .. table.concat(filters, sep)))
    end
end

local function add_file(s, print_cache, print_tags)
    append(s, "", {prefix = "檔案:", nl = "", indent = ""})
    append_property(s, "filename", {prefix_sep = "", nl = "", indent = ""})
    if mp.get_property_osd("filename") ~= mp.get_property_osd("media-title") then
        append_property(s, "media-title", {prefix = "標題:"})
    end
    if print_tags then
        append_property(s, "duration", {prefix = "時長:"})
        local shown = 0
        for _, tag in ipairs(mp.get_property_native("display-tags") or {}) do
            local v = mp.get_property("metadata/by-key/" .. tag)
            if tag ~= "Title" and shown < o.file_tag_max_count and v and #v < o.file_tag_max_length then
                append(s, v, {prefix = tag:gsub("_", " ") .. ":"}); shown = shown + 1
            end
        end
    end
    local editions, edition = mp.get_property_number("editions"), mp.get_property_number("current-edition")
    local ed_cond = edition and editions and editions > 1
    if ed_cond then
        append_property(s, "edition-list/" .. edition .. "/title", {prefix = "版本:"})
        append_property(s, "edition-list/count", {prefix = "(" .. (edition + 1) .. "/", suffix = ")", nl = "", indent = " ", prefix_sep = " ", no_prefix_markup = true})
    end
    local ch = mp.get_property_number("chapter")
    if ch and ch >= 0 then
        append_property(s, "chapter-list/" .. ch .. "/title", {prefix = "章節:", nl = ed_cond and "" or o.nl})
        append_property(s, "chapter-list/count", {prefix = "(" .. (ch + 1) .. " /", suffix = ")", nl = "", indent = " ", prefix_sep = " ", no_prefix_markup = true})
    end
    local fs = append_property(s, "file-size", {prefix = "檔案大小:"})
    append_property(s, "file-format", {prefix = "格式/協定:", nl = fs and "" or o.nl, indent = fs and (o.prefix_sep .. o.prefix_sep)})
    if not print_cache then return end
    local dc = (mp.get_property_native("demuxer-cache-state", {})["fw-bytes"]) or 0
    local ds = mp.get_property_number("demuxer-cache-duration", 0)
    if dc + ds > 0 then
        append(s, utils.format_bytes_humanized(dc), {prefix = "總快取:"})
        append(s, format("%.1f", ds), {prefix = "(", suffix = " sec)", nl = "", no_prefix_markup = true, prefix_sep = "", indent = o.prefix_sep})
    end
end

local function crop_noop(w, h, r) return r["crop-x"] == 0 and r["crop-y"] == 0 and r["crop-w"] == w and r["crop-h"] == h end
local function crop_equal(r, ro) return r["crop-x"] == ro["crop-x"] and r["crop-y"] == ro["crop-y"] and r["crop-w"] == ro["crop-w"] and r["crop-h"] == ro["crop-h"] end

local function append_resolution(s, r, prefix, w_prop, h_prop, video_res)
    if not r then return end
    w_prop, h_prop = w_prop or "w", h_prop or "h"
    if not append(s, r[w_prop], {prefix = prefix}) then return end
    append(s, r[h_prop], {prefix = "x", nl = "", indent = " ", prefix_sep = " ", no_prefix_markup = true})
    local rk, nk = video_res and "sar" or "aspect", video_res and "sar-name" or "aspect-name"
    if r[rk] ~= nil then
        append(s, format("%.2f:1", r[rk]), {prefix = "", nl = "", indent = "", no_prefix_markup = true})
        append(s, r[nk], {prefix = "(", suffix = ")", nl = "", indent = " ", prefix_sep = "", no_prefix_markup = true})
    end
    if r["s"] then append(s, format("%.2f", r["s"]), {prefix = "(", suffix = "x)", nl = "", indent = o.prefix_sep, prefix_sep = "", no_prefix_markup = true}) end
    if r["crop-w"] and (not video_res or not crop_noop(r[w_prop], r[h_prop], r)) then
        append(s, format("[x: %d, y: %d, w: %d, h: %d]", r["crop-x"], r["crop-y"], r["crop-w"], r["crop-h"]), {prefix = "", nl = "", indent = "", no_prefix_markup = true})
    end
end

local function pq_eotf(x)
    if not x then return x end
    x = x ^ (4096 / (2523 * 128))
    return (max(x - 3424 / 4096, 0) / (2413 / 128 - 2392 / 128 * x)) ^ (16384 / 2610) * 10000
end

local function append_hdr(s, hdr, video_out)
    if not hdr then return end
    local sp2 = o.prefix_sep .. o.prefix_sep
    local function diff(v, t) return v and math.abs(v - t) > 1e-4 end
    local dml = diff(hdr["min-luma"], 0.203) or diff(hdr["max-luma"], 203)
    local cll, fall = (hdr["max-cll"] or 0) > 0, (hdr["max-fall"] or 0) > 0
    if dml or cll or fall then
        local ind = ""
        append(s, "", {prefix = video_out and "" or "HDR10:", prefix_sep = video_out and "" or nil})
        if dml then
            hdr["min-luma"] = hdr["min-luma"] <= 1e-6 and 0 or hdr["min-luma"]
            append(s, format("%.2g / %.0f", hdr["min-luma"], hdr["max-luma"]), {prefix = video_out and "顯示:" or "母帶顯示器:", suffix = " cd/m²", nl = "", indent = ind})
            ind = sp2
        end
        if cll then append(s, format("%.0f", hdr["max-cll"]), {prefix = "MaxCLL:", suffix = " cd/m²", nl = "", indent = ind}); ind = sp2 end
        if fall then append(s, hdr["max-fall"], {prefix = "MaxFALL:", suffix = " cd/m²", nl = "", indent = ind}) end
    end
    if hdr["scene-max-r"] or hdr["scene-max-g"] or hdr["scene-max-b"] or hdr["scene-avg"] then
        append(s, "", {prefix = "HDR10+:"})
        append(s, format("%.1f / %.1f / %.1f", hdr["scene-max-r"] or 0, hdr["scene-max-g"] or 0, hdr["scene-max-b"] or 0), {prefix = "MaxRGB:", suffix = " cd/m²", nl = "", indent = ""})
        append(s, format("%.1f", hdr["scene-avg"] or 0), {prefix = "Avg:", suffix = " cd/m²", nl = "", indent = sp2})
    end
    if hdr["max-pq-y"] and hdr["avg-pq-y"] then
        append(s, "", {prefix = "PQ(Y):"})
        append(s, format("%.2f cd/m² (%.2f%% PQ)", pq_eotf(hdr["max-pq-y"]), hdr["max-pq-y"] * 100), {prefix = "Max:", nl = "", indent = ""})
        append(s, format("%.2f cd/m² (%.2f%% PQ)", pq_eotf(hdr["avg-pq-y"]), hdr["avg-pq-y"] * 100), {prefix = "Avg:", nl = "", indent = sp2})
    end
end

local function append_img_params(s, r, ro)
    if not r then return end
    append_resolution(s, r, "解析度:", "w", "h", true)
    if ro and (r["w"] ~= ro["dw"] or r["h"] ~= ro["dh"]) then
        if ro["crop-w"] and (crop_noop(r["w"], r["h"], ro) or crop_equal(r, ro)) then ro["crop-w"] = nil end
        append_resolution(s, ro, "輸出解析度:", "dw", "dh")
    end
    local ind = o.prefix_sep .. o.prefix_sep
    r = ro or r
    append(s, r["hw-pixelformat"] or r["pixelformat"], {prefix = "像素格式:"})
    append(s, r["colorlevels"], {prefix = "色階範圍:", nl = "", indent = ind})
    if r["chroma-location"] and r["chroma-location"] ~= "unknown" then append(s, r["chroma-location"], {prefix = "色度位置:", nl = "", indent = ind}) end
    append(s, r["colormatrix"], {prefix = "色彩矩陣:"})
    if r["prim-red-x"] or r["prim-red-y"] or r["prim-green-x"] or r["prim-green-y"] or r["prim-blue-x"] or r["prim-blue-y"] or r["prim-white-x"] or r["prim-white-y"] then
        append(s, format("[%.3f %.3f, %.3f %.3f, %.3f %.3f, %.3f %.3f]",
            r["prim-red-x"] or 0, r["prim-red-y"] or 0, r["prim-green-x"] or 0, r["prim-green-y"] or 0,
            r["prim-blue-x"] or 0, r["prim-blue-y"] or 0, r["prim-white-x"] or 0, r["prim-white-y"] or 0),
            {prefix = "原色空間:", nl = "", indent = ind})
        append(s, r["primaries"], {prefix = "in", nl = "", indent = " ", prefix_sep = " ", no_prefix_markup = true})
    else
        append(s, r["primaries"], {prefix = "原色空間:", nl = "", indent = ind})
    end
    append(s, r["gamma"], {prefix = "轉移特性(Gamma):", nl = "", indent = ind})
end

local function append_fps(s, prop, eprop)
    local fps, efps = mp.get_property_osd(prop), mp.get_property_osd(eprop)
    local single = eprop == "" or (fps ~= "" and efps ~= "" and fps == efps)
    local unit = prop == "display-fps" and " Hz" or " fps"
    local pfx, nl, ind = prop == "display-fps" and "螢幕更新率:" or "幀率:", o.nl, o.indent
    if fps ~= "" and append(s, fps, {prefix = pfx, suffix = unit .. (single and "" or " (指定)")}) then pfx, nl, ind = "", "", "" end
    if not single and efps ~= "" then append(s, efps, {prefix = pfx, suffix = unit .. " (估算)", nl = nl, indent = ind}) end
end

local function add_video_out(s)
    local vo = mp.get_property_native("current-vo")
    if not vo then return end
    append(s, "", {prefix = "顯示:", nl = o.nl .. o.nl, indent = ""})
    append(s, vo, {prefix_sep = "", nl = "", indent = ""})
    append_property(s, "display-names", {prefix_sep = "", prefix = "(", suffix = ")", no_prefix_markup = true, nl = "", indent = " "}, nil, true)
    append(s, mp.get_property_native("current-gpu-context"), {prefix = "渲染上下文:", nl = "", indent = o.prefix_sep .. o.prefix_sep})
    append_property(s, "avsync", {prefix = "影音同步差:"})
    append_fps(s, "display-fps", "estimated-display-fps")
    if append_property(s, "decoder-frame-drop-count", {prefix = "丟幀數:", suffix = " (解碼器)"}) then
        append_property(s, "frame-drop-count", {suffix = " (輸出)", nl = "", indent = ""})
    end
    append_display_sync(s)
    append_perfdata(nil, s, false)
    if mp.get_property_native("deinterlace-active") then append_property(s, "deinterlace", {prefix = "去交錯:"}) end
    local od, rt = mp.get_property_native("osd-dimensions"), mp.get_property_native("video-target-params")
    local r = rt or {}
    r["s"] = not mp.get_property_native("fullscreen") and get_property_cached("current-window-scale") or nil
    r["crop-x"], r["crop-y"], r["crop-w"], r["crop-h"] = od["ml"], od["mt"], od["w"] - od["ml"] - od["mr"], od["h"] - od["mt"] - od["mb"]
    if not rt then r["w"], r["h"] = r["crop-w"], r["crop-h"]; append_resolution(s, r, "解析度:", "w", "h", true); return end
    append_img_params(s, r)
    append_hdr(s, r, true)
end

local function add_video(s)
    local r, ro = mp.get_property_native("video-params"), mp.get_property_native("video-out-params")
    r = r or ro
    if not r then return end
    local track = mp.get_property_native("current-tracks/video")
    append(s, "", {prefix = (track and track.image) and "圖片:" or "視訊:", nl = o.nl .. o.nl, indent = ""})
    if append_codec(s, track, {prefix_sep = "", nl = "", indent = ""}) then
        append_property(s, "hwdec-current", {prefix = "硬體解碼:", nl = "", indent = o.prefix_sep .. o.prefix_sep}, {no = true, [""] = true}, true)
    end
    if mp.get_property_native("current-tracks/video/image") == false then append_fps(s, "container-fps", "estimated-vf-fps") end
    append_img_params(s, r, ro)
    append_hdr(s, ro)
    append_property(s, "video-bitrate", {prefix = "位元率:"})
    append_filters(s, "vf", "視訊濾鏡:")
end

local function add_audio(s)
    local r = mp.get_property_native("audio-params")
    local ro = mp.get_property_native("audio-out-params") or r
    r = r or ro
    if not r then return end
    local function merge(prop)
        local a, b = r[prop] or ro[prop], ro[prop] or r[prop]
        return (a == b or a == nil) and a or (a .. " ➜ " .. b)
    end
    local sp2 = o.prefix_sep .. o.prefix_sep
    append(s, "", {prefix = "音訊:", nl = o.nl .. o.nl, indent = ""})
    append_codec(s, mp.get_property_native("current-tracks/audio"), {prefix_sep = "", nl = "", indent = ""})
    append_property(s, "current-ao", {prefix = "音訊輸出:", nl = "", indent = sp2})
    local dev = append_property(s, "audio-device", {prefix = "音訊裝置:"})
    append_property(s, "ao-volume", {prefix = "輸出音量:", suffix = "%" .. (mp.get_property_native("ao-mute") and " (Muted)" or ""), nl = dev and "" or o.nl, indent = dev and sp2})
    if math.abs(mp.get_property_native("audio-delay") or 0) > 1e-6 then append_property(s, "audio-delay", {prefix = "音訊延遲:"}) end
    local cc = append(s, merge("channel-count"), {prefix = "聲道數:"})
    append(s, merge("format"), {prefix = "取樣格式:", nl = cc and "" or o.nl, indent = cc and sp2})
    append(s, merge("samplerate"), {prefix = "取樣率:", suffix = " Hz"})
    append_property(s, "audio-bitrate", {prefix = "位元率:"})
    append_filters(s, "af", "音訊濾鏡:")
end

local function finalize_page(header, content, apply_scroll)
    local from, to = 1, #content
    if apply_scroll then
        local max_lines = 40 - #header
        from = max(1, min(pages[curr_page].offset or 1, #content))
        to = min(#content, from + max_lines - 1)
        pages[curr_page].offset = from
    end
    return table.concat(header) .. table.concat(content, "", from, to), from
end

local function default_stats()
    local s = {text_style()}
    add_file(s, true, false); add_video_out(s); add_video(s); add_audio(s)
    return finalize_page({}, s, false)
end

local function vo_stats()
    local h, c = {text_style()}, {}
    append_perfdata(h, c, true)
    return finalize_page({table.concat(h)}, c, true)
end

local function keybinding_info(after_scroll)
    local h = {text_style()}
    append(h, "", {prefix = pages[o.key_page_4].desc .. ":" .. scroll_hint(true), nl = "", indent = ""})
    if not kbinfo_lines or not after_scroll then kbinfo_lines = get_kbinfo_lines() end
    return finalize_page({table.concat(h)}, kbinfo_lines, true)
end

local function float2rational(x)
    local m00, m01, m10, m11, a = 1, 0, 0, 1, math.floor(x)
    local frac = x - a
    while m10 * a + m11 <= 100000 do
        m00, m01, m10, m11 = m00 * a + m01, m00, m10 * a + m11, m10
        if frac == 0 then break end
        x = 1 / frac; a = math.floor(x); frac = x - a
    end
    return m00, m10
end

local TRACK_TYPES = {video = "視訊軌", audio = "音訊軌", sub = "字幕軌", image = "圖片"}
local TRACK_FLAGS = {
    {"default","預設"}, {"forced","強制"}, {"dependent","附屬"}, {"visual-impaired","視障輔助"},
    {"hearing-impaired","聽障輔助"}, {"original","原始"}, {"commentary","旁白解說"},
    {"image","圖片"}, {"albumart","專輯封面"}, {"external","外部"},
}

local function add_track(c, t, i)
    if not t then return end
    local sp2 = o.prefix_sep .. o.prefix_sep
    local tname = t.image and "圖片" or (TRACK_TYPES[t.type] or (t.type:sub(1, 1):upper() .. t.type:sub(2)))
    append(c, "", {prefix = tname .. ":", nl = o.nl .. o.nl, indent = ""})
    append(c, t["title"], {prefix_sep = "", nl = "", indent = ""})
    append(c, t["id"], {prefix = "ID:"})
    append(c, t["src-id"], {prefix = "解封裝器 ID:", nl = "", indent = sp2})
    append(c, t["program-id"], {prefix = "節目 ID:", nl = "", indent = sp2})
    append(c, t["ff-index"], {prefix = "FFmpeg 索引:", nl = "", indent = sp2})
    append(c, t["external-filename"], {prefix = "檔案:"})
    local fl = {}
    for _, f in ipairs(TRACK_FLAGS) do if t[f[1]] then fl[#fl + 1] = f[2] end end
    if #fl > 0 then append(c, table.concat(fl, ", "), {prefix = "旗標屬性:"}) end
    append_codec(c, t, {prefix = "編碼格式:"})
    append(c, t["lang"], {prefix = "語言:"})
    append(c, t["demux-channel-count"], {prefix = "聲道數:"})
    append(c, t["demux-channels"], {prefix = "聲道佈局:"})
    append(c, t["demux-samplerate"], {prefix = "取樣率:", suffix = " Hz"})
    local function kbps(b) return b and format("%.2f", b / 1024) end
    local br = append(c, kbps(t["demux-bitrate"]), {prefix = "位元率:", suffix = " kbps"})
    append(c, kbps(t["hls-bitrate"]), {prefix = "HLS 位元率:", suffix = " kbps", nl = br and "" or o.nl, indent = br and sp2})
    append_resolution(c, {w = t["demux-w"], h = t["demux-h"], ["crop-x"] = t["demux-crop-x"], ["crop-y"] = t["demux-crop-y"], ["crop-w"] = t["demux-crop-w"], ["crop-h"] = t["demux-crop-h"]}, "解析度:")
    if not t["image"] and t["demux-fps"] then append_fps(c, "track-list/" .. i .. "/demux-fps", "") end
    append(c, t["format-name"], {prefix = "像素格式:"})
    append(c, t["demux-rotation"], {prefix = "旋轉角度:"})
    if t["demux-par"] then local n, d = float2rational(t["demux-par"]); append(c, format("%d:%d", n, d), {prefix = "像素長寬比:"}) end
    local trg = t["replaygain-track-peak"] ~= nil or t["replaygain-track-gain"] ~= nil
    local arg = t["replaygain-album-peak"] ~= nil or t["replaygain-album-gain"] ~= nil
    if trg or arg then append(c, "", {prefix = "重放增益:"}) end
    for _, rg in ipairs({{trg, "單曲軌道:", "track"}, {arg, "專輯:", "album"}}) do
        if rg[1] then
            append(c, "", {prefix = rg[2], indent = o.indent .. o.prefix_sep, prefix_sep = ""})
            append(c, t["replaygain-" .. rg[3] .. "-gain"], {prefix = "增益:", suffix = " dB", nl = "", indent = o.prefix_sep})
            append(c, t["replaygain-" .. rg[3] .. "-peak"], {prefix = "峰值:", suffix = " dB", nl = "", indent = o.prefix_sep})
        end
    end
    if t["dolby-vision-profile"] or t["dolby-vision-level"] then
        append(c, "", {prefix = "杜比視界:"})
        append(c, t["dolby-vision-profile"], {prefix = "設定檔(Profile):", nl = "", indent = ""})
        append(c, t["dolby-vision-level"], {prefix = "等級(Level):", nl = "", indent = t["dolby-vision-profile"] and sp2 or ""})
    end
end

local function track_info()
    local h, c = {text_style()}, {o.nl .. o.nl}
    append(h, "", {prefix = format("%s:%s", pages[o.key_page_5].desc, scroll_hint()), nl = "", indent = ""})
    add_file(c, false, true)
    for i, tr in ipairs(mp.get_property_native("track-list") or {}) do
        if tr.selected or not o.track_info_selected_only then add_track(c, tr, i - 1) end
    end
    return finalize_page({table.concat(h)}, c, true)
end

local function perf_stats()
    local h, c = {text_style()}, {}
    append(h, "", {prefix = format("%s:%s", pages[o.key_page_0].desc, scroll_hint()), nl = "", indent = ""})
    for i, d in ipairs(mp.get_property_native("perf-info") or {}) do
        append(c, d.text or d.value, {prefix = "[" .. i .. "] " .. d.name .. ":"})
    end
    return finalize_page({table.concat(h)}, c, true)
end

local function opt_time(t) return type(t) == "number" and mp.format_time(t) or "?" end

local function cache_stats()
    local s = {text_style()}
    append(s, "", {prefix = "快取資訊:", nl = "", indent = ""})
    local info = mp.get_property_native("demuxer-cache-state")
    if not info then append(s, "無法取得。", {}); return finalize_page({}, s, false) end
    local a, b = info["reader-pts"], info["cache-end"]
    append(s, opt_time(a) .. " - " .. opt_time(b), {prefix = "封包佇列:"})
    local plot = not display_timer.oneshot and o.plot_cache
    local rg = plot and (o.prefix_sep .. generate_graph(cache_ahead_buf, cache_ahead_buf.pos, cache_ahead_buf.len, cache_ahead_buf.max, nil, 0.8, 1)) or nil
    append(s, opt_time(a and b and (b - a) or nil), {prefix = "預讀時間:", suffix = rg})
    local st = info["debug-seeking"] and ("seeking (to " .. mp.format_time(info["debug-seeking"]) .. ")")
        or (info["eof"] and "eof") or (info["underrun"] and "underrun") or (info["idle"] and "inactive") or "reading"
    append(s, st, {prefix = "快取狀態:"})
    local sg = plot and (o.prefix_sep .. generate_graph(cache_speed_buf, cache_speed_buf.pos, cache_speed_buf.len, cache_speed_buf.max, nil, 0.8, 1)) or nil
    append(s, utils.format_bytes_humanized(info["raw-input-rate"] or 0) .. "/s", {prefix = "讀取速度:", suffix = sg})
    append(s, utils.format_bytes_humanized(info["total-bytes"]), {prefix = "總記憶體快取:"})
    append(s, utils.format_bytes_humanized(info["fw-bytes"]), {prefix = "前向記憶體快取:"})
    append(s, info["file-cache-bytes"] and utils.format_bytes_humanized(info["file-cache-bytes"]) or "(disabled)", {prefix = "磁碟快取:"})
    append(s, info["debug-low-level-seeks"], {prefix = "媒體尋道數:"})
    append(s, info["debug-byte-level-seeks"], {prefix = "串流尋道數:"})
    append(s, "", {prefix = "快取區間:", nl = o.nl .. o.nl, indent = ""})
    append(s, info["bof-cached"] and "yes" or "no", {prefix = "開頭已快取:"})
    append(s, info["eof-cached"] and "yes" or "no", {prefix = "結尾已快取:"})
    for n, r in ipairs(info["seekable-ranges"] or {}) do
        append(s, mp.format_time(r.start) .. " - " .. mp.format_time(r["end"]), {prefix = format("Range %s:", n)})
    end
    return finalize_page({}, s, false)
end

cache_recorder_timer = mp.add_periodic_timer(0.25, function()
    local info = mp.get_property_native("demuxer-cache-state")
    if not info then return end
    if info["reader-pts"] and info["cache-end"] then graph_add_value(cache_ahead_buf, info["cache-end"] - info["reader-pts"]) end
    graph_add_value(cache_speed_buf, info["raw-input-rate"] or 0)
end)
cache_recorder_timer:kill()

pages = {
    [o.key_page_1] = { idx = 1, f = default_stats, desc = "預設播放統計" },
    [o.key_page_2] = { idx = 2, f = vo_stats, desc = "畫面時序詳細資訊", scroll = true },
    [o.key_page_3] = { idx = 3, f = cache_stats, desc = "緩衝快取狀態" },
    [o.key_page_4] = { idx = 4, f = keybinding_info, desc = "有效快捷鍵清單", scroll = true },
    [o.key_page_5] = { idx = 5, f = track_info, desc = "軌道與媒體詳細資訊", scroll = true },
    [o.key_page_0] = { idx = 0, f = perf_stats, desc = "內部效能統計", scroll = true },
}

local function print_page(page, after_scroll)
    mp.osd_message(ass_start .. pages[page].f(after_scroll), display_timer.oneshot and o.duration or o.redraw_delay + 1)
end

update_scale = function()
    local swv = o.vidscale == "auto" and mp.get_property_native("osd-scale-by-window") or (o.vidscale == "yes")
    local oh = mp.get_property_native("osd-height") or 0
    local scale = (not swv and oh > 0) and (288 / oh) or (288 / 720)
    font_size, border_size = o.font_size * scale, o.border_size * scale
    shadow_x_offset, shadow_y_offset, plot_bg_border_width = o.shadow_x_offset * scale, o.shadow_y_offset * scale, o.plot_bg_border_width * scale
    if display_timer:is_enabled() then print_page(curr_page) end
end

local function clear_screen() mp.osd_message("", 0) end
local function reset_scroll_offsets() for _, p in pairs(pages) do p.offset = nil end end
local function restart_oneshot() if display_timer.oneshot then display_timer:kill(); display_timer:resume() end end
local function scroll_delta(d) restart_oneshot(); pages[curr_page].offset = (pages[curr_page].offset or 1) + d; print_page(curr_page, true) end

local function set_scroll_binds(on)
    if on == scroll_bound then return end
    if on then
        mp.add_forced_key_binding(o.key_scroll_up, "__forced_" .. o.key_scroll_up, function() scroll_delta(-o.scroll_lines) end, {repeatable = true})
        mp.add_forced_key_binding(o.key_scroll_down, "__forced_" .. o.key_scroll_down, function() scroll_delta(o.scroll_lines) end, {repeatable = true})
    else
        mp.remove_key_binding("__forced_" .. o.key_scroll_up)
        mp.remove_key_binding("__forced_" .. o.key_scroll_down)
    end
    scroll_bound = on
end

local function filter_bindings()
    input.get({
        prompt = "Filter bindings:",
        opened = function() searched_text = ""; remove_page_bindings(); set_scroll_binds(true) end,
        edited = function(text) reset_scroll_offsets(); searched_text = text:lower(); print_page(curr_page); restart_oneshot() end,
        closed = function() searched_text = nil; if display_timer:is_enabled() then add_page_bindings(); print_page(curr_page); restart_oneshot() end end,
    })
end

local function update_scroll_bindings(k)
    set_scroll_binds(pages[k].scroll == true)
    if k == o.key_page_4 then mp.add_forced_key_binding(o.key_search, "__forced_" .. o.key_search, filter_bindings)
    else mp.remove_key_binding("__forced_" .. o.key_search) end
end

add_page_bindings = function()
    for k in pairs(pages) do
        mp.add_forced_key_binding(k, "__forced_" .. k, function()
            reset_scroll_offsets(); update_scroll_bindings(k); curr_page = k; print_page(k); restart_oneshot()
        end, {repeatable = true})
    end
    update_scroll_bindings(curr_page)
    if not display_timer.oneshot then
        mp.add_forced_key_binding(o.key_exit, "__forced_" .. o.key_exit, function() process_key_binding(false) end)
    end
end

remove_page_bindings = function()
    for k in pairs(pages) do mp.remove_key_binding("__forced_" .. k) end
    set_scroll_binds(false)
    mp.remove_key_binding("__forced_" .. o.key_search)
    mp.remove_key_binding("__forced_" .. o.key_exit)
end

process_key_binding = function(oneshot)
    reset_scroll_offsets()
    if display_timer:is_enabled() then
        if display_timer.oneshot and oneshot then display_timer:kill(); print_page(curr_page); display_timer:resume()
        elseif not display_timer.oneshot and not oneshot then
            display_timer:kill(); cache_recorder_timer:stop(); clear_screen(); remove_page_bindings()
        end
    else
        if not oneshot then
            cache_ahead_buf = {0, pos = 1, len = 50, max = 0}
            cache_speed_buf = {0, pos = 1, len = 50, max = 0}
            cache_recorder_timer:resume()
        end
        display_timer:kill(); display_timer.oneshot = oneshot; display_timer.timeout = oneshot and o.duration or o.redraw_delay
        add_page_bindings(); print_page(curr_page); display_timer:resume()
    end
end

display_timer = mp.add_periodic_timer(o.duration, function()
    if display_timer.oneshot then
        display_timer:kill(); clear_screen(); remove_page_bindings()
        if searched_text then input.terminate() end
    else print_page(curr_page) end
end)
display_timer:kill()

mp.add_key_binding(nil, "display-stats", function() process_key_binding(true) end, {repeatable = true})
mp.add_key_binding(nil, "display-stats-toggle", function() process_key_binding(false) end, {repeatable = false})
for k, page in pairs(pages) do
    mp.add_key_binding(nil, "display-page-" .. page.idx, function() curr_page = k; process_key_binding(true) end, {repeatable = true})
    mp.add_key_binding(nil, "display-page-" .. page.idx .. "-toggle", function() curr_page = k; process_key_binding(false) end, {repeatable = false})
end

mp.register_event("video-reconfig", function() if display_timer:is_enabled() and not display_timer.oneshot then print_page(curr_page) end end)
mp.observe_property("osd-height", "native", update_scale)
mp.observe_property("osd-scale-by-window", "native", update_scale)
local function cache_prop(name, value) property_cache[name] = value end
mp.observe_property('current-window-scale', 'native', cache_prop)
mp.observe_property('display-names', 'string', cache_prop)
mp.observe_property('hwdec-current', 'string', cache_prop)
