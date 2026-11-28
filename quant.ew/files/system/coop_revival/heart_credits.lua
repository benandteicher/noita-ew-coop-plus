-- Provenance for stock Extra Max HP pickups. Health and item removal stay in the stock callback.
local M = {}
local base = "mods/quant.ew/files/system/coop_revival/"
local stamp = "ew_emergency_heart_origin_v2"
local files = {
    ["data/entities/items/pickup/heart.xml"] = "normal",
    ["data/entities/items/pickup/heart_better.xml"] = "large",
}

function M.gid(value)
    return type(value) == "string" and #value <= 20 and value:match("^[1-9]%d*$") ~= nil
        and (#value < 20 or value <= "18446744073709551615")
end

function M.valid(origin, kind)
    if (kind ~= "normal" and kind ~= "large") or type(origin) ~= "string" or #origin > 72 then return false end
    local gid, slot = origin:match("^C:(%d+):(%d+)$")
    if gid then
        return M.gid(gid) and #slot <= 3 and tonumber(slot) >= 1 and tonumber(slot) <= 128
            and tostring(tonumber(slot)) == slot
    end
    gid = origin:match("^G:(%d+)$")
    if gid then return M.gid(gid) end
    local source, ng, x, y = origin:match("^B:([%a_]+):(%d+):(%-?%d+):(%-?%d+)$")
    -- These two installed map generators each produce one normal heart per palette invocation.
    return kind == "normal" and (source == "director" or source == "biome")
        and #ng <= 6 and math.abs(tonumber(x)) < 10000000 and math.abs(tonumber(y)) < 10000000
        and origin == ("B:%s:%d:%d:%d"):format(source, tonumber(ng), tonumber(x), tonumber(y))
end

local function variable(entity, name)
    for _, component in ipairs(EntityGetComponentIncludingDisabled(entity, "VariableStorageComponent") or {}) do
        if ComponentGetValue2(component, "name") == name then
            return ComponentGetValue2(component, "value_string")
        end
    end
end

local function mark(entity, origin, kind)
    if M.valid(origin, kind) and not variable(entity, stamp) then
        EntityAddComponent2(entity, "VariableStorageComponent", {name = stamp, value_string = origin})
    end
end

local function tile_coordinate(value)
    return type(value) == "number" and math.abs(value) < 10000000 and value % 1 == 0
end

function M.stamp_biome(entity, generator, x, y)
    if files[EntityGetFilename(entity)] ~= "normal" or not tile_coordinate(x) or not tile_coordinate(y) then return end
    local ng = tonumber(SessionNumbersGetValue("NEW_GAME_PLUS_COUNT")) or 0
    if ng < 0 or ng > 999999 or ng % 1 ~= 0 then return end
    -- Use the engine's stock spawn callback and its source tile, never the heart's
    -- later physics position, the player's coordinates, or a local object handle.
    mark(entity, string.format("B:%s:%d:%d:%d", generator, ng, x, y), "normal")
end

function M.stamp_chest(chest, entity, slot)
    local kind = files[EntityGetFilename(entity)]
    if not kind or type(slot) ~= "number" or slot % 1 ~= 0 then return end
    local gid = variable(chest, "ew_emergency_chest_source")
        or variable(chest, "ew_income_chest_source") or variable(chest, "ew_gid_lid")
    if M.gid(gid) then mark(entity, ("C:%s:%d"):format(gid, slot), kind) end
end

function M.identify(entity)
    local kind = files[EntityGetFilename(entity)]
    if not kind or not EntityGetFirstComponentIncludingDisabled(entity, "ItemComponent") then return end
    local origin = variable(entity, stamp)
    if not origin then
        local gid = variable(entity, "ew_gid_lid")
        if M.gid(gid) then origin = "G:" .. gid end
    end
    if M.valid(origin, kind) then return origin, kind end
end

local function annotate(file, anchor, line)
    local ok, source = pcall(ModTextFileGetContent, file)
    local first, last
    if ok and type(source) == "string" then first, last = source:find(anchor, 1, true) end
    if not first or source:find(anchor, last + 1, true) then
        print("Emergency Lives left an unfamiliar stock heart generator unchanged: " .. file)
        return
    end
    ModTextFileSetContent(file, source:sub(1, last) .. "\n" .. line .. source:sub(last + 1))
end

function M.install()
    ModLuaFileAppend("data/scripts/items/heart.lua", base .. "heart_picked_up.lua")
    ModLuaFileAppend("data/scripts/items/heart_better.lua", base .. "heart_picked_up.lua")
    local heart = 'local entity = EntityLoad( "data/entities/items/pickup/heart.xml", x, y)'
    for script, generator in pairs({
        ["data/scripts/director_helpers.lua"] = "director",
        ["data/scripts/biome_scripts.lua"] = "biome",
    }) do
        annotate(script, heart, ('CrossCall("ew_emergency_biome_heart", entity, "%s", x, y)'):format(generator))
    end
    for _, name in ipairs({"chest_random", "chest_random_super"}) do
        annotate("data/scripts/items/" .. name .. ".lua",
            'EntityApplyTransform( eid, x + Random(-10,10), y - 4 + Random(-5,5)  )',
            'CrossCall("ew_emergency_chest_heart", GetUpdatedEntityID(), eid, i)')
    end
end

return M
