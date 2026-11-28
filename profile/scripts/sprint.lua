-- Sprint on the left trigger: while it is held and Marcus walks, he goes SPRINT_SPEED_MULT times as
-- fast. The game's own sprint (roadie run = A held) starts with a dash and its own camera / animation, so the trigger
-- does not use it. (weapon.lua still sends A while the left stick press has SPRINTING on, and both can run together:
-- measured: walking 374 cm/s, trigger 600, stick press alone 372, both 600 - the speeds do not stack.)
-- The extra distance is added here each frame along the way he is already walking, as a swept move (walls and
-- objects stop it, the game's movement still slides along them). Nothing else changes - the view only moves with him.
-- weapon.lua sets LT_SPRINT (left trigger held and the left stick pushed, in gameplay); debug: rawset(_G, "SPRINT_TEST", true).
local api = uevr.api
SPRINT_SPEED_MULT = 1.6         -- times the walking speed (375 cm/s walking -> 600)
local MIN_SPEED = 100           -- cm/s: only while really walking (not starting / stopping / blocked)
local MAX_STEP = 20             -- cm per frame at most (a long frame must not jump through things)

local function log(m) pcall(function() uevr.params.functions.log_info("[sprint] " .. m) end) end
local errors = 0
uevr.sdk.callbacks.on_pre_engine_tick(function(engine, delta)
    local on = LT_SPRINT or rawget(_G, "SPRINT_TEST")
    if not on or CINEMATIC or VEHICLE or LADDER or AIM_FROZEN then return end
    local ok, err = pcall(function()
        local pawn = api:get_local_pawn(0)
        if pawn == nil then return end
        local m = pawn.CharacterMovement
        if m == nil or m.MovementMode ~= 1 then return end -- walking on the ground only (not falling, not in cover moves)
        local vel = pawn:GetVelocity()
        local speed = math.sqrt(vel.x * vel.x + vel.y * vel.y)
        if speed < MIN_SPEED then return end
        local step = math.min(MAX_STEP, speed * (SPRINT_SPEED_MULT - 1) * delta)
        local p = pawn:K2_GetActorLocation()
        pawn:K2_SetActorLocation(Vector3d.new(p.x + vel.x / speed * step, p.y + vel.y / speed * step, p.z), true, {}, false)
    end)
    if not ok then
        errors = errors + 1
        if errors % 200 == 1 then log("error #" .. errors .. ": " .. tostring(err)) end
    end
end)
-- No game cover: in VR the player takes cover himself (crouching, stepping behind a wall). The game's
-- A (the dash on the left stick press) next to a wall snapped Marcus into cover. TCCoverComponent.bCoverEntryDisabled
-- keeps him out of it; set again every second (a new pawn after a checkpoint comes with it off).
local cover_c = api:find_uobject("Class /Script/FairlightGameFramework.FairlightCoverComponent")
local cover_check = 0
uevr.sdk.callbacks.on_pre_engine_tick(function(engine, delta)
    cover_check = cover_check + delta
    if cover_check < 1.0 then return end
    cover_check = 0
    pcall(function()
        local pawn = api:get_local_pawn(0)
        local c = pawn and pawn:GetComponentByClass(cover_c)
        -- (off again in cutscenes: set during one, the pause menu's Return to game left the game stuck paused;
        -- bisected to this flag)
        local want = not CINEMATIC
        if c ~= nil and c.bCoverEntryDisabled ~= want then
            c.bCoverEntryDisabled = want
            log("game cover entry " .. (want and "disabled" or "enabled (cutscene)"))
        end
    end)
end)
-- ...but that flag does not stop the cover entry of the game's A (the dash on the left stick press / its roadie run):
-- moving towards a wall or low cover, A slides Marcus into cover. weapon.lua sends A only while WALL_AHEAD is
-- false: nothing within COVER_AHEAD cm the way he is going (two traces, waist and knee height, pawns ignored).
WALL_AHEAD = false
local COVER_AHEAD = 250.0
local wall_t = 0
uevr.sdk.callbacks.on_pre_engine_tick(function(engine, delta)
    if rawget(_G, "DEV_NO_WALLCHECK") then return end
    wall_t = wall_t + delta
    if wall_t < 0.05 then return end
    wall_t = 0
    local ok, err = pcall(function()
        local pawn = api:get_local_pawn(0)
        if pawn == nil or world_block == nil then WALL_AHEAD = false return end
        local vel = pawn:GetVelocity()
        local dx, dy = vel.x, vel.y
        if math.sqrt(dx * dx + dy * dy) < 50 then -- not moving yet: where the left stick points (head aim: control yaw)
            local yaw = math.rad(api:get_player_controller(0).ControlRotation.y)
            local sx, sy = LEFT_STICK_X or 0, LEFT_STICK_Y or 0
            dx = math.cos(yaw) * sy - math.sin(yaw) * sx
            dy = math.sin(yaw) * sy + math.cos(yaw) * sx
        end
        local l = math.sqrt(dx * dx + dy * dy)
        if l < 0.05 then WALL_AHEAD = false return end
        dx, dy = dx / l, dy / l
        local p = pawn:K2_GetActorLocation()
        local wa = nil
        pcall(function() wa = arms_request and arms_request.weapon_object and arms_request.weapon_object:GetOwner() end)
        local hit = false
        for _, h in ipairs({ 0.0, -40.0 }) do
            local from = { x = p.x, y = p.y, z = p.z + h }
            local to = { x = p.x + dx * COVER_AHEAD, y = p.y + dy * COVER_AHEAD, z = p.z + h }
            if world_block(pawn, wa, from, to, 0) ~= nil then hit = true break end
        end
        WALL_AHEAD = hit
    end)
    if not ok then
        errors = errors + 1
        if errors % 200 == 1 then log("wall check error #" .. errors .. ": " .. tostring(err)) end
    end
end)
-- Real crouch: ducking behind something in the room must hide Marcus from the enemies. The game has
-- no crouch outside cover (Crouch() only shrinks the capsule: head 162 cm above the floor either way, measured), so his
-- own body - hidden from the player, hit by the enemies - is lowered as far as the headset went down below the highest
-- it has been (CROUCH.dead cm free for head bobbing, CROUCH.max at most). fp.lua adds CROUCH_DROP back to the camera
-- height: the view follows the headset only. Off in cutscenes / vehicles / ladders.
CROUCH_DROP = 0
local CROUCH = { dead = 10.0, max = 80.0, tau = 0.08 }
local crouch = { pawn = nil, base_z = nil, stand_h = nil, body_h = nil, body_scale = 1, kept = {} }
local DUCK_MIN_SCALE = 0.25
local crouch_head = api:find_uobject("Class /Script/Engine.KismetStringLibrary"):get_class_default_object():Conv_StringToName("b_head")
local function duck_body_scale(mesh, scale)
    local r = mesh.RelativeScale3D
    if math.abs(r.z - scale) > 0.001 then mesh:SetRelativeScale3D(Vector3d.new(r.x, r.y, scale)) end
    for _, c in ipairs(mesh.AttachChildren or {}) do
        local key = c:get_address()
        local cr = c.RelativeScale3D
        local k = crouch.kept[key]
        if k == nil then
            k = { s = cr.z }
            if c:get_class():get_fname():to_string() == "PoseableMeshComponent" then k.z = c.RelativeLocation.z end
            crouch.kept[key] = k
        end
        local want = k.s / scale
        if math.abs(cr.z - want) > 0.001 then c:SetRelativeScale3D(Vector3d.new(cr.x, cr.y, want)) end
        if k.z ~= nil then
            local rl = c.RelativeLocation
            if math.abs(rl.z - k.z / scale) > 0.01 then c:K2_SetRelativeLocation(Vector3d.new(rl.x, rl.y, k.z / scale), false, {}, true) end
        end
    end
    if scale == 1 then crouch.kept = {} end
end
local crouch_logged = {}
-- (diagnosis: a player says crouch does not work; a log line per event, at most once per `every` s each)
local function crouch_log(m, key, every)
    local now = os.clock()
    if now - (crouch_logged[key] or -1e9) < every then return end
    crouch_logged[key] = now
    log("crouch: " .. m)
end
CROUCH_LOG = crouch_log -- (debug)
local hmd_p, hmd_q = UEVR_Vector3f.new(), UEVR_Quaternionf.new()
-- The headset height is read in the view callback (as weapon.lua reads the controllers): read from the engine tick,
-- vr.get_pose / is_hmd_active cost ~12 ms a frame (measured: 72 -> 36 fps); the tick only uses the last value.
local hmd_h, hmd_h_at = nil, 0
uevr.sdk.callbacks.on_post_calculate_stereo_view_offset(function(d, vi, w2m, pos, rot)
    if vi ~= 1 then return end
    pcall(function()
        local vr = uevr.params.vr
        vr.get_pose(vr.get_hmd_index(), hmd_p, hmd_q)
        hmd_h, hmd_h_at = hmd_p.y * 100, os.clock() -- cm above the play-space floor
    end)
end)
uevr.sdk.callbacks.on_pre_engine_tick(function(engine, delta)
    local ok, err = pcall(function()
        local pawn = api:get_local_pawn(0)
        if pawn == nil or pawn.Mesh == nil or rawget(_G, "DEV_NO_CROUCH") then return end
        local mesh = pawn.Mesh
        if pawn ~= crouch.pawn then
            crouch.pawn, crouch.base_z, CROUCH_DROP = pawn, mesh.RelativeLocation.z, 0
            crouch.stand_hh = nil
            crouch.own_hh, crouch.yield = nil, false
            crouch.body_h, crouch.body_scale, crouch.kept = nil, 1, {}
            CROUCH_CAPSULE_SHIFT = 0
            CROUCH_MESH_BASE_Z = crouch.base_z -- (fp.lua: the view adds back the ACTUAL lowering of the mesh, base_z - its z)
        end
        local want = 0
        if hmd_h ~= nil and os.clock() - hmd_h_at < 0.25 and not CINEMATIC and not VEHICLE and not LADDER then
            local h = hmd_h
            local now = os.clock()
            -- stand_h = highest headset height seen; it never came down, so a recenter / lifted headset left it stale
            -- (body 19-30 cm low while standing). Reset it on a tracking jump (>25 cm in <0.25 s) and when the
            -- standing origin changes; and let it sink while walking upright (a crouch walk is slower than 150 cm/s).
            if crouch.last_h and now - crouch.last_h_at < 0.25 and math.abs(h - crouch.last_h) > 25 then
                crouch.stand_h = nil
                crouch_log(string.format("tracking jump %.0f cm, stand height reset", h - crouch.last_h), "org", 5)
            end
            crouch.last_h, crouch.last_h_at = h, now
            if now - (crouch.org_at or 0) > 0.5 then
                crouch.org_at = now
                crouch.org = crouch.org or UEVR_Vector3f.new()
                local o = crouch.org
                local px, py, pz = crouch.org_x, crouch.org_y, crouch.org_z
                uevr.params.vr.get_standing_origin(o)
                crouch.org_x, crouch.org_y, crouch.org_z = o.x, o.y, o.z
                if px then
                    local moved = (math.abs(o.x - px) + math.abs(o.y - py) + math.abs(o.z - pz)) * 100 -- cm
                    if moved > 5 then
                        crouch.stand_h = nil
                        crouch_log(string.format("standing origin moved %.0f cm, stand height reset", moved), "org", 5)
                    end
                end
            end
            crouch.stand_h = math.max(crouch.stand_h or h, h)
            local vel = pawn:GetVelocity()
            if math.sqrt(vel.x * vel.x + vel.y * vel.y) > 150 and h < crouch.stand_h and crouch.stand_h - h < 30 then
                crouch.stand_h = math.max(h, crouch.stand_h - 2 * delta)
            end
            CROUCH_STAND_H, CROUCH_HMD_H = crouch.stand_h, h -- (debug)
            local down = crouch.stand_h - h
            local dz = CROUCH.dead
            want = down <= dz and 0 or (down >= 2 * dz and down or (down - dz) * 2)
            local extra = DUCK_EXTRA_CM or 10
            want = want + extra * math.min(1, want / (2 * dz))
            want = math.max(0, math.min(CROUCH.max + extra, want))
        end
        if rawget(_G, "CROUCH_TEST") then want = CROUCH_TEST end -- debug (tests only): forced drop in cm
        local before = CROUCH_DROP
        if not crouch.down_logged and CROUCH_DROP > 20 then
            crouch.down_logged = true
            crouch_log(string.format("body down %.0f cm", CROUCH_DROP), "down", 1)
        elseif crouch.down_logged and CROUCH_DROP < 5 then
            crouch.down_logged = false
            crouch_log("up", "up", 1)
        end
        CROUCH_DROP = CROUCH_DROP + (want - CROUCH_DROP) * (1 - math.exp(-delta / CROUCH.tau))
        if want == 0 and CROUCH_DROP < 0.05 then CROUCH_DROP = 0 end
        -- every tick while crouched: the game may put the mesh back to its nominal z behind our back
        local mode = DUCK_COVER_MODE or "capsule"
        local is_crouched = pawn.bIsCrouched == true
        local cap = pawn.CapsuleComponent
        local hh = cap:GetUnscaledCapsuleHalfHeight()
        if crouch.own_hh ~= nil and math.abs(hh - crouch.own_hh) > 0.5 then
            crouch.own_hh, crouch.yield, crouch.yield_at = nil, true, os.clock()
            crouch_log("game changed the capsule, duck capsule paused", "yield", 2)
        end
        if CROUCH_DROP == 0 or (crouch.yield and os.clock() - (crouch.yield_at or 0) > 1.0) then crouch.yield = false end
        if not is_crouched and crouch.own_hh == nil and not crouch.yield then crouch.stand_hh = math.max(crouch.stand_hh or hh, hh) end
        local stand_hh = crouch.stand_hh
        local threshold = mode == "crouch25" and 25 or 40
        local game_wanted = (mode == "crouch40" or mode == "crouch25" or mode == "all") and (CROUCH_DROP > threshold or (is_crouched and CROUCH_DROP > threshold - 10))
        local capsule_mode = mode == "capsule"
        if capsule_mode and stand_hh ~= nil and not is_crouched and not crouch.yield and CROUCH_DROP > 0.5 then
            local target = math.max(cap:GetUnscaledCapsuleRadius() + 1, stand_hh - CROUCH_DROP / 2)
            if math.abs(hh - target) > 0.5 then
                local loc = pawn:K2_GetActorLocation()
                cap:SetCapsuleHalfHeight(target, false)
                pawn:K2_SetActorLocation(Vector3d.new(loc.x, loc.y, loc.z - (hh - target)), false, {}, true)
                hh = target
            end
            crouch.own_hh = hh
        elseif crouch.own_hh ~= nil and stand_hh ~= nil then
            local loc = pawn:K2_GetActorLocation()
            cap:SetCapsuleHalfHeight(stand_hh, false)
            pawn:K2_SetActorLocation(Vector3d.new(loc.x, loc.y, loc.z + (stand_hh - hh)), false, {}, true)
            hh = stand_hh
            crouch.own_hh = nil
        end
        if game_wanted and not is_crouched then
            pawn:Crouch(false)
            crouch_log(string.format("game crouch on at %.0f cm", CROUCH_DROP), "gc", 1)
        elseif not game_wanted and is_crouched then
            pawn:UnCrouch(false)
        end
        local shift = math.max(0, (crouch.stand_hh or hh) - hh)
        local shift_before = CROUCH_CAPSULE_SHIFT or 0
        CROUCH_CAPSULE_SHIFT = shift
        CROUCH_MESH_BASE_Z = crouch.base_z + shift
        if CROUCH_DROP > 0 or shift > 0 or math.abs(shift - shift_before) > 0.01 or math.abs(CROUCH_DROP - before) > 0.01 or (CROUCH_DROP == 0 and before ~= 0) then
            local r = mesh.RelativeLocation
            mesh:K2_SetRelativeLocation(Vector3d.new(r.x, r.y, crouch.base_z + shift - CROUCH_DROP), false, {}, true)
        end
        if CROUCH_DROP == 0 and shift == 0 and crouch.body_scale == 1 and not is_crouched then
            local h = mesh:GetSocketLocation(crouch_head).z - mesh:K2_GetComponentLocation().z
            crouch.body_h = math.max(crouch.body_h or h, h)
        end
        local scale = 1
        if CROUCH_DROP > 0.5 and crouch.body_h ~= nil and crouch.body_h > 50 and not rawget(_G, "DEV_NO_DUCK_SCALE") then
            local head = crouch.body_h - CROUCH_DROP
            local eye = rawget(_G, "FP_FINAL")
            if eye ~= nil then
                local loc = pawn:K2_GetActorLocation()
                if math.abs(eye.x - loc.x) < 150 and math.abs(eye.y - loc.y) < 150 then head = math.min(head, eye.z - (loc.z - hh)) end
            end
            scale = math.max(DUCK_MIN_SCALE, (head + shift) / (crouch.body_h + shift))
        end
        if scale ~= 1 or crouch.body_scale ~= 1 then duck_body_scale(mesh, scale) end
        crouch.body_scale = scale
        DUCK_BODY_SCALE, DUCK_BODY_H = scale, crouch.body_h
    end)
    if not ok then
        errors = errors + 1
        if errors % 200 == 1 then log("crouch error #" .. errors .. ": " .. tostring(err)) end
    end
end)
log("loaded")
uevr.sdk.callbacks.on_post_engine_tick(function(engine, delta)
    if crouch.body_scale == 1 then return end
    pcall(function()
        local pawn = api:get_local_pawn(0)
        if pawn ~= nil and pawn == crouch.pawn and pawn.Mesh ~= nil then duck_body_scale(pawn.Mesh, 1) end
    end)
end)
