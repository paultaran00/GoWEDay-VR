local api = uevr.api
local vr = uevr.params.vr
local FULL_STEP = 0.97
local MIN_STEP = 0.3
local LEAN_CHECK = 6.0
local HEAD_ROOM = 15.0
local VISIBILITY = 0
local ksys = api:find_uobject("Class /Script/Engine.KismetSystemLibrary"):get_class_default_object()
local hit = StructObject.new(api:find_uobject("ScriptStruct /Script/Engine.HitResult"))
local no_color = StructObject.new(api:find_uobject("ScriptStruct /Script/CoreUObject.LinearColor"))
local origin, hmd_p, hmd_q = UEVR_Vector3f.new(), UEVR_Vector3f.new(), UEVR_Quaternionf.new()
local before = nil
local enabled, enabled_at = false, -10
local function roomscale_on()
    local now = os.clock()
    if now - enabled_at > 1.0 then
        enabled_at = now
        local ok, value = pcall(function() return vr:get_mod_value("VR_RoomscaleMovement") end)
        enabled = ok and tostring(value):find("true") ~= nil
    end
    return enabled
end
local function lean_allowed(pawn, loc, lean)
    local eye = rawget(_G, "FP_FINAL")
    if rawget(_G, "ROOMWALL_FREE") or lean < LEAN_CHECK or eye == nil then return lean end
    local gx, gy = eye.x - loc.x, eye.y - loc.y
    local g = math.sqrt(gx * gx + gy * gy)
    if g < 1 then return lean end
    local reach = lean + HEAD_ROOM + 5
    local ok, got = pcall(ksys.LineTraceSingle, ksys, pawn, Vector3d.new(loc.x, loc.y, eye.z), Vector3d.new(loc.x + gx / g * reach, loc.y + gy / g * reach, eye.z),
        VISIBILITY, false, {}, 0, hit, true, no_color, no_color, 0.0)
    if not ok or not got then return lean end
    return math.max(0, math.min(lean, hit.Distance - HEAD_ROOM))
end
uevr.sdk.callbacks.on_early_calculate_stereo_view_offset(function(device, view_index, world_to_meters, position, rotation, is_double)
    before = nil
    if rawget(_G, "DEV_NO_ROOMWALL") then return end
    pcall(function()
        if not roomscale_on() then return end
        local pawn = api:get_local_pawn(0)
        if pawn == nil then return end
        local loc = pawn:K2_GetActorLocation()
        vr.get_standing_origin(origin)
        vr.get_pose(vr.get_hmd_index(), hmd_p, hmd_q)
        before = { x = loc.x, y = loc.y, ox = origin.x, oz = origin.z, dx = hmd_p.x - origin.x, dz = hmd_p.z - origin.z }
    end)
end)
uevr.sdk.callbacks.on_post_calculate_stereo_view_offset(function(device, view_index, world_to_meters, position, rotation, is_double)
    if before == nil then return end
    local b = before
    before = nil
    pcall(function()
        local pawn = api:get_local_pawn(0)
        if pawn == nil then return end
        vr.get_standing_origin(origin)
        if math.abs(origin.x - b.ox) < 1e-6 and math.abs(origin.z - b.oz) < 1e-6 then return end
        local wanted = math.sqrt(b.dx * b.dx + b.dz * b.dz) * world_to_meters
        if wanted < MIN_STEP then return end
        local loc = pawn:K2_GetActorLocation()
        local made = math.min(1, math.sqrt((loc.x - b.x) ^ 2 + (loc.y - b.y) ^ 2) / wanted)
        if made >= FULL_STEP then return end
        local keep = lean_allowed(pawn, loc, (1 - made) * wanted) / wanted
        ROOMWALL_LEAN = keep * wanted
        origin.x = b.ox + (1 - keep) * b.dx
        origin.z = b.oz + (1 - keep) * b.dz
        vr.set_standing_origin(origin)
    end)
end)
