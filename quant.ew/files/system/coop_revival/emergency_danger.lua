-- A bounded reading from the living teammate, centered on the checked landing.
local M = {}
local radius, limit = 160, 40
local contested, dangerous, margin = 1.5, 3.5, .3
local miniblob = "data/entities/animals/miniblob.xml"
local bosses = {
    ["data/entities/animals/boss_centipede/boss_centipede.xml"] = true,
    ["data/entities/animals/boss_dragon/boss_dragon.xml"] = true,
    ["data/entities/animals/boss_alchemist/boss_alchemist.xml"] = true,
    ["data/entities/animals/boss_pit/boss_pit.xml"] = true,
}

local function finite(value)
    return type(value) == "number" and math.abs(value) < 10000000
end

function M.tier(score)
    if not finite(score) or score < 0 or score > 8 then return end
    if score >= dangerous then return 4 end
    if score >= contested then return 3 end
    return 2
end

function M.smooth(previous, score, last_lower)
    local price = M.tier(score)
    if not price then return end
    if previous and price < previous then
        local threshold = previous == 4 and dangerous or contested
        if score >= threshold - margin and last_lower ~= price then return previous, price end
    end
    return price
end

function M.more_dangerous(price, score)
    return price == 2 and score >= contested + margin or price == 3 and score >= dangerous + margin
end

local function threat(actor, entity, x, y, frame)
    if entity == actor or not EntityGetIsAlive(entity)
        or not EntityGetFirstComponentIncludingDisabled(entity, "GenomeDataComponent")
        or EntityGetHerdRelationSafe(entity, actor) >= 60 then return end
    local damage = EntityGetFirstComponentIncludingDisabled(entity, "DamageModelComponent")
    local hp = damage and ComponentGetValue2(damage, "hp")
    if not finite(hp) or hp <= 0 then return end
    local file = EntityGetFilename(entity)
    local boss, weak = bosses[file], file == miniblob
    local raw_ai = EntityGetFirstComponentIncludingDisabled(entity, "AnimalAIComponent")
    if not raw_ai and not boss then return end
    local ex, ey = EntityGetTransform(entity)
    if not finite(ex) or not finite(ey) then return end
    local distance = (ex - x)^2 + (ey - y)^2
    if distance > radius^2 then return end
    local covered = RaytraceSurfaces(ex, ey - 4, x, y - 6)
    local ai = util.do_i_own(entity) and EntityGetFirstComponent(entity, "AnimalAIComponent")
    if not ai then
        -- A relevant replica without authoritative AI is uncertain, not calm.
        if distance <= 100^2 and (not covered or distance <= 48^2) then
            return weak and .35 or 0, weak, not weak
        end
        return
    end
    local prey = ComponentGetValue2(ai, "mGreatestPrey")
    local target_gap = ComponentGetValue2(ai, "mFramesWithoutTarget")
    local last_attack = ComponentGetValue2(ai, "mLastFrameAttackWasDone")
    local recent = type(last_attack) == "number" and last_attack > 0 and frame >= last_attack
        and frame - last_attack <= 75
    local attacking = prey == actor and (type(target_gap) ~= "number" or target_gap <= 50)
        or recent and prey == actor
    local searching = ComponentGetValue2(ai, "mHasNoticedPlayer") == true
    if covered and distance > (attacking and 105 or 48)^2 then return end
    if not attacking and not searching and distance > 80^2 then return end
    local max_hp = ComponentGetValue2(damage, "max_hp")
    if not finite(max_hp) or max_hp <= 0 then return 0, weak, not weak end
    -- Engine HP units already correspond to twenty-five displayed HP.
    local weight = max_hp <= 1 and max_hp or math.min(2.5, math.sqrt(max_hp))
    if attacking and boss then return math.max(4, weight * 1.8), false, false end
    local pressure = weight * (attacking and 1.8 or searching and .65 or .22)
    if covered then pressure = pressure * .8 end
    return pressure, weak, false
end

function M.sample(actor, x, y)
    if not finite(x) or not finite(y)
        or not EntityGetFirstComponentIncludingDisabled(actor, "GenomeDataComponent")
        or not DoesWorldExistAt(x - radius, y - radius, x + radius, y + radius) then return end
    local list = EntityGetInRadiusWithTag(x, y, radius, "enemy") or {}
    local score, swarm, unknown = 0, 0, #list > limit
    local frame = GameGetFrameNum()
    for i = 1, math.min(limit, #list) do
        local weight, weak, uncertain = threat(actor, list[i], x, y, frame)
        if weight then
            if weak then swarm = swarm + weight else score = score + weight end
            unknown = unknown or uncertain
        end
    end
    return math.min(8, math.max(unknown and (contested + margin) or 0, score + math.min(swarm, 1.25)))
end

return M
