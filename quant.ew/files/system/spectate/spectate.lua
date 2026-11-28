local nickname = dofile_once("mods/quant.ew/files/system/nickname.lua")

local spectate = {}
local presentation = dofile_once("mods/quant.ew/files/system/spectate/presentation.lua")
local inventory_view = dofile_once("mods/quant.ew/files/system/spectate/inventory.lua")
local emergency = dofile_once("mods/quant.ew/files/system/coop_revival/emergency_lives.lua")

local gui = GuiCreate()

local camera_player

local re_cam = false

local camera_player_id

local camera_target
local camera_entity
local discord_camera_override_frame

local cam_target

local inventory_target

local has_switched = false

local attached = false

local redo = false

local pvp
if ctx.proxy_opt.pvp then
    pvp = dofile_once("mods/quant.ew/files/system/pvp/pvp.lua")
end

local function spectator_key(setting, default)
    local key = tonumber(ModSettingGet("quant.ew.rebind_" .. setting) or default)
    return not emergency.owns_key(key) and InputIsKeyJustDown(key)
end

local function spectator_pad(button)
    return not ModSettingGet("quant.ew.no_gamepad") and not emergency.owns_pad(button)
        and InputIsJoystickButtonJustDown(0, button)
end

local function cant_spectate(ent, peer_id)
    local p = peer_id and ctx.players[peer_id]
    if not ent or not EntityGetIsAlive(ent) or (p and p.dc) then return true end
    if presentation.applicable() and p and peer_id ~= ctx.my_id and p.status and p.status.is_alive == false then return true end
    local x, y = EntityGetTransform(ctx.my_player.entity)
    local tx, ty = EntityGetTransform(ent)
    if tx == nil or x == nil then
        return true
    end
    local dx, dy = tx - x, ty - y
    return (
        (GameHasFlagRun("ending_game_completed") or ctx.proxy_opt.perma_death)
        and EntityHasTag(ent, "ew_notplayer")
    )
        or (EntityHasTag(ent, "polymorphed_cessation") and cam_target ~= nil and cam_target.entity ~= ent)
        or dx * dx + dy * dy >= 256000 * 256000
        or (
            ctx.proxy_opt.pvp
            and peer_id ~= nil
            and peer_id ~= ctx.my_id
            and pvp.hm_y == nil
            and pvp.players_by_floor[pvp.floor] ~= nil
            and pvp.players_by_floor[pvp.floor][peer_id]

        )
end

local function perks_ui(enable)
    for _, child in ipairs(EntityGetAllChildren(ctx.my_player.entity) or {}) do
        if EntityHasTag(child, "perk_entity") then
            local ui = EntityGetFirstComponentIncludingDisabled(child, "UIIconComponent")
            if ui ~= nil then
                local sprite = ComponentGetValue2(ui, "icon_sprite_file")
                if string.sub(sprite, -1, -1) == "g" then
                    if not enable then
                        ComponentSetValue2(ui, "icon_sprite_file", string.sub(sprite, 0, -2))
                    end
                else
                    if enable then
                        ComponentSetValue2(ui, "icon_sprite_file", sprite .. "g")
                    end
                end
            end
        end
    end
end

spectate.nofun = false

function spectate.disable_throwing(enable, entity)
    if entity == nil then
        entity = cam_target.entity
    end
    if
        spectate.nofun
        and not enable
        and entity == ctx.my_player.entity
        and EntityHasTag(ctx.my_player.entity, "ew_notplayer")
    then
        return
    end
    local inv
    for _, child in ipairs(EntityGetAllChildren(entity) or {}) do
        if EntityGetName(child) == "inventory_quick" then
            inv = child
            break
        end
    end
    for _, item in ipairs(EntityGetAllChildren(inv) or {}) do
        local com = EntityGetFirstComponentIncludingDisabled(item, "ItemComponent")
        if com ~= nil then
            ComponentSetValue2(com, "permanently_attached", enable)
        end
    end
end

local function ordered_players()
    local keys = {}
    for peer in pairs(ctx.players) do keys[#keys + 1] = peer end
    table.sort(keys)
    local i = 0
    return function()
        i = i + 1
        local peer = keys[i]
        if peer then return peer, ctx.players[peer] end
    end
end

local function get_me()
    local i = 0
    local alive = { -1, -1 }
    for peer_id, potential_target in ordered_players() do
        if cant_spectate(potential_target.entity, peer_id) then
            goto continue
        end
        i = i + 1
        alive = { peer_id, i }
        if peer_id == ctx.my_id then
            return peer_id, i
        end
        ::continue::
    end
    return alive[1], alive[2]
end

local function set_camera_free(enable)
    local cam = EntityGetFirstComponentIncludingDisabled(ctx.my_player.entity, "PlatformShooterPlayerComponent")
    if EntityHasTag(ctx.my_player.entity, "polymorphed_cessation") then
        return
    end
    if cam ~= nil then
        ComponentSetValue2(cam, "center_camera_on_this_entity", not enable)
        ComponentSetValue2(cam, "move_camera_with_aim", not enable)
    end
end

local function set_camera_position(x, y)
    local cam = EntityGetFirstComponentIncludingDisabled(ctx.my_player.entity, "PlatformShooterPlayerComponent")
    if cam == nil then
        cam = EntityAddComponent2(
            ctx.my_player.entity,
            "PlatformShooterPlayerComponent",
            { center_camera_on_this_entity = false, move_camera_with_aim = false }
        )
    end
    if cam ~= nil then
        EntitySetComponentIsEnabled(ctx.my_player.entity, cam, true)
        ComponentSetValue2(cam, "mDesiredCameraPos", x, y)
    end
end

local camera_request

-- Consume in the next pre-update, after ordinary spectator positioning and
-- before the engine's camera system. Requests expire after one frame and are
-- tied to the dead entity, so they cannot seize a restored player's camera.
function spectate.request_camera_position(x, y)
    camera_request = { entity = ctx.my_player.entity, frame = GameGetFrameNum(), x = x, y = y }
end

function spectate.clear_camera_position()
    camera_request = nil
end

local function dead_view()return GameHasFlagRun("ew_flag_notplayer_active")or EntityHasTag(ctx.my_player.entity,"ew_notplayer")end

local function target()
    local previous_entity=camera_entity or(camera_target and camera_target.entity)or ctx.my_player.entity
    if cam_target.entity == ctx.my_player.entity and not EntityHasTag(ctx.my_player.entity, "ew_notplayer") then
        inventory_view.release()
        inventory_target=nil
        perks_ui(true)
        if attached then
            local inv_me = EntityGetFirstComponent(ctx.my_player.entity, "InventoryGuiComponent")
            if inv_me ~= nil then
                ComponentSetValue2(inv_me, "mActive", attached)
            end
            attached = false
        end
        local sprite = EntityGetFirstComponent(ctx.my_player.entity, "SpriteComponent", "ew_nickname")
        if sprite ~= nil and not EntityHasTag(ctx.my_player.entity, "ew_notplayer") then
            EntityRemoveComponent(ctx.my_player.entity, sprite)
        end
        set_camera_free(false)
        if camera_target == nil then
            camera_target = ctx.my_player
        elseif camera_target.entity ~= ctx.my_player.entity then
            local audio = EntityGetFirstComponent(previous_entity, "AudioListenerComponent")
            local audio_n = EntityAddComponent2(cam_target.entity, "AudioListenerComponent")
            if audio == nil then
                ComponentSetValue2(audio_n, "z", -60)
            else
                ComponentSetValue2(audio_n, "z", ComponentGetValue2(audio, "z"))
            end
            --local keep_alive = EntityGetFirstComponent(camera_target.entity, "StreamingKeepAliveComponent")
            if audio then EntityRemoveComponent(previous_entity, audio)end
            --if keep_alive ~= nil then
            --    EntityRemoveComponent(camera_target.entity, keep_alive)
            --end
            camera_target = cam_target
        end
        camera_entity=cam_target.entity
        return
    end
    set_camera_free(true)
    if cam_target == nil or not EntityGetIsAlive(cam_target.entity) then
        redo = true
        return
    end
    local my_x, my_y = GameGetCameraPos()
    local mx, my
    local to_x, to_y = EntityGetTransform(cam_target.entity)
    if to_x == nil then
        return
    end
    if GameGetIsGamepadConnected() then
        mx, my = InputGetJoystickAnalogStick(0, 1)
        mx, my = mx * 200 + to_x, my * 200 + to_y
    else
        mx, my = DEBUG_GetMouseWorld()
    end
    local t_x, t_y = to_x + (mx - to_x) / 5, to_y + (my - to_y) / 5
    local dx, dy = t_x - my_x, t_y - my_y
    local di = dx * dx + dy * dy
    if di > 512 * 512 then
        set_camera_position(to_x, to_y)
    else
        local cos, sin = dx / 512, dy / 512
        local d = math.sqrt(di)
        dx, dy = d * cos, d * sin
        set_camera_position(my_x + dx, my_y + dy)
    end
    if camera_target == nil then
        camera_target = ctx.my_player
    end
    if camera_target.entity ~= cam_target.entity or camera_entity ~= cam_target.entity or redo then
        redo = false
        if EntityHasTag(ctx.my_player.entity, "ew_notplayer") then
            if cam_target.entity ~= ctx.my_player.entity then
                spectate.disable_throwing(false, ctx.my_player.entity)
            elseif attached then
                spectate.disable_throwing(true, ctx.my_player.entity)
            end
        end
        if attached then
            local inv_me = EntityGetFirstComponent(ctx.my_player.entity, "InventoryGuiComponent")
            if inv_me ~= nil then
                ComponentSetValue2(inv_me, "mActive", attached)
            end
            attached = false
        end
        if cam_target == ctx.my_player then
            perks_ui(true)
        else
            if not EntityHasTag(ctx.my_player.entity, "ew_notplayer") then
                nickname.add_label(ctx.my_player.entity, ctx.my_player.name, "data/fonts/font_pixel_white.xml", 0.75)
            end
        end
        inventory_view.release()

        inventory_target = nil
        if ctx.my_player.entity ~= cam_target.entity and not dead_view()then
            inventory_target = inventory_view.acquire(cam_target.entity)
        end
        local audio = EntityGetFirstComponent(previous_entity, "AudioListenerComponent")
        --local keep_alive = EntityGetFirstComponent(camera_target.entity, "StreamingKeepAliveComponent")
        if audio ~= nil then
            local audio_n = EntityAddComponent2(cam_target.entity, "AudioListenerComponent")
            ComponentSetValue2(audio_n, "z", ComponentGetValue2(audio, "z"))
            EntityRemoveComponent(previous_entity, audio)
            --if camera_target.entity ~= ctx.my_player.entity and keep_alive ~= nil and not EntityHasTag(camera_target.entity, "ew_notplayer") then
            --    EntityRemoveComponent(camera_target.entity, keep_alive)
            --end
            --if cam_target.entity ~= ctx.my_player.entity and not EntityHasTag(cam_target, "ew_notplayer") then
            --    EntityAddComponent2(cam_target.entity, "StreamingKeepAliveComponent")
            --end
        else
            local audio_n = EntityAddComponent2(cam_target.entity, "AudioListenerComponent")
            ComponentSetValue2(audio_n, "z", -60)
        end
    end
    camera_target = cam_target
    camera_entity=cam_target.entity
end

local function set_camera_pos()
    if cam_target == nil or re_cam then
        local i = 0
        for peer_id, potential_target in ordered_players() do
            if cant_spectate(potential_target.entity, peer_id) then
                goto continue
            end
            i = i + 1
            if i == camera_player then
                cam_target = potential_target
                camera_player = i
                re_cam = false
                camera_player_id = peer_id
                break
            end
            ::continue::
        end
        if cam_target == nil then
            camera_player_id, camera_player = get_me()
            re_cam = true
            if camera_player == -1 or camera_player_id == -1 then
                return
            end
            set_camera_pos()
        else
            target()
        end
    else
        target()
    end
end

local function update_i()
    local i = 0
    for peer_id, potential_target in ordered_players() do
        if cant_spectate(potential_target.entity, peer_id) then
            goto continue
        end
        i = i + 1
        if peer_id == camera_player_id then
            camera_player = i
            re_cam = true
            return
        end
        ::continue::
    end
    camera_player_id, camera_player = get_me()
end

local function number_of_players()
    local i = 0
    for peer_id, potential_target in ordered_players() do
        if not cant_spectate(potential_target.entity, peer_id) then
            i = i + 1
        end
    end
    return i
end

local last_len

local last_ent

function spectate.on_world_update()
    local request = camera_request
    camera_request = nil
    if ctx.run_ended then
        inventory_view.release()
        presentation.clear()
        return
    end
    GuiStartFrame(gui)
    local switched = false
    local hidden = ctx.is_texting or ctx.is_paused or ctx.is_wand_pickup or ctx.is_inventory_open or GameIsInventoryOpen()
    if last_ent == nil or last_ent ~= ctx.my_player.entity then
        has_switched = false
        last_ent = ctx.my_player.entity
        camera_player_id, camera_player = get_me()
        re_cam = true
    end
    if camera_player == nil or ctx.stop_cam then
        camera_player_id, camera_player = get_me()
        re_cam = true
        ctx.stop_cam = false
    end
    if last_len == nil then
        last_len = number_of_players()
    end
    if last_len ~= number_of_players() or (cam_target ~= nil and not EntityGetIsAlive(cam_target.entity)) then
        update_i()
        last_len = number_of_players()
    end
    if cam_target ~= nil and (cant_spectate(cam_target.entity, camera_player_id) or ctx.players[camera_player_id] ~= cam_target) then
        update_i()
        last_len = number_of_players()
    end
    if camera_player == -1 then
        if dead_view()then inventory_view.hide({ctx.my_player.entity,cam_target and cam_target.entity or ctx.my_player.entity})
        else inventory_view.release()end
        presentation.update(ctx.my_id, false, true)
        return
    end

    if not hidden and not request and not ctx.coop_return_input_block then
        if spectator_key("lspectate", 54) or spectator_pad(13) then
            camera_player = camera_player - 1
            if camera_player < 1 then
                camera_player = last_len
            end

            switched = true
            has_switched = true
            re_cam = true
        elseif spectator_key("rspectate", 55) or spectator_pad(14) then
            camera_player = camera_player + 1
            if camera_player > last_len then
                camera_player = 1
            end

            switched = true
            has_switched = true
            re_cam = true
        elseif spectator_key("sspectate", 56) then
            camera_player_id, camera_player = get_me()
            switched = true
            re_cam = true
        elseif spectator_key("mspectate", 52) then
            local mx, my = DEBUG_GetMouseWorld()
            local ent = EntityGetClosestWithTag(mx, my, "ew_peer")
            local nearest = player_fns.get_player_data_by_local_entity_id(ent)
            if nearest and not cant_spectate(nearest.entity, nearest.peer_id) then
                camera_player_id = nearest.peer_id
                update_i()
                switched = true
                re_cam = true
            end
        end
    end
    set_camera_pos()
    if dead_view()then
        inventory_view.hide({ctx.my_player.entity,cam_target and cam_target.entity or ctx.my_player.entity})
        attached=false
    end
    -- Native post-update observes the *next* frame number: the following pre
    -- can have the SAME number. Simulated callers may advance it by one.
    if request and request.entity == ctx.my_player.entity
        and request.frame <= GameGetFrameNum() and request.frame >= GameGetFrameNum() - 1
        and GameHasFlagRun("ew_flag_notplayer_active") then
        set_camera_free(true)
        set_camera_position(request.x, request.y)
        discord_camera_override_frame = GameGetFrameNum()
    end
    ctx.spectating_over_peer_id = camera_player_id

    presentation.update(camera_player_id, switched, hidden)
    -- Retain the old non-Alternate help context; heart-statue terminology and
    -- watcher messages belong only to Cooperative Revival.
    if not presentation.applicable() and not hidden and GameHasFlagRun("ew_flag_notplayer_active")
        and not has_switched and not ctx.proxy_opt.no_notplayer then
        local w,h=GuiGetScreenDimensions(gui)
        local help=GameGetIsGamepadConnected() and "D-pad left/right: spectate players"
            or (presentation.binding("lspectate",54).." previous  "..presentation.binding("rspectate",55).." next  "
                ..presentation.binding("sspectate",56).." self")
        GuiText(gui,math.max(8,w-GuiGetTextDimensions(gui,help)-8),h-33,help)
    end
    if not cam_target then return end
    if cam_target.entity ~= ctx.my_player.entity and not dead_view()then
        local inv_spec = EntityGetFirstComponent(cam_target.entity, "InventoryGuiComponent")
        local inv_me = EntityGetFirstComponent(ctx.my_player.entity, "InventoryGuiComponent")
        if inv_spec ~= nil then
            if inv_me == nil then
                if
                    not ctx.is_texting and not ctx.is_paused and not ctx.is_wand_pickup
                    and (InputIsKeyJustDown(43)
                    or (not ModSettingGet("quant.ew.no_gamepad") and InputIsJoystickButtonJustDown(0, 16)))
                then
                    attached = not ComponentGetValue2(inv_spec, "mActive")
                    ComponentSetValue2(inv_spec, "mActive", attached)
                end
            else
                if ComponentGetValue2(inv_me, "mActive") then
                    attached = not ComponentGetValue2(inv_spec, "mActive")
                    ComponentSetValue2(inv_spec, "mActive", attached)
                end
            end
            inventory_view.protect(attached)
        end
        if inv_me ~= nil then
            ComponentSetValue2(inv_me, "mActive", false)
        end
        perks_ui(false)
    elseif GameGetFrameNum() % 10 == 0 then
        for peer_id, data in ordered_players() do
            if peer_id ~= ctx.my_id then
                local audio = EntityGetFirstComponent(data.entity, "AudioListenerComponent")
                --local keep_alive = EntityGetFirstComponent(data.entity, "StreamingKeepAliveComponent")
                if audio ~= nil then
                    EntityRemoveComponent(data.entity, audio)
                end
                --if keep_alive ~= nil and not EntityHasTag(data.entity, "ew_notplayer") then
                --    EntityRemoveComponent(data.entity, keep_alive)
                --end
            end
        end
    end
end

function spectate.on_world_update_post()
    if ctx.run_ended then inventory_view.release() end
    if ctx.run_ended or ctx.is_paused or ctx.is_texting or ctx.is_wand_pickup or ctx.is_inventory_open or GameIsInventoryOpen() then
        presentation.hide()
    end
end

-- Read-only confirmation of the camera path actually committed this frame.
-- A selected peer ID alone is not proof that we are spectating that teammate.
function spectate.discord_is_spectating_teammate()
    local frame = GameGetFrameNum()
    if ctx.run_ended or (discord_camera_override_frame and frame >= discord_camera_override_frame
        and frame <= discord_camera_override_frame + 1) then return false end
    local peer = camera_player_id
    local remote = peer and ctx.players[peer]
    if peer == nil or peer == ctx.my_id or remote == nil or remote.dc then return false end
    if remote ~= cam_target or remote ~= camera_target or camera_entity ~= remote.entity then return false end
    if not remote.entity or not EntityGetIsAlive(remote.entity) or EntityHasTag(remote.entity, "ew_notplayer") then return false end
    if remote.status and remote.status.is_alive == false then return false end
    local x,y = EntityGetTransform(remote.entity)
    return x ~= nil and y ~= nil
end

return spectate
