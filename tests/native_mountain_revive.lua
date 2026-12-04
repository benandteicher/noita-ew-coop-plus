-- Test-only observer for a disposable native Noita pair. Install in the
-- existing localhost QA add-on, with the game's normal revival Lua intact.
-- Only delay an actual outgoing paid submission. Never fabricate an offer,
-- grant, receipt, input edge or account balance in a running game.
return function(trace)
    local base = "mods/quant.ew/files/system/coop_revival/"
    local quotes_path = base .. "emergency_quotes.lua"
    local return_ui = dofile_once(base .. "return_ui.lua")
    local M = {}
    local hold, held, submit_index

    local function find_rpc(name)
        local line = 0
        for source in (ModTextFileGetContent(quotes_path) .. "\n"):gmatch("([^\n]*)\n") do
            line = line + 1
            if source:find("function rpc." .. name .. "(", 1, true) then
                for i, fn in ipairs(net._rpc_inner.rpcs) do
                    local info = debug.getinfo(fn, "S")
                    if info.linedefined == line and info.source:sub(-#quotes_path) == quotes_path then return i end
                end
                break
            end
        end
        error("Native Mountain QA could not find the paid request handler: " .. name)
    end

    local function attach_transport()
        if submit_index then return end
        submit_index = find_rpc("emergency_quote_submit")
        local refused_index = find_rpc("emergency_quote_refused")
        local send = net.send
        net.send = function(index, args, reliable)
            if hold and index == submit_index then
                assert(reliable and not held)
                held = function() return send(index, args, reliable) end
                trace("paid-submit-held", GameGetFrameNum())
                return
            end
            return send(index, args, reliable)
        end
        local refusal = net.net_handling.mod[refused_index]
        net.net_handling.mod[refused_index] = function(peer, args)
            if peer == ctx.host_id and args[1] == ctx.my_id then
                trace("late-paid-refused", GameGetFrameNum())
            end
            return refusal(peer, args)
        end
    end

    function M.command(action)
        assert(not ctx.is_host, "The controlled request delay runs on the disposable guest")
        if action == "hold-paid" then
            assert(not hold and not held)
            attach_transport()
            hold = true
        elseif action == "release-paid" then
            assert(hold and held, "No real paid submission was recorded")
            hold = false
            local send = held
            held = nil
            trace("late-paid-sent", GameGetFrameNum())
            send()
        else
            error("Unexpected native Mountain QA command")
        end
    end

    local input = InputIsKeyJustDown
    function M.before_frame()
        if GameHasFlagRun("ew_flag_notplayer_active") and input(44) then
            trace("native-space", GameGetFrameNum())
        end
    end

    local confirm = return_ui.confirm
    return_ui.confirm = function(focused, send)
        return confirm(focused, function(...)
            trace("free-return-sent", GameGetFrameNum())
            return send(...)
        end)
    end

    local last_offer, last_paid = 0, 0
    local draw = GuiText
    GuiText = function(gui, x, y, label, ...)
        local frame = GameGetFrameNum()
        if label == "[Space] " and frame - last_offer > 30 then
            last_offer = frame
            trace("free-prompt-drawn", frame, y)
        elseif type(label) == "string" and label:match("^Near .+ Cost ") and frame - last_paid > 30 then
            last_paid = frame
            trace("paid-offer-drawn", frame, label:match("Cost (%d+)"), y)
        end
        return draw(gui, x, y, label, ...)
    end

    local print_message = GamePrint
    GamePrint = function(message, ...)
        if type(message) == "string" and (message:match("^Holy Mountain %+%d+ shared ER")
            or message:match("^Holy Mountain floor already met")) then
            trace("mountain-notice", GameGetFrameNum(), message)
        end
        return print_message(message, ...)
    end

    return M
end
