-- Host quotes come from a fresh observation by the living teammate. The host
-- keeps the cost and placement lease. The dead player sends only a quote ID.
local directory = "mods/quant.ew/files/system/coop_revival/"
local danger = dofile_once(directory .. "emergency_danger.lua")
local patterns = dofile_once(directory .. "emergency_patterns.lua")
local placement = dofile_once(directory .. "placement.lua")
local M = {}
local interval, lease, drift = 30, 85, 96
local waiting = "Waiting for a loaded landing near your teammate."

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

    local function notify(peer, world, death, offered, reason, invalidated)
        rpc.emergency_quote_notice(peer, world.run, world.rules, death,
            offered and { target = offered.target, id = offered.id, price = offered.price, code = offered.code } or false,
            reason or false, invalidated or false)
    end

    local function refused(peer, world, request, message)
        if request then rpc.emergency_quote_refused(peer, world.run, world.rules, request, message) end
    end

    local function invalidate(peer, world, quote, reason)
        local lock, commit = quote.locked, quote.commit
        quote.locked, quote.commit, quote.previous, quote.offer = nil, nil, nil, nil
        notify(peer, world, quote.death, nil, reason, lock and lock.id)
        if commit then refused(peer, world, commit, reason) end
    end

    local function probe(peer, world, quote, target)
        sequence = sequence + 1
        local now = GameGetFrameNum()
        quote.sample = { id = sequence, target = target, sent = now }
        quote.polled = now
        rpc.emergency_quote_probe(peer, target, world.run, world.rules, quote.death, sequence)
    end

    local function activate_or_offer(peer, world, quote, actual, sample)
        local now = GameGetFrameNum()
        local lock = quote.locked
        if lock and (actual.target ~= lock.target or not near(sample.x, sample.y, lock.x, lock.y, drift)
            or (world.version == 2 and danger.more_dangerous(lock.price, sample.score))) then
            invalidate(peer, world, quote, "The fight or landing changed. No charge used.")
            lock = nil
        end
        if quote.commit and lock then
            local request = quote.commit
            quote.commit, quote.locked, quote.previous, quote.offer = nil, nil, nil, nil
            if not api.reserve(peer, quote.death, lock.target, request, lock.price, sample.sx, sample.sy) then
                refused(peer, world, request, "Revival is already resolved or unavailable. No charge used.")
            end
            return
        end

        local old = quote.offer
        local price, lower = danger.smooth(old and old.price, sample.score, quote.lower)
        quote.lower = lower
        if world.version == 1 then price = 2 end
        if not old or old.target ~= actual.target or old.price ~= price
            or not near(sample.x, sample.y, old.x, old.y, drift) then
            sequence = sequence + 1
            quote.previous = old
            quote.offer = { id = sequence, target = actual.target, x = sample.x, y = sample.y,
                price = price, code = patterns.choose(price, sequence, quote.death) }
        end
        quote.offer.seen = now
        quote.latest = sample
        notify(peer, world, quote.death, quote.offer)
    end

    rpc.opts_reliable()
    rpc.opts_everywhere()
    function rpc.emergency_quote_notice(peer, run, rule_id, death, offer, reason, invalidated)
        if ctx.rpc_peer_id ~= ctx.host_id or peer ~= ctx.my_id or not world_for(run, rule_id) then return end
        if not view or view.death ~= death or view.run ~= run then return end
        view.offer = type(offer) == "table" and patterns.get(offer.price, offer.code) and offer or nil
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
    function rpc.emergency_quote_report(peer, run, rule_id, death, id, sample, reason)
        local world = ctx.is_host and world_for(run, rule_id)
        local quote = world and hosts[peer]
        local requested = quote and quote.sample
        if not requested or quote.death ~= death or requested.id ~= id
            or requested.target ~= ctx.rpc_peer_id or GameGetFrameNum() - requested.sent > lease then return end
        quote.sample = nil
        local actual = api.locate(peer, death, requested.target)
        if not actual or type(sample) ~= "table" or not danger.tier(sample.score)
            or not near(sample.x, sample.y, actual.x, actual.y, drift)
            or not finite(sample.sx) or not finite(sample.sy)
            or math.abs(sample.sx - sample.x) > 64 or math.abs(sample.sy - sample.y) > 64
            or not api.same_world(actual.x, sample.sx) then
            invalidate(peer, world, quote, actual and reason == "blocked"
                and "No safe landing near your teammate. No charge used." or waiting)
            return
        end
        activate_or_offer(peer, world, quote, actual, sample)
    end

    rpc.opts_reliable()
    rpc.opts_everywhere()
    function rpc.emergency_quote_probe(peer, target, run, rule_id, death, id)
        local world = world_for(run, rule_id)
        if ctx.rpc_peer_id ~= ctx.host_id or not world or target ~= ctx.my_id then return end
        local entity, x, y = api.observer()
        local sx, sy
        if entity then sx, sy = placement.find(x, y, nil, true) end
        if not sx then
            rpc.emergency_quote_report(peer, run, rule_id, death, id, false, entity and "blocked" or "waiting")
            return
        end
        local score = danger.sample(entity, sx, sy)
        if score then
            rpc.emergency_quote_report(peer, run, rule_id, death, id, { x=x, y=y, sx=sx, sy=sy, score=score }, false)
        else
            rpc.emergency_quote_report(peer, run, rule_id, death, id, false, "waiting")
        end
    end

    rpc.opts_reliable()
    rpc.opts_everywhere()
    function rpc.emergency_quote_poll(run, rule_id, death)
        local peer = ctx.rpc_peer_id
        local world = ctx.is_host and world_for(run, rule_id)
        if not world or type(death) ~= "number" then return end
        local quote = hosts[peer]
        if not quote or quote.death ~= death or quote.run ~= run then
            quote = { death = death, run = run }
            hosts[peer] = quote
        end
        local now = GameGetFrameNum()
        if quote.commit and quote.sample and now - quote.sample.sent <= lease then return end
        if quote.polled and now - quote.polled < interval - 2 then return end
        local lock = quote.locked
        local actual = api.locate(peer, death, lock and lock.target)
        if not actual then
            quote.polled = now
            invalidate(peer, world, quote, "No eligible living teammate in this world.")
            return
        end
        if quote.commit then invalidate(peer, world, quote, waiting) end
        probe(peer, world, quote, actual.target)
    end

    rpc.opts_reliable()
    rpc.opts_everywhere()
    function rpc.emergency_quote_pin(run, rule_id, death, token)
        local peer = ctx.rpc_peer_id
        local world = ctx.is_host and world_for(run, rule_id)
        local quote = world and hosts[peer]
        if not quote or quote.death ~= death or quote.commit then return end
        local offer = quote.offer
        if not offer or offer.id ~= token then offer = quote.previous end
        if not offer or offer.id ~= token or GameGetFrameNum() - offer.seen > lease
            or not api.locate(peer, death, offer.target) or not quote.latest
            or not near(quote.latest.x, quote.latest.y, offer.x, offer.y, drift)
            or (world.version == 2 and danger.more_dangerous(offer.price, quote.latest.score)) then
            notify(peer, world, death, quote.offer, "That quote expired. Try the updated code.", token)
            return
        end
        quote.locked = offer
    end

    rpc.opts_reliable()
    rpc.opts_everywhere()
    function rpc.emergency_quote_submit(run, rule_id, death, token, request)
        local peer = ctx.rpc_peer_id
        local world = ctx.is_host and world_for(run, rule_id)
        local quote = world and hosts[peer]
        if not world or not api.request_id(request) then return end
        local lock = quote and quote.locked
        if not lock or quote.death ~= death or lock.id ~= token or quote.commit
            or not api.locate(peer, death, lock.target)
            or not api.begin_request(peer, death, request, lock.price) then
            refused(peer, world, request, "That revival quote is no longer available. No charge used.")
            return
        end
        quote.commit = request
        probe(peer, world, quote, lock.target)
    end

    rpc.opts_reliable()
    rpc.opts_everywhere()
    function rpc.emergency_quote_cancel(run, rule_id, death, token)
        local world = ctx.is_host and world_for(run, rule_id)
        local quote = world and hosts[ctx.rpc_peer_id]
        if quote and quote.death == death
            and ((quote.locked and quote.locked.id == token) or (quote.offer and quote.offer.id == token)) then
            quote.locked, quote.commit, quote.offer, quote.previous, quote.sample = nil, nil, nil, nil, nil
            quote.polled = nil
        end
    end

    function controller.view(death)
        local world = api.world()
        if not world then return end
        local now = GameGetFrameNum()
        if not view or view.death ~= death or view.run ~= world.run then
            view = { death = death, run = world.run }
            next_poll = nil
        end
        if not next_poll or now >= next_poll then
            next_poll = now + interval
            rpc.emergency_quote_poll(world.run, world.rules, death)
        end
        if not view.seen or now - view.seen > lease then return nil, waiting, view.invalidated end
        return view.offer, view.reason, view.invalidated
    end

    function controller.pin(death, token)
        local world = api.world()
        if world then rpc.emergency_quote_pin(world.run, world.rules, death, token) end
    end

    function controller.submit(death, token, request)
        local world = api.world()
        if world then rpc.emergency_quote_submit(world.run, world.rules, death, token, request) end
    end

    function controller.cancel(death, token)
        local world = api.world()
        if world then rpc.emergency_quote_cancel(world.run, world.rules, death, token) end
        view, next_poll = nil, nil
    end

    function controller.drop_pending(peer, death, request)
        local quote = hosts[peer]
        if quote and quote.death == death and quote.commit == request then
            quote.commit, quote.locked, quote.sample = nil, nil, nil
        end
    end

    return controller
end

return M
