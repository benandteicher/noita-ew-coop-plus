local M = {}
-- Sweeps and mirrors can be longer without being harder to read. The short
-- reversals give the middle and high tiers different rhythms at similar lengths.
local catalog = {
    [2] = { "1234", "1432", "12321", "124321" },
    [3] = { "12134", "142324", "1234321", "12341234" },
    [4] = { "1242134", "143241234", "1234321234", "1234123412" },
}

function M.choose(tier, serial, death)
    return (serial + death * 3) % #catalog[tier] + 1
end

function M.get(tier, index)
    local group = catalog[tier]
    local code = group and group[index]
    if not code then return end
    local pattern = {}
    for i = 1, #code do pattern[i] = tonumber(code:sub(i, i)) end
    return pattern
end

local suffix = { [0] = "", ".25", ".5", ".75" }

function M.charges(units)
    return tostring(math.floor(units / 4)) .. suffix[units % 4]
end

return M
