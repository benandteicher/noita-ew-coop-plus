-- Host-owned accounting for fresh shared ER runs. Version 3 uses rules.lua's
-- original ledger, prices and transactions. Never infer a shared zero from missing data.
local M = { VERSION = 4, START = 64, CAPACITY = 100, PERSONAL_CAPACITY = 8 }
local prices = { [2] = 32, [3] = 40, [4] = 48 }
local milestones = { mines = true, coal_pits = true, snowy_depths = true }
local mountain_floor = 32

local function units(value, cap)
    return type(value) == "number" and value >= 0 and value <= cap and value % 1 == 0
end

function M.price(tier)
    return prices[tier]
end

function M.valid(state)
    return state.emergency_world and state.emergency_world.version == M.VERSION
        and units(state.emergency_shared, M.CAPACITY)
end

function M.authoritative(state)
    local receipts = state.emergency_shared_receipts
    return M.valid(state) and type(state.emergency_claims) == "table"
        and type(receipts) == "table" and type(receipts.orbs) == "table"
        and type(receipts.mountains) == "table" and type(receipts.spends) == "table"
end

function M.initialize(state, identity)
    if state.emergency_world or not state.rules.enabled or not state.rules.emergency_lives
        or type(identity) ~= "table" or identity.kind ~= "new"
        or not identity.run or not identity.rules then return false end
    state.emergency_world = { run = identity.run, rules = identity.rules, version = M.VERSION }
    state.emergency_shared = M.START
    state.emergency_claims = {}
    state.emergency_shared_receipts = { orbs = {}, mountains = {}, spends = {} }
    return true
end

function M.personal(state, player)
    local balance = player and player.emergency_lives
    if M.valid(state) and units(balance, M.PERSONAL_CAPACITY) then return balance end
end

function M.credit_heart(player, balance)
    player.emergency_lives = math.min(M.PERSONAL_CAPACITY, balance + 4)
    return balance < M.PERSONAL_CAPACITY and "credited" or "capped"
end

function M.orb_base(id)
    -- The supported engine uses base ID + 128 in the west and + 256 in
    -- the east. Keep the engine ID as the receipt so duplicate representations
    -- of the same find agree, including through Continue.
    if type(id) ~= "number" or id < 0 or id > 267 or id % 1 ~= 0 then return end
    local base = id % 128
    if base <= 11 then return base end
end

function M.valid_orb(key)
    if type(key) ~= "string" or #key > 8 then return false end
    local id = tonumber(key:match("^O:(%d+)$"))
    return M.orb_base(id) ~= nil and key == ("O:%d"):format(id)
end

local function record(state, collection, key, peer, target)
    local receipts = state.emergency_shared_receipts
    local list = receipts and receipts[collection]
    if not M.valid(state) or type(list) ~= "table" then return end
    if list[key] then return "duplicate" end
    local before = state.emergency_shared
    state.emergency_shared = math.min(M.CAPACITY, math.max(before, target))
    local granted = state.emergency_shared - before
    list[key] = { player = peer, units = granted }
    return granted > 0 and "credited" or "capped"
end

function M.credit_orb(state, peer, key)
    if M.valid(state) and M.valid_orb(key) then
        return record(state, "orbs", key, peer, state.emergency_shared + 40)
    end
end

function M.credit_mountain(state, peer, key)
    if milestones[key] then return record(state, "mountains", key, peer, mountain_floor) end
end

function M.mountain_notice(key, before, after)
    if not milestones[key] or not units(before, M.CAPACITY) or after ~= math.max(before, mountain_floor) then return end
    if after > before then
        return ("Holy Mountain +%d shared ER (%d to %d)"):format(after - before, before, after)
    end
    return ("Holy Mountain floor already met (%d shared ER, minimum %d)"):format(after, mountain_floor)
end

function M.funding(state, peer, price)
    local selected = state.players[peer]
    local personal = M.personal(state, selected)
    if personal == nil or (price ~= 32 and price ~= 40 and price ~= 48) then return end
    local pending = selected.pending
    if pending and pending.reason == "emergency" then
        if pending.emergency_price == price and units(pending.emergency_personal, personal)
            and units(pending.emergency_shared, state.emergency_shared)
            and pending.emergency_personal + pending.emergency_shared == price then
            return { personal = pending.emergency_personal, shared = pending.emergency_shared, shortage = 0 }
        end
        return
    end
    local available = state.emergency_shared
    for _, player in pairs(state.players) do
        local hold = player.pending
        if hold and hold.reason == "emergency" then
            if not units(hold.emergency_shared, M.CAPACITY) then return end
            available = available - hold.emergency_shared
        end
    end
    if available < 0 then return end
    local own = math.min(personal, price)
    local shared = math.min(price - own, available)
    return { personal = own, shared = shared, shortage = price - own - shared }
end

function M.debit(state, peer, player, transaction)
    local personal, shared = transaction.emergency_personal, transaction.emergency_shared
    local balance = M.personal(state, player)
    local receipts = state.emergency_shared_receipts
    local key = tostring(transaction.id)
    if balance == nil or not receipts or type(receipts.spends) ~= "table" or receipts.spends[key]
        or not units(personal, balance) or not units(shared, state.emergency_shared)
        or M.price(transaction.emergency_tier) ~= transaction.emergency_price
        or personal + shared ~= transaction.emergency_price then return false end
    player.emergency_lives = balance - personal
    state.emergency_shared = state.emergency_shared - shared
    receipts.spends[key] = { player = peer, death = transaction.death, personal = personal, shared = shared }
    return true
end

return M
