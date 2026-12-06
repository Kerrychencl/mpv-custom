-- scripts/menu/main.lua
local dir = mp.get_script_directory()
if not dir then
    mp.msg.error("Cannot get script directory")
    return
end

local ok, err = pcall(dofile, dir .. "/menu.lua")
if not ok then
    mp.msg.error("Failed to load menu.lua: " .. tostring(err))
end
