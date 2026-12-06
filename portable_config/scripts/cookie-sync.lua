-- cookie-sync.lua: 保護本地 cookies.txt、非同步瀏覽器同步、B 站憑證校驗與 file-local 防盜鏈標頭注入
local utils = require 'mp.utils'
local msg = require 'mp.msg'

local include_youtube_cookies = false
local mpv_root = mp.command_native({"expand-path", "~~/"})
local user_cookie_file = utils.join_path(mpv_root, "cookies.txt")
local temp_dir = os.getenv("TEMP") or utils.join_path(mpv_root, "cache")
local proc_pid = tostring((utils.getpid and utils.getpid()) or os.time())
local active_cookie_file = utils.join_path(temp_dir, "mpv_active_cookies_" .. proc_pid .. ".txt")
local extracted_cookie_file = utils.join_path(temp_dir, "mpv_extracted_cookies_" .. proc_pid .. ".txt")

local cached_bili_cookie, bili_uname, last_bili_raw_cookie, last_written_payload
local bili_verified, bili_is_valid, bili_is_vip = false, false, false
local last_verify_time, is_verifying, is_extracting = 0, false, false
local verify_callbacks = {}

local BILI_DOMAINS = { "bilibili%.", "biligame%.", "huasheng%.", "b23%.tv", "bilivideo%." }
local YT_DOMAINS = { "youtube%.", "youtu%.be", "google%.", "googlevideo%." }
local BILI_URL_HINTS = { "bilibili%.com", "b23%.tv", "bili2233%.cn", "acg%.tv", "bilivideo%.com", "/upgcxcode/" }
local YT_RAW_KEYS = {
    SID=true, HSID=true, SSID=true, APISID=true, SAPISID=true, LOGIN_INFO=true, PREF=true,
    YSC=true, VISITOR_INFO1_LIVE=true, VISITOR_PRIVACY_METADATA=true, NID=true, wide=true, SIDCC=true,
}

local function match_any(s, patterns)
    for _, pat in ipairs(patterns) do
        if s:find(pat) then return true end
    end
    return false
end

local function is_bili_domain(d) return match_any(d:lower(), BILI_DOMAINS) end
local function is_yt_domain(d) return match_any(d:lower(), YT_DOMAINS) end

local function get_ytdl_path()
    for _, rel in ipairs({ "yt-dlp.exe", "../yt-dlp.exe" }) do
        local p = utils.join_path(mpv_root, rel)
        if utils.file_info(p) then return p end
    end
    return "yt-dlp"
end

local function write_active_cookies(general_lines, bili_lines, include_bili)
    local chunks = { "# Netscape HTTP Cookie File\n" }
    for _, line in ipairs(general_lines or {}) do chunks[#chunks + 1] = line .. "\n" end
    if include_bili then
        for _, line in ipairs(bili_lines or {}) do chunks[#chunks + 1] = line .. "\n" end
    end
    local payload = table.concat(chunks)

    if payload ~= last_written_payload or not utils.file_info(active_cookie_file) then
        local tmp = active_cookie_file .. ".tmp"
        local out = io.open(tmp, "wb")
        if out then
            out:write(payload); out:close()
            local ok = os.rename(tmp, active_cookie_file)
            if not ok then os.remove(active_cookie_file); ok = os.rename(tmp, active_cookie_file) end
            if ok then
                last_written_payload = payload
            else
                os.remove(tmp)
                local direct = io.open(active_cookie_file, "wb")
                if direct then direct:write(payload); direct:close(); last_written_payload = payload end
            end
        end
    end

    if mp.get_property("cookies-file", "") ~= active_cookie_file then
        mp.set_property("cookies-file", active_cookie_file)
    end
    if not mp.get_property("ytdl-raw-options", ""):find("cookies=", 1, true) then
        mp.commandv("change-list", "ytdl-raw-options", "append", "cookies=" .. active_cookie_file)
    end
end

local function verify_bilibili_cookie(cookie_str, callback)
    if not cookie_str or not cookie_str:find("SESSDATA=", 1, true) then
        if callback then callback(false, nil, false) end
        return
    end
    local safe = cookie_str:gsub("[\r\n]", ""):gsub('\\', '\\\\'):gsub('"', '\\"')
    local stdin_cfg = string.format('header = "User-Agent: Mozilla/5.0 (Windows NT 10.0; Win64; x64)"\nheader = "Cookie: %s"\n', safe)
    mp.command_native_async({
        name = "subprocess", playback_only = false, capture_stdout = true, capture_stderr = true,
        stdin_data = stdin_cfg,
        args = { "curl.exe", "-s", "--max-time", "3", "-K", "-", "https://api.bilibili.com/x/web-interface/nav" },
    }, function(ok, res)
        local data = ok and res and res.status == 0 and res.stdout and utils.parse_json(res.stdout)
        if data and data.code == 0 and data.data and data.data.isLogin == true then
            if callback then callback(true, data.data.uname or "已登入用戶", (data.data.vipType or 0) > 0) end
            return
        end
        if callback then callback(false, nil, false) end
    end)
end

local function iter_cookie_lines(content, fn)
    for line in content:gmatch("[^\r\n]+") do
        local trimmed = line:match("^ *(.-) *$")
        if trimmed and trimmed ~= "" and (not trimmed:match("^#") or trimmed:match("^#HttpOnly_")) then
            fn(trimmed)
        end
    end
end

local function try_extract_browser_cookies(show_osd, callback)
    if is_extracting then
        msg.warn("[cookie-sync] 瀏覽器 Cookies 提取已在進行中，略過重複請求")
        if callback then callback(false, nil) end
        return
    end
    if show_osd then mp.osd_message("[Cookies] 正在自瀏覽器同步最新 Cookies...", 5) end
    msg.info("[cookie-sync] 嘗試從瀏覽器同步最新 Cookies (非同步)...")

    local ytdl_path = get_ytdl_path()
    local browsers = { "firefox", "edge", "chrome" }
    is_extracting = true

    local function try_browser(idx)
        if idx > #browsers then
            is_extracting = false
            msg.warn("[cookie-sync] 未能自任何瀏覽器成功提取 Cookies")
            if callback then callback(false, nil) end
            return
        end
        local browser = browsers[idx]
        msg.info(string.format("[cookie-sync] 嘗試自 %s 提取 Cookies...", browser))
        pcall(os.remove, extracted_cookie_file)
        mp.command_native_async({
            name = "subprocess", playback_only = false, capture_stdout = true, capture_stderr = true,
            args = { ytdl_path, "--cookies-from-browser", browser, "--cookies", extracted_cookie_file,
                     "--simulate", "--skip-download", "https://www.bilibili.com/video/BV1xx411c7mD" },
        }, function(ok, res)
            local fin = ok and res and res.status == 0 and io.open(extracted_cookie_file, "r")
            if fin then
                local content = fin:read("*a"); fin:close()
                pcall(os.remove, extracted_cookie_file)
                if content and content:find("Netscape HTTP Cookie File", 1, true) then
                    local filtered = { "# Netscape HTTP Cookie File" }
                    iter_cookie_lines(content, function(trimmed)
                        local dom = (trimmed:match("^([^\t]+)") or ""):gsub("^#HttpOnly_", "")
                        if is_bili_domain(dom) or (include_youtube_cookies and is_yt_domain(dom)) then
                            filtered[#filtered + 1] = trimmed
                        end
                    end)
                    local fout = io.open(user_cookie_file, "w")
                    if fout then
                        fout:write(table.concat(filtered, "\n") .. "\n"); fout:close()
                        is_extracting = false
                        msg.info(string.format("[cookie-sync] 成功自 %s 同步白名單 Cookies 至本地 cookies.txt！", browser))
                        if callback then callback(true, browser) end
                        return
                    end
                end
            end
            pcall(os.remove, extracted_cookie_file)
            try_browser(idx + 1)
        end)
    end
    try_browser(1)
end

local function sync_cookies(force_verify, on_complete, skip_bili_verify)
    local f = io.open(user_cookie_file, "r")
    local content = f and f:read("*a")
    if f then f:close() end
    if content and content:sub(1, 3) == "\239\187\191" then content = content:sub(4) end

    if not content or content:match("^%s*$") or not (content:find("youtube%.") or content:find("bilibili%.") or content:find("biligame%.") or content:find("huasheng%.")) then
        write_active_cookies({}, {}, false)
        cached_bili_cookie, bili_verified, bili_is_valid = nil, true, false
        if on_complete then on_complete(false, nil, false) end
        return
    end

    local general_lines, bili_lines, bili_pairs = {}, {}, {}
    iter_cookie_lines(content, function(trimmed)
        local _, tabs = trimmed:gsub("\t", "")
        if tabs >= 6 then
            local parts = {}
            for p in (trimmed .. "\t"):gmatch("([^\t]*)\t") do parts[#parts + 1] = p end
            local dom = (parts[1] or ""):gsub("^#HttpOnly_", "")
            local name, val = parts[6] or "", parts[7] or ""
            if dom ~= "" and name ~= "" and val ~= "" then
                if is_bili_domain(dom) then
                    bili_lines[#bili_lines + 1] = trimmed
                    bili_pairs[#bili_pairs + 1] = name .. "=" .. val
                elseif include_youtube_cookies and is_yt_domain(dom) then
                    general_lines[#general_lines + 1] = trimmed
                end
            end
        elseif tabs == 0 then
            for pair in trimmed:gsub("^[Cc]ookie:%s*", ""):gmatch("[^;]+") do
                local k, v = pair:match("^%s*([^=]+)%s*=%s*(.-)%s*$")
                if k and v and k ~= "" and v ~= "" and not k:match("^#") then
                    local is_yt = k:match("^__Secure") or k:match("^__Host") or YT_RAW_KEYS[k]
                    local line = string.format("%s\tTRUE\t/\tFALSE\t2147483647\t%s\t%s", is_yt and ".youtube.com" or ".bilibili.com", k, v)
                    if not is_yt then
                        bili_lines[#bili_lines + 1] = line
                        bili_pairs[#bili_pairs + 1] = k .. "=" .. v
                    elseif include_youtube_cookies then
                        general_lines[#general_lines + 1] = line
                    end
                end
            end
        end
    end)

    local bili_raw = table.concat(bili_pairs, "; ")
    if last_bili_raw_cookie ~= bili_raw then
        bili_verified, bili_is_valid, last_bili_raw_cookie, last_verify_time = false, false, bili_raw, 0
    end

    local include_bili = bili_is_valid or not bili_verified
    write_active_cookies(general_lines, bili_lines, include_bili)
    cached_bili_cookie = include_bili and bili_raw or nil

    local need_verify = (not skip_bili_verify) and (#bili_pairs > 0) and (force_verify or not bili_verified or (os.time() - last_verify_time > 3600))
    if not need_verify then
        if #bili_pairs == 0 then bili_verified, bili_is_valid, cached_bili_cookie = true, false, nil end
        if on_complete then on_complete(bili_is_valid, bili_uname, bili_is_vip) end
        return
    end

    if on_complete then verify_callbacks[#verify_callbacks + 1] = on_complete end
    if is_verifying then return end
    is_verifying = true

    verify_bilibili_cookie(bili_raw, function(valid, uname, is_vip)
        is_verifying = false
        last_verify_time = os.time()
        bili_verified, bili_is_valid = true, valid
        bili_uname = valid and uname or nil
        bili_is_vip = valid and is_vip or false
        cached_bili_cookie = valid and bili_raw or nil
        write_active_cookies(general_lines, bili_lines, valid)
        if valid then
            msg.info(string.format("[cookie-sync] B 站憑證校驗有效：使用者 %s%s", uname, is_vip and " (大會員)" or ""))
        else
            msg.warn("[cookie-sync] B 站憑證未登入或已過期！已啟動【訪客保底模式】")
        end
        local cbs = verify_callbacks
        verify_callbacks = {}
        for _, cb in ipairs(cbs) do pcall(cb, valid, bili_uname, bili_is_vip) end
    end)
end

local function inject_cookie_header()
    local path = mp.get_property("path", "")
    local lpath = path:lower()
    if lpath:find("youtube%.com") or lpath:find("youtu%.be") then return end
    local target = (path .. " " .. mp.get_property("stream-open-filename", "")):lower()
    local is_bili_page = match_any(lpath, BILI_URL_HINTS)
    if not (target:find("bilibili%.com") or target:find("bilivideo%.com") or target:find("/upgcxcode/") or (is_bili_page and target:find("akamaized%.net"))) then
        return
    end
    local raw = mp.get_property_native("file-local-options/http-header-fields") or mp.get_property_native("http-header-fields") or {}
    local headers, has = {}, {}
    for _, h in ipairs(raw) do
        headers[#headers + 1] = h
        local k = h:lower():match("^([^:]+):")
        if k then has[k] = true end
    end
    if not has.referer then headers[#headers + 1] = "referer: https://www.bilibili.com" end
    if not has.origin then headers[#headers + 1] = "origin: https://www.bilibili.com" end
    if cached_bili_cookie and cached_bili_cookie ~= "" and not has.cookie then
        headers[#headers + 1] = "cookie: " .. cached_bili_cookie
        msg.info("[cookie-sync] 已成功向 B 站串流注入已認證身分憑證 (file-local)")
    end
    mp.set_property_native("file-local-options/http-header-fields", headers)
end

mp.register_script_message("sync-browser-cookies", function()
    try_extract_browser_cookies(true, function(ok, browser)
        if not ok then
            mp.osd_message("[Cookies] 同步失敗：請確認 Firefox 是否有登入該網站", 4)
            return
        end
        sync_cookies(true, function(valid, uname, is_vip)
            local yt_status = include_youtube_cookies and "憑證已就緒" or "免登極速模式"
            local bili_status = valid and ((uname or "已登入") .. (is_vip and " (大會員)" or "")) or "訪客模式 (最高 1080P)"
            mp.osd_message(string.format("[Cookies] 同步%s (%s)！\nB 站: %s\nYouTube: %s", valid and "成功" or "完成", browser, bili_status, yt_status), 4)
        end, false)
    end)
end)

sync_cookies(false, nil, false)
mp.register_event("start-file", function()
    local cur = mp.get_property("path", ""):lower()
    sync_cookies(false, nil, not (cur ~= "" and match_any(cur, BILI_URL_HINTS)))
end)
mp.add_hook("on_load", 15, inject_cookie_header)
mp.register_event("shutdown", function()
    pcall(os.remove, active_cookie_file)
    pcall(os.remove, extracted_cookie_file)
end)
