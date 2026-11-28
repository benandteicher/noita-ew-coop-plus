local M = {}
local directory = "mods/quant.ew/files/system/coop_revival/emergency/"
local directions = {
    { name = "up", key = 82, pad = 11 },
    { name = "left", key = 80, pad = 13 },
    { name = "down", key = 81, pad = 12 },
    { name = "right", key = 79, pad = 14 },
}
local slot_size, slot_gap, arrow_inset = 22, 3, 6
local arm_key, arm_pad = 64, 26 -- F7 and Y / Triangle. Enter belongs to chat.
local attempt, preview
local gui

local function blocked(focused)
    return not focused or ctx.run_ended or ctx.is_paused or ctx.is_texting
        or ctx.is_wand_pickup or ctx.is_inventory_open or GameIsInventoryOpen()
        or not GameHasFlagRun("ew_flag_notplayer_active")
end

local function disarm()
    attempt = nil
    ctx.coop_emergency_input_block = false
end

function M.clear()
    disarm()
    preview = nil
    if gui then GuiStartFrame(gui) end
end

function M.capture(focused)
    if blocked(focused) then
        M.clear()
        return false
    end
    ctx.coop_emergency_input_block = attempt ~= nil
    return true
end

function M.same_world(x, other_x)
    local width = BiomeMapGetSize() * 512
    return width > 0 and math.floor((x + width / 2) / width) == math.floor((other_x + width / 2) / width)
end

-- The page takes a snapshot only on the first correct input. A failure clears
-- the entire sequence and leaves the charge with the player.
function M.enter(p, direction, frame, target)
    if frame < p.retry or not (p.target or target) then return nil end
    if direction ~= p.pattern[p.step] then
        p.retry, p.step, p.target, p.price = frame + 45, 1, nil, nil
        return nil
    end
    if p.step == 1 then p.target, p.price = target, 1 end
    p.step = p.step + 1
    if p.step == 5 then return p.target, p.price end
end

function M.new(death)
    local pattern = {}
    for i = 1, 4 do pattern[i] = (death + i - 2) % 4 + 1 end
    return { death = death, pattern = pattern, step = 1, retry = 0 }
end

local function pressed_direction(pad)
    local chosen
    for i, direction in ipairs(directions) do
        if InputIsKeyJustDown(direction.key) or (pad and InputIsJoystickButtonJustDown(0, direction.pad)) then
            if chosen then return false end -- Stacked inputs count as a mismatch.
            chosen = i
        end
    end
    return chosen
end

local function short_name(value)
    local name, n = {}, 0
    for char in tostring(value or "Teammate"):gsub("[%c]", " "):gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        n = n + 1
        if n == 22 then name[n] = "..."; break end
        name[n] = char
    end
    return table.concat(name)
end

local function centered(label, mid)
    return math.floor(mid - GuiGetTextDimensions(gui, label) / 2)
end

local function label_at(mid, y, label, alpha, button)
    local x = centered(label, mid)
    GuiColorSetForNextWidget(gui, .06, .045, .035, alpha)
    GuiText(gui, x + 1, y + 1, label)
    GuiColorSetForNextWidget(gui, .98, .96, .89, alpha)
    if button then
        return GuiButton(gui, button, x, y, label)
    end
    GuiText(gui, x, y, label)
end

local function draw_slots(pattern, step, x, y, alpha, clickable)
    local clicked
    for i, direction in ipairs(pattern) do
        local dx = x + (i - 1) * (slot_size + slot_gap)
        local done = i < step
        local texture = directory .. (done and "slot-pressed.png" or i == step and "slot-next.png" or "slot.png")
        GuiZSet(gui, 10)
        if clickable then
            GuiColorSetForNextWidget(gui, 1, 1, 1, alpha)
            if GuiImageButton(gui, 948020 + i, dx, y, "", texture) then clicked = direction end
        else
            GuiImage(gui, 948020 + i, dx, y, texture, alpha, 1, 1)
        end
        GuiZSet(gui, 9)
        if done then GuiColorSetForNextWidget(gui, .54, .87, .75, 1) end
        GuiImage(gui, 948010 + i, dx + arrow_inset, y + arrow_inset + (done and 1 or 0),
            directory .. directions[direction].name .. ".png", alpha, 1, 1)
    end
    return clicked
end

function M.update(view, focused, submit, cancel)
    if not view then M.clear(); return end
    if not M.capture(focused) then return end
    if not preview or preview.death ~= view.death then
        disarm()
        preview = M.new(view.death)
    end
    if view.pending then disarm() end

    local target = (attempt and attempt.target) or view.nearest
    local name = view.name or (target and view.targets[target])
    if attempt and attempt.target and not name then
        GamePrint("Emergency Life: teammate unavailable.")
        disarm()
        target = view.nearest
        name = target and view.targets[target]
    end

    gui = gui or GuiCreate()
    GuiStartFrame(gui)
    GuiOptionsAdd(gui, GUI_OPTION.NoPositionTween)
    GuiOptionsAdd(gui, GUI_OPTION.DrawNoHoverAnimation)
    local w, h = GuiGetScreenDimensions(gui)
    local mid = w / 2
    local x = math.floor(mid - (4 * slot_size + 3 * slot_gap) / 2)
    local y = math.floor(h * .63 - slot_size / 2)
    local full = attempt ~= nil or view.pending
    local alpha = full and 1 or .7
    local step = view.pending and 5 or (attempt and attempt.step) or 0
    local now = GameGetFrameNum()
    local pad = not ModSettingGet("quant.ew.no_gamepad") and GameGetIsGamepadConnected()
    local toggle = not view.pending and (InputIsKeyJustDown(arm_key)
        or (pad and InputIsJoystickButtonJustDown(0, arm_pad)))
    local clicked = draw_slots(preview.pattern, step, x, y, alpha, name ~= nil and not view.pending)
    label_at(mid, y - 12, (name and ("Near " .. short_name(name)) or "No eligible teammate") .. " | 1 charge", alpha)
    local lower = y + slot_size + 4
    if not full then
        if name then
            local binding = pad and "Y / Triangle" or "F7"
            local armed = label_at(mid, lower, "Emergency Life [" .. binding .. " or click]", alpha, 948001)
            if armed or clicked or toggle then
                attempt = M.new(view.death)
                ctx.coop_emergency_input_block = true
            end
        end
        return
    end

    local status = view.pending and "Checking safe placement"
        or now < attempt.retry and "Wrong arrow. Try again shortly."
        or (pad and "D-pad or click" or "Arrows or click")
    label_at(mid, lower, status, alpha)
    if label_at(mid, lower + 11, "Cancel", alpha, 948003) or toggle then
        if view.pending then cancel() end
        disarm()
        return
    end
    if view.pending or not name then return end
    local pressed = pressed_direction(pad)
    if clicked then
        if pressed == nil then pressed = clicked
        elseif pressed ~= clicked then pressed = false end
    end
    if pressed ~= nil then
        local locked, price = M.enter(attempt, pressed, now, target)
        if locked then
            submit(view.death, locked, price)
            disarm()
        end
    end
end

return M
