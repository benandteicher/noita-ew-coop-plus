local original = item_pickup

function item_pickup(entity_item, entity_who_picked, name)
    local ok, observed = pcall(CrossCall, "ew_emergency_heart_before", entity_item, entity_who_picked)
    original(entity_item, entity_who_picked, name)
    if ok and observed then
        pcall(CrossCall, "ew_emergency_heart_after", entity_item, entity_who_picked)
    end
end
