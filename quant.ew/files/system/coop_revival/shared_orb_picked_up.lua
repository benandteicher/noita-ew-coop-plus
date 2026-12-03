-- Wrap only the existing orb callback. Give the stock script the same inputs.
local pickup = item_pickup
function item_pickup(item, actor, ...)
    local tracked = CrossCall("ew_shared_er_orb_before", item, actor)
    pickup(item, actor, ...)
    if tracked then CrossCall("ew_shared_er_orb_after", item, actor) end
end
