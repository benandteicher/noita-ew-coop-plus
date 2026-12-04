local M = {}
local directory = "mods/quant.ew/files/system/coop_revival/emergency/"
local revival = "mods/quant.ew/files/system/coop_revival/"
local patterns = dofile_once(revival .. "emergency_patterns.lua")
local timings = dofile_once(revival .. "emergency_quotes.lua")
local directions = {
    { name = "up", key = 82, wasd = 26, pad = 11 },
    { name = "left", key = 80, wasd = 4, pad = 13 },
    { name = "down", key = 81, wasd = 22, pad = 12 },
    { name = "right", key = 79, wasd = 7, pad = 14 },
}
local slot_size, slot_gap, arrow_inset = 22, 3, 6
local retry_frames = 45
local cancel_key = 64 -- F7
local cancel_offset = 11
local attempt, neutral, shown
local gui

function M.can_interact(focused)
    return focused and not ctx.run_ended and not ctx.is_paused and not ctx.is_texting
        and not ctx.is_wand_pickup and not ctx.is_inventory_open and not GameIsInventoryOpen()
        and not ctx.coop_return_input_block and GameHasFlagRun("ew_flag_notplayer_active")
end

local function release()
    local old = attempt
    attempt = nil
    ctx.coop_emergency_input_block = false
    if old then old.release(old.death, old.offer.id) end
end

function M.clear()
    release()
    M.suspend()
end

function M.suspend()
    ctx.coop_emergency_input_block = false
    shown = nil
    neutral = false
    if gui then GuiStartFrame(gui) end
end

function M.owns_key(key)
    if not ctx.coop_emergency_input_block then return false end
    if key == cancel_key then return true end
    for _, direction in ipairs(directions) do
        if key == direction.key or key == direction.wasd then return true end
    end
    return false
end

function M.owns_pad(button)
    if not ctx.coop_emergency_input_block then return false end
    for _, direction in ipairs(directions) do
        if button == direction.pad then return true end
    end
    return false
end

function M.same_world(x, other_x)
    local width = BiomeMapGetSize() * 512
    return width > 0 and math.floor((x + width / 2) / width) == math.floor((other_x + width / 2) / width)
end

local function direction_input(pad, held)
    local key = held and InputIsKeyDown or InputIsKeyJustDown
    local button = held and InputIsJoystickButtonDown or InputIsJoystickButtonJustDown
    local chosen
    for i, direction in ipairs(directions) do
        if key(direction.key) or key(direction.wasd) or (pad and button(0, direction.pad)) then
            if chosen then return false end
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
        local group_gap = #pattern >= 9 and math.min(math.floor((i - 1) / 3), 2) * 2 or 0
        local dx = x + (i - 1) * (slot_size + slot_gap) + group_gap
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

local function correct_sound()
    local x, y = GameGetCameraPos()
    GamePlaySound("data/audio/Desktop/ui.bank", "ui/item_move_success", x, y)
end

function M.update(view, pin, submit, cancel, cancel_pending, progress, return_top)
    if not view then M.clear(); return end
    local now = GameGetFrameNum()
    if attempt and (view.death ~= attempt.death or view.invalidated == attempt.offer.id
        or now - attempt.active >= timings.entry_frames) then
        GamePrint(view.waiting or "Revival entry expired. No charge used.")
        release()
        neutral = false
    end

    gui = gui or GuiCreate()
    GuiStartFrame(gui)
    GuiOptionsAdd(gui, GUI_OPTION.NoPositionTween)
    GuiOptionsAdd(gui, GUI_OPTION.DrawNoHoverAnimation)
    local w, h = GuiGetScreenDimensions(gui)
    local mid = w / 2
    local y = math.floor(h * .63 - slot_size / 2)
    if return_top then
        -- Leave room for Cancel too, so tapping the first direction does not
        -- move the strip or cover the free return prompt.
        local _, line_height = GuiGetTextDimensions(gui, "Ag")
        y = math.min(y, return_top - slot_size - 4 - cancel_offset - math.max(8, line_height) - 3)
    end
    local prior = shown
    shown = nil
    if prior and (prior.death ~= view.death or now - prior.frame > 1 or prior.offer.id == view.invalidated) then
        prior = nil
    end
    local offer = attempt and attempt.offer or view.offer or (prior and prior.offer)
    local name = view.name or (attempt and attempt.name) or (offer and view.targets and view.targets[offer.target])
        or (prior and offer == prior.offer and prior.name)
    local pattern = offer and patterns.get(offer.tier, offer.code)
    ctx.coop_emergency_input_block = attempt ~= nil or view.pending == true
    if not name or not pattern then
        neutral = false
        label_at(mid, y, view.waiting or "Waiting for a revival quote.", .9)
        return
    end

    local size = #pattern * slot_size + (#pattern - 1) * slot_gap + (#pattern >= 9 and 4 or 0)
    local x = math.floor(mid - size / 2)
    local lower = y + slot_size + 4
    local pad = not ModSettingGet("quant.ew.no_gamepad") and GameGetIsGamepadConnected()
    local funding = view.funding and view.funding(offer.price)
    if view.funding and not funding then
        label_at(mid, y, "Waiting for balance confirmation.", .9)
        return
    end
    local short = funding and funding.shortage or offer.price - view.balance
    local step = view.pending and #pattern + 1 or attempt and attempt.step or 1
    local alpha = (attempt or view.pending) and 1 or .82
    local clicked = draw_slots(pattern, step, x, y, alpha, short <= 0 and not view.pending)
    if funding then
        label_at(mid, y - 23, "Near " .. short_name(name) .. "   Cost " .. offer.price, alpha)
        label_at(mid, y - 12, "Own " .. funding.personal .. " + Shared " .. funding.shared, alpha)
    else
        label_at(mid, y - 12, "Near " .. short_name(name) .. "   Cost " .. patterns.charges(offer.price)
            .. "   Balance " .. patterns.charges(view.balance), alpha)
    end
    local status = (short > 0 and ("Need " .. (funding and tostring(short) or patterns.charges(short)) .. " more"))
        or (view.pending and "Waiting for safe ground")
        or (attempt and now < attempt.retry and "Wrong direction. Try again shortly.")
        or (pad and "Arrows, WASD, D-pad or click" or "Arrows, WASD or click")
    label_at(mid, lower, status, alpha)
    if (attempt or view.pending) and (label_at(mid, lower + cancel_offset, "Cancel [F7]", alpha, 948003)
        or InputIsKeyJustDown(cancel_key)) then
        if view.pending then cancel_pending() end
        release()
        neutral = false
        return
    end
    if not attempt and not view.pending and offer == view.offer then
        shown = { offer = offer, death = view.death, name = name, frame = now }
    end
    if view.pending then neutral = false; return end
    if not neutral then
        if direction_input(pad, true) ~= nil then return end
        neutral = true
    end
    local pressed = direction_input(pad, false)
    if clicked and pressed == nil then pressed = clicked
    elseif clicked and pressed ~= clicked then pressed = false end
    if pressed == nil then return end

    if not attempt then
        -- The edge may arrive in the same tick as a different network quote.
        -- It belongs to the code the player could see on the preceding frame.
        if prior then
            offer, name = prior.offer, prior.name
            pattern = patterns.get(offer.tier, offer.code)
        end
        if view.funding then
            local shown_funding = view.funding(offer.price)
            if not shown_funding or shown_funding.shortage > 0 then neutral = false; return end
        elseif view.balance < offer.price then neutral = false; return end
        if pressed ~= pattern[1] then return end
        attempt = { offer = offer, name = name, death = view.death, step = 2, retry = 0, active = now, release = cancel }
        ctx.coop_emergency_input_block = true
        correct_sound()
        pin(view.death, offer.id)
        return
    end
    if short > 0 then return end
    if now < attempt.retry then return end
    if pressed == pattern[attempt.step] then
        correct_sound()
        attempt.active = now
        if progress then progress(view.death, offer.id, attempt.step) end
        attempt.step = attempt.step + 1
        if attempt.step > #pattern then
            attempt = nil -- The host still owns the quoted lease while it commits.
            submit(view.death, offer)
        end
    else
        attempt.step, attempt.retry = 1, now + retry_frames
    end
end

return M
