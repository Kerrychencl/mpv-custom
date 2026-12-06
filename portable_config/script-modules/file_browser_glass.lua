-- ModernGlass overlay adapter for upstream mpv-file-browser (keeps upstream main.lua clean)
local mp = require 'mp'
local ui = require 'ui_kit'

local M = {}
local BLUR_OWNER = "file-browser"

function M.clear()
    ui.clear_glass_blur(BLUR_OWNER)
end

function M.render(overlay, state, calculate_window, highlight_entry)
    local ok, err = pcall(function()
        local G = ui.GLASS
        local ww, wh = ui.get_osd_size()
        overlay.res_x, overlay.res_y, overlay.z = ww, wh, 2400

        local start, finish, overflow = calculate_window()
        local vis_count = (#state.list > 0) and (finish - start + 1) or 1
        local row_h, header_h, pad = 30, 54, 18
        local card_w = math.min(760, ww - 48)
        local extra_top = (start > 1) and 22 or 0
        local extra_bot = overflow and 22 or 0
        local card_h = math.min(wh - 48, header_h + vis_count * row_h + extra_top + extra_bot + 16)
        local x0 = math.floor((ww - card_w) / 2)
        local y0 = math.max(24, math.floor((wh - card_h) / 2))

        local lines = {}
        ui.set_glass_blur(BLUR_OWNER, { { x = x0, y = y0, w = card_w, h = card_h, r = G.r_panel, rx = ww, ry = wh } })
        ui.draw_scrim(lines, ww, wh)
        ui.draw_glass_panel(lines, x0, y0, card_w, card_h, G.r_panel)

        local dir_title = state.directory_label or state.directory or "檔案瀏覽器"
        ui.draw_text(lines, x0 + pad + 2, y0 + 27, ui.utf8_truncate(dir_title, 48), {
            an = 4, font = G.font, fs = 16, bold = true, color = G.text
        })
        local count_str = string.format("%d / %d", #state.list > 0 and state.selected or 0, #state.list)
        ui.draw_text(lines, x0 + card_w - pad - 2, y0 + 27, count_str, {
            an = 6, font = G.font, fs = 13, color = G.text_muted
        })
        ui.draw_glass_divider(lines, x0 + pad, y0 + header_h - 4, card_w - pad * 2)

        local cy = y0 + header_h + 4
        if #state.list < 1 then
            ui.draw_text(lines, x0 + card_w / 2, cy + row_h / 2, "（空白資料夾）", {
                an = 5, font = G.font, fs = 14, color = G.text_dim
            })
        else
            if start > 1 then
                ui.draw_text(lines, x0 + pad + 24, cy + 9, string.format("▲ 上方尚有 %d 項", start - 1), {
                    an = 4, font = G.font, fs = 11, color = G.text_dim
                })
                cy = cy + extra_top
            end

            local max_chars = math.max(24, math.floor((card_w - 86) / 11))
            for i = start, finish do
                local item = state.list[i]
                local is_sel = (i == state.selected)
                local multi = state.selection[i]
                local is_play = highlight_entry(item)
                if is_sel then
                    ui.draw_rect(lines, x0 + 10, cy + 1, card_w - 20, row_h - 2, "FFFFFF", G.hover_pill, 9)
                elseif multi then
                    ui.draw_rect(lines, x0 + 10, cy + 1, card_w - 20, row_h - 2, G.accent, "D8", 9)
                end

                local mid_y = cy + row_h / 2
                if is_sel then
                    ui.draw_text(lines, x0 + pad + 6, mid_y, "›", { an = 5, font = G.font, fs = 16, bold = true, color = G.accent })
                elseif is_play then
                    ui.draw_text(lines, x0 + pad + 6, mid_y, "●", { an = 5, font = G.font, fs = 10, color = G.ok })
                end

                local name_x = x0 + pad + 20
                if item.type == 'dir' then
                    ui.draw_text(lines, name_x, mid_y, "▸", { an = 4, font = G.font, fs = 13, color = is_sel and G.accent or G.text_muted })
                    name_x = name_x + 16
                end

                local col = is_play and G.ok or (multi and G.accent or (is_sel and G.text or "E6E9EE"))
                local raw_name = item.label or item.name or ""
                ui.draw_text(lines, name_x, mid_y, ui.utf8_truncate(raw_name, max_chars), {
                    an = 4, font = G.font, fs = 14, bold = is_sel or is_play, color = col
                })
                cy = cy + row_h
            end

            if overflow then
                ui.draw_text(lines, x0 + pad + 24, cy + 10, string.format("▼ 下方尚有 %d 項", #state.list - finish), {
                    an = 4, font = G.font, fs = 11, color = G.text_dim
                })
            end
        end

        overlay.data = table.concat(lines, "\n")
        overlay:update()
    end)
    if not ok then
        M.clear()
        mp.msg.error("[file-browser-glass] render error: " .. tostring(err))
        return false
    end
    return true
end

return M
