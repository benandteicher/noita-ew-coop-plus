-- An EW mirror is a synthetic auto-pickup EntityCreateNew with no stock file.
-- A real orb must be a stock physical pickup with a matching engine OrbComponent.
local shared = dofile_once("mods/quant.ew/files/system/coop_revival/shared_er.lua")
local M = {}
local pickup_script = "data/scripts/items/orb_pickup.lua"
local drop_tag = "ew_shared_er_orb_heart"

function M.identify(item)
    local file = EntityGetFilename(item)
    local base = file and tonumber(file:match("^data/entities/items/orbs/orb_(%d%d)%.xml$"))
    if base == nil or base > 11 then return end
    local item_component = EntityGetFirstComponentIncludingDisabled(item, "ItemComponent")
    local orb = EntityGetFirstComponentIncludingDisabled(item, "OrbComponent")
    if not item_component or not orb or ComponentGetValue2(item_component, "auto_pickup") then return end
    local id = ComponentGetValue2(orb, "orb_id")
    if type(id) ~= "number" or id % 1 ~= 0 or id % 100 ~= base then return end
    local key = ("O:%d"):format(id)
    if shared.valid_orb(key) then return key end
end

function M.confirmed(key)
    local world = GameGetWorldStateEntity()
    local state = world and EntityGetFirstComponent(world, "WorldStateComponent")
    local id = tonumber(key:sub(3))
    local collected_ids = state and ComponentGetValue2(state, "orbs_found_thisrun")
    if type(collected_ids) ~= "table" then return false end
    for _, collected in ipairs(collected_ids) do
        if collected == id then return true end
    end
    return false
end

function M.is_heart_drop(item)
    return EntityHasTag(item, drop_tag)
end

function M.install()
    local ok, source = pcall(ModTextFileGetContent, pickup_script)
    local anchor = 'EntityLoad( "data/entities/items/pickup/heart.xml", pos_x, pos_y )'
    local first, last
    if ok and type(source) == "string" then
        -- The stock script also has this call inside a comment.
        first, last = source:find("\n\t\t\t\t" .. anchor, 1, true)
    end
    if not first or source:find("\n\t\t\t\t" .. anchor, last + 1, true) then
        print("Shared Emergency Revive did not recognize the stock orb pickup script.")
        return
    end
    local replacement = '\n\t\t\t\tEntityAddTag(' .. anchor .. ', "' .. drop_tag .. '")'
    ModTextFileSetContent(pickup_script, source:sub(1, first - 1) .. replacement .. source:sub(last + 1))
    ModLuaFileAppend(pickup_script, "mods/quant.ew/files/system/coop_revival/shared_orb_picked_up.lua")
    M.installed = true
end

return M
