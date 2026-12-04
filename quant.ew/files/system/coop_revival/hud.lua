-- Presentation only. Never owns revival timing, RPCs, or run bookkeeping.
local M = {}
local pixel = "data/ui_gfx/empty_white.png" -- vanilla 2x2 white image
local gauge = "mods/quant.ew/files/system/coop_revival/emergency/gauge-"
local gauge_width, half_height = 9, 6
local gauge_top, gauge_bottom = { 0.57, 0.49, 0.39 }, { 0.32, 0.27, 0.23 }
local gauge_tick = { 0.64, 0.51, 0.43 }
local padding = 6

local function clean(text)
    return tostring(text or ""):gsub("[%c]", " ")
end

-- Walk UTF-8 characters, so truncating a long name never splits a code point.
local function prefix(gui, text, width)
    local result, bytes = "", 0
    for char in text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        if GuiGetTextDimensions(gui, result .. char) > width then break end
        result, bytes = result .. char, bytes + #char
    end
    return result, bytes
end

local function fit(gui, text, width, ellipsis)
    if not ellipsis and GuiGetTextDimensions(gui, text) <= width then return text end
    local dots = "..."
    return prefix(gui, text, math.max(0, width - GuiGetTextDimensions(gui, dots))) .. dots
end

local function wrap(gui, text, width, limit)
    local lines = {}
    while text ~= "" and #lines < limit do
        local line, bytes = prefix(gui, text, width)
        if bytes == 0 then break end
        if bytes < #text and #lines == limit - 1 then
            lines[#lines + 1] = fit(gui, text, width, true)
            break
        end
        if bytes < #text then
            local word_end = line:match("^.*()%s")
            if word_end and word_end > 1 then line, bytes = line:sub(1, word_end - 1), word_end end
        end
        lines[#lines + 1] = line:gsub("%s+$", "")
        text = text:sub(bytes + 1):gsub("^%s+", "")
    end
    return lines
end

function M.layout(gui, status, screen_w, screen_h)
    if not status then return nil end
    -- Reserve the top 60px for the hotbar/resources and y>=128 for EW chat.
    -- Keep to the left half so the resource HUD retains its own column.
    local x, y = 8, 60
    local width = math.min(192, math.floor(screen_w * 0.55) - x - 8)
    local max_height = math.min(120, screen_h - 24) - y
    local text_width = width - padding * 2
    local _, text_height = GuiGetTextDimensions(gui, "Ag")
    local line_height = math.max(8, text_height) + 2
    local bar_space = status.progress ~= nil and 8 or 0
    local rows = math.min(4, math.floor((max_height - padding * 2 - bar_space + 2) / line_height))
    -- Extremely small viewports cannot fit a readable panel in the safe area.
    if width < 120 or rows < 2 then return nil end
    local lines = { fit(gui, clean(status.title), text_width) }
    local body_rows = rows - 1 - (status.footer and 1 or 0)
    for _, line in ipairs(wrap(gui, clean(status.body), text_width, body_rows)) do lines[#lines + 1] = line end
    if status.footer then
        local footer = clean(status.footer)
        if GuiGetTextDimensions(gui, footer) > text_width then footer = footer:gsub("^Revives remaining: ", "Remaining: ") end
        lines[#lines + 1] = fit(gui, footer, text_width)
    end
    local height = padding * 2 + #lines * line_height - 2 + bar_space
    return { x = x, y = y, width = width, height = height, lines = lines,
        line_height = line_height, text_width = text_width,
        progress = status.progress and math.max(0, math.min(1, status.progress)) }
end

local function rectangle(gui, id, x, y, w, h, color, alpha)
    if w <= 0 or h <= 0 or alpha <= 0 then return end
    GuiColorSetForNextWidget(gui, color[1], color[2], color[3], 1)
    GuiImage(gui, id, x, y, pixel, alpha, w / 2, h / 2)
end

function M.opacity()
    local value = tonumber(ModSettingGet("quant.ew.coop_panel_opacity"))
    if not value or value ~= value or value == math.huge or value == -math.huge then value = 75 end
    return math.max(0, math.min(100, value)) / 100
end

local function render_gauge(gui, screen_w, screen_h, balance, capacity)
    if type(balance) ~= "number" or type(capacity) ~= "number"
        or (capacity ~= 4 and capacity ~= 12) or balance % 1 ~= 0 or balance < 0 or balance > capacity then
        return
    end
    local sections = capacity / 4
    local stride = half_height * 2 + 1
    local height = stride * sections + 1
    local x, y = math.floor(screen_w) - 19, math.floor(screen_h) - 21 - height
    GuiZSet(gui, 10)
    GuiImage(gui, 8, x, y, gauge .. "frame.png", 1, 1, height)
    GuiZSet(gui, 9)
    for section = 0, sections do
        rectangle(gui, 40 + section, x + 1, y + section * stride, gauge_width - 2, 1,
            section < sections and gauge_top or gauge_bottom, 1)
    end
    for section = 0, sections - 1 do
        local top = y + 1 + section * stride
        for half = 0, 1 do
            local index = section * 2 + half
            local fill = balance - (capacity - 2 * (index + 1))
            local top_half = top + half * half_height
            GuiZSet(gui, 9)
            if fill == 1 then
                GuiImage(gui, 20 + index, x + 1, top_half, gauge .. "spent.png", 1, 1, .5)
                GuiImage(gui, 60 + index, x + 1, top_half + half_height / 2, gauge .. "full.png", 1, 1, .5)
            else
                GuiImage(gui, 20 + index, x + 1, top_half, gauge .. (fill >= 2 and "full.png" or "spent.png"), 1, 1, 1)
            end
        end
        GuiZSet(gui, 8)
        rectangle(gui, 50 + section * 2, x + 1, top + half_height, 2, 1, gauge_tick, 1)
        rectangle(gui, 51 + section * 2, x + gauge_width - 3, top + half_height, 2, 1, gauge_tick, 1)
    end
end

local shared_row_shades = { { .44, .17, .14 }, { .50, .21, .18 } }

local function render_shared_readout(gui, x, bottom, reserve, own, color)
    local scale, gap = .75, 1
    local separator_w, separator_h = .5, 3
    local shared, personal = tostring(reserve), "+" .. own
    local shared_w, height = GuiGetTextDimensions(gui, shared, scale)
    local personal_w = GuiGetTextDimensions(gui, personal, scale)
    local span = shared_w + personal_w + separator_w + 2 * gap
    local left = x + 4.5 - span / 2
    local text_y = bottom + 2
    local separator_x = left + shared_w + gap
    local separator_y = text_y + (height - separator_h) / 2
    local personal_x = separator_x + separator_w + gap
    -- The stock 1x HUD drops half-pixel rectangles. Keep the text spacing
    -- and use one full HUD pixel for the separator at every scale.
    local separator_draw_w = 1

    -- The same half-HUD-pixel shadow is one screen pixel at the preview scale.
    GuiZSet(gui, 9)
    GuiColorSetForNextWidget(gui, .055, .035, .033, 1)
    GuiText(gui, left + .5, text_y + .5, shared, scale)
    GuiColorSetForNextWidget(gui, .055, .035, .033, 1)
    GuiText(gui, personal_x + .5, text_y + .5, personal, scale)
    rectangle(gui, 250, separator_x + .5, separator_y + .5, separator_draw_w, separator_h,
        { .055, .035, .033 }, 1)

    GuiZSet(gui, 8)
    GuiColorSetForNextWidget(gui, .95, .92, .85, 1)
    GuiText(gui, left, text_y, shared, scale)
    rectangle(gui, 251, separator_x, separator_y, separator_draw_w, separator_h, { .63, .52, .46 }, 1)
    GuiColorSetForNextWidget(gui, .65 + color[1] * .35, .65 + color[2] * .35, .65 + color[3] * .35, 1)
    GuiText(gui, personal_x, text_y, personal, scale)
end


local function render_shared_gauge(gui, screen_w, screen_h, reserve, own, robe)
    if type(reserve) ~= "number" or reserve < 0 or reserve > 100 or reserve % 1 ~= 0
        or type(own) ~= "number" or own < 0 or own > 8 or own % 1 ~= 0 then return end
    -- Share the existing 50-row scale. The personal pool reuses its four old
    -- headroom rows with a hairline between slots and below the pool.
    local x, bottom = math.floor(screen_w) - 19, math.floor(screen_h) - 22
    local shared_top = bottom - 50
    local top = shared_top - 7
    local inner_height = bottom - top - 1
    GuiZSet(gui, 11)
    rectangle(gui, 180, x, top, 9, bottom - top + 1, { .17, .135, .115 }, 1)
    GuiZSet(gui, 10)
    rectangle(gui, 181, x + 1, top + 1, 7, inner_height, { .105, .078, .073 }, 1)
    GuiZSet(gui, 9)
    rectangle(gui, 182, x + 1, top, 7, 1, { .58, .48, .38 }, 1)
    rectangle(gui, 183, x, top + 1, 1, inner_height, { .36, .28, .23 }, 1)
    rectangle(gui, 184, x + 1, bottom, 7, 1, { .39, .30, .24 }, 1)
    -- Number rows upward from the bottom so a changing amount never flips the pattern.
    for row = 1, math.floor(reserve / 2) do
        rectangle(gui, 199 + row, x + 1, bottom - row, 7, 1, shared_row_shades[(row - 1) % 2 + 1], 1)
    end

    local color = { .62, .51, .80 }
    if type(robe) == "number" and robe >= 0 and robe <= 16777215 then
        color = { robe % 256 / 255, math.floor(robe / 256) % 256 / 255, math.floor(robe / 65536) / 255 }
    end
    local lit = { .22 + color[1] * .67, .22 + color[2] * .67, .22 + color[3] * .67 }
    local dim = { .20, .155, .15 }
    rectangle(gui, 185, x + 1, shared_top - 3, 7, 2, own >= 4 and lit or dim, 1)
    rectangle(gui, 186, x + 1, shared_top - 6, 7, 2, own >= 8 and lit or dim, 1)
    rectangle(gui, 187, x + 1, shared_top - 4, 7, 1, { .36, .28, .25 }, 1)
    rectangle(gui, 188, x + 1, shared_top - 1, 7, 1, { .47, .34, .29 }, 1)

    GuiZSet(gui, 8)
    for tick = 1, 5 do
        local row = bottom - tick * 10
        local tint = reserve >= tick * 20 and { .96, .63, .44 } or { .49, .39, .32 }
        rectangle(gui, 188 + tick, x + 7, row, 1, 1, tint, 1)
    end
    render_shared_readout(gui, x, bottom, reserve, own, color)
end


function M.render(gui, status, hidden, emergency_balance, emergency_capacity, shared_reserve, robe)
    -- Also reset on idle/hidden frames: old text and images must disappear.
    GuiStartFrame(gui)
    if hidden then return end
    local w, h = GuiGetScreenDimensions(gui)
    if emergency_capacity == 100 then
        render_shared_gauge(gui, w, h, shared_reserve, emergency_balance, robe)
    else
        render_gauge(gui, w, h, emergency_balance, emergency_capacity)
    end
    local box = M.layout(gui, status, w, h)
    if not box then return end
    local alpha = M.opacity() -- local runtime preference; never part of host rules/save state
    GuiZSet(gui, 12)
    -- Non-overlapping edges and fill: effective interior alpha is exactly the
    -- requested value, rather than alpha-over-alpha from a full border image.
    local border = { 0.45, 0.38, 0.25 }
    rectangle(gui, 1, box.x, box.y, box.width, 1, border, alpha)
    rectangle(gui, 2, box.x, box.y + box.height - 1, box.width, 1, border, alpha)
    rectangle(gui, 3, box.x, box.y + 1, 1, box.height - 2, border, alpha)
    rectangle(gui, 4, box.x + box.width - 1, box.y + 1, 1, box.height - 2, border, alpha)
    rectangle(gui, 5, box.x + 1, box.y + 1, box.width - 2, box.height - 2, { 0.06, 0.055, 0.045 }, alpha)
    GuiZSet(gui, 10)
    for i, line in ipairs(box.lines) do
        local color = i == 1 and { 0.9, 0.8, 0.55 } or { 0.92, 0.9, 0.82 }
        GuiColorSetForNextWidget(gui, color[1], color[2], color[3], 1)
        GuiText(gui, box.x + padding, box.y + padding + (i - 1) * box.line_height, line)
    end
    if box.progress ~= nil then
        local bx, by = box.x + padding, box.y + box.height - padding - 4
        -- The bar is information, like text: it remains opaque at every setting.
        rectangle(gui, 6, bx, by, box.text_width, 4, { 0.22, 0.2, 0.15 }, 1)
        GuiZSet(gui, 9)
        rectangle(gui, 7, bx, by, math.floor(box.text_width * box.progress), 4, { 0.72, 0.62, 0.34 }, 1)
    end
end

return M
