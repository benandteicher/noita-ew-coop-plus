-- The host owns the displayed quote and the bounded settlement. A landing
-- becomes a grant only after the living observer and the reviving client agree.
local directory = "mods/quant.ew/files/system/coop_revival/"
local danger = dofile_once(directory .. "emergency_danger.lua")
local patterns = dofile_once(directory .. "emergency_patterns.lua")
local placement = dofile_once(directory .. "placement.lua")
local rules = dofile_once(directory .. "rules.lua")
local M = { settle_frames = 240, landing_frames = 48, entry_frames = 900 }
local interval, lease, drift = 30, 85, 96
local lock_limit, race = 1800, 90
local waiting = "Waiting for a loaded landing near your teammate."
local unavailable = "No eligible living teammate in this world. No charge used."
local expired = "No safe loaded spot near that teammate. No charge used."

local function finite(value)
    return type(value) == "number" and math.abs(value) < 10000000
end

local function near(x, y, bx, by, radius)
    return finite(x) and finite(y) and (x - bx)^2 + (y - by)^2 <= radius^2
end

function M.create(api)
    local rpc = net.new_rpc_namespace()
    local hosts, sequence = {}, 0
    local view, next_poll
    local controller = {}

    local function world_for(run, rule_id)
        local w = api.world()
        if w and w.run == run and w.rules == rule_id and not ctx.run_ended then return w end
    end

    local function notify(peer, world, death, offer, reason, invalidated)
        rpc.emergency_quote_notice(peer, world.run, world.rules, death,
            offer and { target = offer.target, id = offer.id, tier = offer.tier, price = offer.price, code = offer.code }
                or false, reason or false, invalidated or false)
    end

    local function invalidate(peer, world, quote, reason)
        hosts[peer] = nil
        local offer = quote.locked or quote.offer
        notify(peer, world, quote.death, nil, reason, offer and offer.id)
        if quote.commit then
            rpc.emergency_quote_refused(peer, world.run, world.rules, quote.commit.request, reason)
        end
        if quote.locked then api.event("cancel", peer, quote.locked.tier) end
    end

    local function probe(peer, world, quote, target)
        sequence = sequence + 1
        local now = GameGetFrameNum()
        quote.sample = { id = sequence, target = target, sent = now }
        quote.polled = now
        rpc.emergency_quote_probe(peer, target, world.run, world.rules, quote.death, sequence)
    end

    local function offer_sample(peer, world, quote, actual, sample)
        local now = GameGetFrameNum()
        local old = quote.offer
        local same = old and old.target == actual.target
        local tier, pending = danger.smooth(same and old.tier, sample.score, same and quote.pending_tier)
        quote.pending_tier = pending
        if not same or old.tier ~= tier then
            sequence = sequence + 1
            quote.previous = old
            if old then old.replaced = now end
            quote.offer = { id = sequence, target = actual.target, tier = tier, price = rules.emergency_price(tier, world.version),
                code = patterns.choose(tier, sequence, quote.death) }
        end
        quote.offer.seen = now
        notify(peer, world, quote.death, quote.offer)
    end

    rpc.opts_reliable()
    rpc.opts_everywhere()
    function rpc.emergency_quote_notice(peer, run, rule_id, death, offer, reason, invalidated)
        local world = world_for(run, rule_id)
        if ctx.rpc_peer_id ~= ctx.host_id or peer ~= ctx.my_id or not world then return end
        if not view or view.death ~= death or view.run ~= run then return end
        view.offer = type(offer) == "table" and offer.price == rules.emergency_price(offer.tier, world.version)
            and patterns.get(offer.tier, offer.code) and offer or nil
        view.seen, view.reason = GameGetFrameNum(), reason or nil
        if invalidated then view.invalidated = invalidated end
    end

    rpc.opts_reliable()
    rpc.opts_everywhere()
    function rpc.emergency_quote_refused(peer, run, rule_id, request, message)
        if ctx.rpc_peer_id == ctx.host_id and peer == ctx.my_id and world_for(run, rule_id) then
            api.refused(request, message)
        end
    end

    rpc.opts_reliable()
    rpc.opts_everywhere()
    function rpc.emergency_quote_landing(peer, run, rule_id, death, request, id, target, x, y)
        if ctx.rpc_peer_id == ctx.host_id and peer == ctx.my_id and world_for(run, rule_id)
            and finite(x) and finite(y) then
            api.landing(death, request, id, target, x, y)
        end
    end

    rpc.opts_reliable()
    rpc.opts_everywhere()
    function rpc.emergency_quote_report(peer, run, rule_id, death, id, sample)
        local world = ctx.is_host and world_for(run, rule_id)
        local quote = world and hosts[peer]
        local requested = quote and quote.sample
        local now = GameGetFrameNum()
        if not requested or quote.death ~= death or requested.id ~= id
            or requested.target ~= ctx.rpc_peer_id or now - requested.sent > lease then return end
        quote.sample = nil
        local lock, commit = quote.locked, quote.commit
        if lock and lock.target ~= requested.target then return end
        local actual, lost = api.locate(peer, death, requested.target)
        if lost and lock then invalidate(peer, world, quote, unavailable); return end
        if not actual or type(sample) ~= "table" or not danger.tier(sample.score)
            or not near(sample.x, sample.y, actual.x, actual.y, drift)
            or not finite(sample.sx) or not finite(sample.sy)
            or math.abs(sample.sx - sample.x) > 64 or math.abs(sample.sy - sample.y) > 64
            or not api.same_world(actual.x, sample.sx) then
            if not lock and (not quote.offer or now - quote.offer.seen > lease) then
                notify(peer, world, death, nil, waiting)
            end
            return
        end
        if commit and not commit.granted and now < commit.deadline then
            commit.candidate = { id = id, x = sample.sx, y = sample.sy, seen = now }
            rpc.emergency_quote_landing(peer, run, rule_id, death, commit.request, id,
                lock.target, sample.sx, sample.sy)
        elseif not lock then
            offer_sample(peer, world, quote, actual, sample)
        end
    end

    rpc.opts_reliable()
    rpc.opts_everywhere()
    function rpc.emergency_quote_probe(peer, target, run, rule_id, death, id)
        local world = world_for(run, rule_id)
        if ctx.rpc_peer_id ~= ctx.host_id or not world or target ~= ctx.my_id then return end
        local entity, x, y = api.observer()
        local sx, sy
        if entity then sx, sy = placement.find(x, y, nil, true) end
        local score = sx and danger.sample(entity, sx, sy)
        local sample = score and { x = x, y = y, sx = sx, sy = sy, score = score } or false
        rpc.emergency_quote_report(peer, run, rule_id, death, id, sample)
    end

    rpc.opts_reliable()
    rpc.opts_everywhere()
    function rpc.emergency_quote_poll(run, rule_id, death)
        local peer = ctx.rpc_peer_id
        local world = ctx.is_host and world_for(run, rule_id)
        if not world or type(death) ~= "number" then return end
        local quote = hosts[peer]
        if not quote or quote.death ~= death or quote.run ~= run or quote.rules ~= rule_id then
            quote = { death = death, run = run, rules = rule_id }
            hosts[peer] = quote
        end
        local now = GameGetFrameNum()
        if quote.locked or (quote.polled and now - quote.polled < interval - 2) then return end
        local actual = api.locate(peer, death)
        if actual then
            probe(peer, world, quote, actual.target)
        else
            quote.polled = now
            notify(peer, world, death, nil, waiting)
        end
    end

    rpc.opts_reliable()
    rpc.opts_everywhere()
    function rpc.emergency_quote_pin(run, rule_id, death, token)
        local peer = ctx.rpc_peer_id
        local world = ctx.is_host and world_for(run, rule_id)
        local quote = world and hosts[peer]
        if not quote or quote.death ~= death or quote.locked then return end
        local now = GameGetFrameNum()
        local offer = quote.offer
        if not offer or offer.id ~= token then offer = quote.previous end
        local usable = offer and offer.id == token and now - offer.seen <= lease + race
            and (not offer.replaced or now - offer.replaced <= race)
        if usable then
            local _, lost = api.locate(peer, death, offer.target)
            usable = not lost
        end
        if not usable then
            notify(peer, world, death, quote.offer, "That quote expired. Try the updated code.", token)
            return
        end
        quote.locked, quote.pinned, quote.active, quote.step = offer, now, now, 1
        api.event("pin", peer, offer.tier)
    end

    rpc.opts_reliable()
    rpc.opts_everywhere()
    function rpc.emergency_quote_step(run, rule_id, death, token, step)
        local world = ctx.is_host and world_for(run, rule_id)
        local quote = world and hosts[ctx.rpc_peer_id]
        local lock = quote and quote.locked
        if not lock or quote.death ~= death or lock.id ~= token or quote.commit then return end
        local pattern = patterns.get(lock.tier, lock.code)
        if type(step) == "number" and step % 1 == 0 and step > quote.step and step <= #pattern then
            quote.step, quote.active = step, GameGetFrameNum()
        end
    end

    rpc.opts_reliable()
    rpc.opts_everywhere()
    function rpc.emergency_quote_submit(run, rule_id, death, token, request)
        local peer = ctx.rpc_peer_id
        local world = ctx.is_host and world_for(run, rule_id)
        local quote = world and hosts[peer]
        if not world or not api.request_id(request) then return end
        if quote and quote.commit and quote.commit.request == request then return end
        local lock = quote and quote.locked
        local now = GameGetFrameNum()
        if not lock or quote.death ~= death or lock.id ~= token or quote.commit
            or now - quote.active >= M.entry_frames or now - quote.pinned >= lock_limit
            or not api.begin_request(peer, death, request, lock.price) then
            rpc.emergency_quote_refused(peer, run, rule_id, request, "That revival quote is no longer available. No charge used.")
            return
        end
        quote.commit = { request = request, deadline = now + M.settle_frames }
        api.event("wait", peer, lock.tier)
        local actual, lost = api.locate(peer, death, lock.target)
        if lost then invalidate(peer, world, quote, unavailable)
        elseif actual then probe(peer, world, quote, lock.target) end
    end

    rpc.opts_reliable()
    rpc.opts_everywhere()
    function rpc.emergency_quote_checked(run, rule_id, death, request, id)
        local peer = ctx.rpc_peer_id
        local world = ctx.is_host and world_for(run, rule_id)
        local quote = world and hosts[peer]
        local commit = quote and quote.commit
        local candidate = commit and commit.candidate
        local now = GameGetFrameNum()
        if not candidate or quote.death ~= death or commit.request ~= request or candidate.id ~= id
            or commit.granted or now >= commit.deadline or now - candidate.seen >= M.landing_frames then return end
        local lock = quote.locked
        local actual, lost = api.locate(peer, death, lock.target)
        if lost then invalidate(peer, world, quote, unavailable); return end
        if not actual or not near(candidate.x, candidate.y, actual.x, actual.y, drift)
            or not api.same_world(actual.x, candidate.x) then return end
        commit.granted = true
        if not api.reserve(peer, death, lock.target, request, lock.tier, candidate.x, candidate.y, id) then
            invalidate(peer, world, quote, unavailable)
        end
    end

    rpc.opts_reliable()
    rpc.opts_everywhere()
    function rpc.emergency_quote_cancel(run, rule_id, death, token)
        local peer = ctx.rpc_peer_id
        local world = ctx.is_host and world_for(run, rule_id)
        local quote = world and hosts[peer]
        if quote and quote.death == death and not quote.commit
            and ((quote.locked and quote.locked.id == token) or (quote.offer and quote.offer.id == token)) then
            if quote.locked then api.event("cancel", peer, quote.locked.tier) end
            hosts[peer] = nil
        end
    end

    function controller.update()
        local world = api.world()
        if not world or ctx.run_ended then hosts = {}; return end
        local now = GameGetFrameNum()
        for peer, quote in pairs(hosts) do
            local lock, commit = quote.locked, quote.commit
            if quote.run ~= world.run or quote.rules ~= world.rules then
                hosts[peer] = nil
            elseif lock and not (commit and commit.granted) then
                local actual, lost = api.locate(peer, quote.death, lock.target)
                if lost then
                    invalidate(peer, world, quote, unavailable)
                elseif commit and now >= commit.deadline then
                    invalidate(peer, world, quote, expired)
                elseif not commit and (now - quote.active >= M.entry_frames or now - quote.pinned >= lock_limit) then
                    invalidate(peer, world, quote, "Revival entry expired. No charge used.")
                elseif commit and actual and (not quote.polled or now - quote.polled >= interval)
                    and (not commit.candidate or now - commit.candidate.seen >= M.landing_frames) then
                    commit.candidate = nil
                    probe(peer, world, quote, lock.target)
                end
            end
        end
    end

    function controller.view(death)
        local world = api.world()
        if not world then return end
        local now = GameGetFrameNum()
        if not view or view.death ~= death or view.run ~= world.run or view.rules ~= world.rules then
            view = { death = death, run = world.run, rules = world.rules }
            next_poll = nil
        end
        if not next_poll or now >= next_poll then
            next_poll = now + interval
            rpc.emergency_quote_poll(world.run, world.rules, death)
        end
        if not view.seen or now - view.seen > lease then return nil, view.reason or waiting, view.invalidated end
        return view.offer, view.reason, view.invalidated
    end

    function controller.pin(death, token)
        local world = api.world()
        if world then rpc.emergency_quote_pin(world.run, world.rules, death, token) end
    end

    function controller.progress(death, token, step)
        local world = api.world()
        if world then rpc.emergency_quote_step(world.run, world.rules, death, token, step) end
    end

    function controller.submit(death, token, request)
        local world = api.world()
        if world then rpc.emergency_quote_submit(world.run, world.rules, death, token, request) end
    end

    function controller.checked(death, request, id)
        local world = api.world()
        if world then rpc.emergency_quote_checked(world.run, world.rules, death, request, id) end
    end

    function controller.cancel(death, token)
        local world = api.world()
        if world then rpc.emergency_quote_cancel(world.run, world.rules, death, token) end
        view, next_poll = nil, nil
    end

    function controller.drop_pending(peer, death, request)
        local quote = hosts[peer]
        if quote and quote.death == death and quote.commit and quote.commit.request == request then
            api.event("cancel", peer, quote.locked.tier)
            hosts[peer] = nil
        end
    end

    function controller.finished(peer, death, request, success)
        local quote = hosts[peer]
        if quote and quote.death == death and quote.commit and quote.commit.request == request then
            if success then hosts[peer] = nil
            else
                quote.commit.granted, quote.commit.candidate, quote.polled = nil, nil, nil
            end
        end
    end

    return controller
end

return M
