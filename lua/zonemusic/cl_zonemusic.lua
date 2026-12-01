--[[
    ZoneMusic - CLIENT (v7.0.0 rewrite from scratch)
    =================================================
    Audio 3D indoor/outdoor, fondu d'entree/sortie, occlusion murs,
    widget style Spotify en DHTML, reseau avec le resolver Python.
    Compatible avec sv_zonemusic.lua v7.0.0 (protocole net inchangé pour
    ZoneMusic_Play ; nouveaux champs lus depuis ZoneMusic_Queue).
]]

local cfg = ZoneMusic.Config
ZoneMusic.Zones       = ZoneMusic.Zones or {}
ZoneMusic.Playing     = ZoneMusic.Playing or {}
ZoneMusic.QueueState  = ZoneMusic.QueueState or {}

-- =========================================================
-- CONFIGURATION AUDIO 3D
-- =========================================================

local VOLUME_CVAR = CreateClientConVar(
    "zonemusic_volume",
    tostring(cfg.DefaultVolume or 1),
    true, false,
    "Volume de la musique de zone (0 à 2000 pourcent)"
)

local MAX_DISTANCE        = cfg.SoundMaxDistance or 2400
local DOOR_DISTANCE       = cfg.DoorTransitionDistance or 350
local EXIT_MARGIN         = cfg.ExitMargin or 150
local TRANSITION_SPEED    = cfg.TransitionSpeed or 4
local CHECK_INTERVAL      = cfg.CheckInterval or 0.1
local RESYNC_INTERVAL     = cfg.ResyncInterval or 3
local RESYNC_THRESHOLD    = cfg.ResyncThreshold or 0.45
local OCCLUDED_MULTIPLIER = cfg.OccludedOutdoorMultiplier or 0.28

-- =========================================================
-- ETAT AUDIO ACTIF (canaux, volumes, position)
-- =========================================================

local active = {
    id             = nil,
    indoor         = nil,
    outdoor        = nil,
    single         = false,
    single3D       = false,
    token          = 0,
    position       = nil,
    indoorVolume   = 0,
    outdoorVolume  = 0,
    targetIndoor   = 0,
    targetOutdoor  = 0,
    endSent        = false
}

local function validChannel(ch)
    return ch ~= nil and IsValid(ch)
end

local function stopChannel(ch)
    if validChannel(ch) then
        pcall(ch.Stop, ch)
    end
end

local function safeCall(ch, method, ...)
    if not validChannel(ch) or not isfunction(ch[method]) then return false end
    return pcall(ch[method], ch, ...)
end

local function stopActive()
    active.token = active.token + 1
    stopChannel(active.indoor)
    if active.outdoor ~= active.indoor then
        stopChannel(active.outdoor)
    end

    active.id            = nil
    active.indoor        = nil
    active.outdoor       = nil
    active.single        = false
    active.single3D      = false
    active.position      = nil
    active.indoorVolume  = 0
    active.outdoorVolume = 0
    active.targetIndoor  = 0
    active.targetOutdoor = 0
    active.endSent       = false
end

local function reportTrackEnded()
    if not active.id or active.endSent then return end
    active.endSent = true
    net.Start("ZoneMusic_TrackEnded")
    net.WriteString(tostring(active.id))
    net.SendToServer()
end

local function smoothStep(v)
    v = math.Clamp(v, 0, 1)
    return v * v * (3 - 2 * v)
end

local function getZoneCenter(zone)
    return Vector(
        (zone.min.x + zone.max.x) * 0.5,
        (zone.min.y + zone.max.y) * 0.5,
        (zone.min.z + zone.max.z) * 0.5
    )
end

local function getClosestPoint(pos, zone)
    return Vector(
        math.Clamp(pos.x, zone.min.x, zone.max.x),
        math.Clamp(pos.y, zone.min.y, zone.max.y),
        math.Clamp(pos.z, zone.min.z, zone.max.z)
    )
end

local function getDistanceToZone(pos, zone)
    return pos:Distance(getClosestPoint(pos, zone))
end

local function findBestZone(pos)
    local bestID, bestDist = nil, math.huge
    for id, zone in pairs(ZoneMusic.Zones) do
        if ZoneMusic.Playing[id] and zone.min and zone.max then
            local dist = getDistanceToZone(pos, zone)
            if dist <= MAX_DISTANCE + EXIT_MARGIN and dist < bestDist then
                bestID, bestDist = id, dist
            end
        end
    end
    return bestID, bestDist
end

local function calculateVolumes(dist)
    local transition = smoothStep(dist / math.max(DOOR_DISTANCE, 1))
    local indoor = 1 - transition
    local outdoorFade = 1 - smoothStep(dist / math.max(MAX_DISTANCE, 1))
    local outdoor = transition * outdoorFade
    return indoor, outdoor
end

local function hasOccludingWall(ply, zone)
    if not IsValid(ply) then return false end
    local tr = util.TraceLine({
        start  = ply:EyePos(),
        endpos = getZoneCenter(zone),
        filter = ply,
        mask   = MASK_SOLID
    })
    return tr.Hit and not tr.HitSky
end

local function expectedTrackTime(track)
    local ref = track.paused and (tonumber(track.pausedAt) or CurTime()) or CurTime()
    return math.max(0, ref - (tonumber(track.start) or ref))
end

local function configure3D(ch, pos, enabled)
    if not validChannel(ch) then return false end
    enabled = enabled == true
    safeCall(ch, "Set3DEnabled", enabled)
    if not enabled then return true end
    safeCall(ch, "SetPos", pos)
    safeCall(ch, "Set3DFadeDistance", 0, MAX_DISTANCE * 1.5)
    return true
end

local function createChannel(url, token, callback, spatial3D)
    local flags = spatial3D and "3d noblock noplay" or "noblock noplay"
    sound.PlayURL(url, flags, function(ch, errID, errName)
        if token ~= active.token then
            stopChannel(ch)
            return
        end
        if not validChannel(ch) then
            print("[ZoneMusic] Echec chargement audio : " .. tostring(errName or errID))
            callback(nil)
            return
        end
        callback(ch)
    end)
end

-- =========================================================
-- LECTURE D'UNE ZONE (chargement des canaux indoor + outdoor)
-- =========================================================

local function startZone(id)
    local track = ZoneMusic.Playing[id]
    local zone  = ZoneMusic.Zones[id]
    if not track or not zone then
        stopActive()
        return
    end

    stopActive()
    active.id = id
    local token = active.token

    local indoorURL  = track.url
    local outdoorURL = track.outdoor_url or track.url
    local pos        = getZoneCenter(zone)
    active.position  = pos

    local single = (indoorURL == outdoorURL)
    active.single  = single

    local pending = single and 1 or 2
    local completed = false
    local indoorFailed = false

    local function finishLoading()
        if completed or pending > 0 then return end
        completed = true
        if token ~= active.token then return end

        if indoorFailed or not validChannel(active.indoor) then
            stopActive()
            chat.AddText(Color(255, 100, 100), "[Musique] Impossible de charger la musique.")
            return
        end

        if not active.single and not validChannel(active.outdoor) then
            active.single = true
            print("[ZoneMusic] Version exterieure indisponible, version interieure conservee.")
        end

        local current = ZoneMusic.Playing[id]
        if not current then
            stopActive()
            return
        end

        local expected = expectedTrackTime(current)
        if current.duration and current.duration > 0 and expected >= current.duration then
            stopActive()
            return
        end

        local channels = { active.indoor }
        if not active.single then
            table.insert(channels, active.outdoor)
        end

        for _, ch in ipairs(channels) do
            if validChannel(ch) then
                local len = ch:GetLength()
                if len > 0 and expected >= len then
                    if (tonumber(current.duration) or 0) <= 0 then
                        reportTrackEnded()
                    end
                    stopActive()
                    return
                end
                local ok = pcall(function()
                    ch:SetTime(expected)
                    ch:SetVolume(0)
                    ch:Play()
                    if current.paused and isfunction(ch.Pause) then
                        ch:Pause()
                    end
                end)
                if not ok then
                    stopActive()
                    chat.AddText(Color(255, 100, 100), "[Musique] Impossible de synchroniser la lecture.")
                    return
                end
            end
        end

        chat.AddText(Color(120, 200, 255), "[Musique] ", color_white, current.title or "Lecture en cours")
    end

    local function channelReady(kind, ch)
        if token ~= active.token then
            stopChannel(ch)
            return
        end
        pending = pending - 1
        if not ch then
            if kind == "indoor" then
                indoorFailed = true
            else
                active.single = true
            end
            finishLoading()
            return
        end
        if kind == "indoor" then
            active.indoor = ch
        else
            active.outdoor = ch
        end
        configure3D(ch, pos, kind == "outdoor")
        finishLoading()
    end

    createChannel(indoorURL, token, function(ch) channelReady("indoor", ch) end, false)
    if not single then
        createChannel(outdoorURL, token, function(ch) channelReady("outdoor", ch) end, true)
    end
end

-- =========================================================
-- BOUCLE AUDIO (Check + Resync)
-- =========================================================

timer.Remove("ZoneMusic_Check")
timer.Create("ZoneMusic_Check", CHECK_INTERVAL, 0, function()
    local ply = LocalPlayer()
    if not IsValid(ply) then return end

    local pos = ply:GetPos()
    local id, dist = findBestZone(pos)

    if not id then
        if active.id then stopActive() end
        return
    end

    if active.id ~= id then
        startZone(id)
        return
    end

    if not validChannel(active.indoor) then return end

    local zone = ZoneMusic.Zones[id]
    local indoor, outdoor = calculateVolumes(dist)
    local userVol = math.Clamp(VOLUME_CVAR:GetFloat(), 0, cfg.MaxVolume or 20)
    local state = ZoneMusic.QueueState and ZoneMusic.QueueState[id]
    userVol = userVol * math.Clamp((state and tonumber(state.globalVolume) or 100) / 100, 0, 20)

    if active.single then
        local shouldBe3D = dist > 1
        if active.single3D ~= shouldBe3D then
            active.single3D = shouldBe3D
            configure3D(active.indoor, active.position, shouldBe3D)
        end
        active.targetIndoor  = math.max(indoor, outdoor) * userVol
        active.targetOutdoor = 0
    else
        if outdoor > 0 and hasOccludingWall(ply, zone) then
            outdoor = outdoor * OCCLUDED_MULTIPLIER
        end
        active.targetIndoor  = indoor * userVol
        active.targetOutdoor = outdoor * userVol
    end

    local delta = math.Clamp(FrameTime() * TRANSITION_SPEED, 0, 1)
    active.indoorVolume  = Lerp(delta, active.indoorVolume,  active.targetIndoor)
    active.outdoorVolume = Lerp(delta, active.outdoorVolume, active.targetOutdoor)

    if validChannel(active.indoor) then
        active.indoor:SetVolume(math.Clamp(active.indoorVolume, 0, cfg.MaxVolume or 20))
    end
    if not active.single and validChannel(active.outdoor) then
        active.outdoor:SetVolume(math.Clamp(active.outdoorVolume, 0, cfg.MaxVolume or 20))
    end
end)

timer.Remove("ZoneMusic_Resync")
timer.Create("ZoneMusic_Resync", RESYNC_INTERVAL, 0, function()
    if not active.id then return end
    local track = ZoneMusic.Playing[active.id]
    if not track then
        stopActive()
        return
    end

    local expected = expectedTrackTime(track)
    if track.duration and track.duration > 0 and expected >= track.duration then
        stopActive()
        return
    end

    local channels = { active.indoor }
    if not active.single then
        table.insert(channels, active.outdoor)
    end

    for _, ch in ipairs(channels) do
        if validChannel(ch) then
            local len = ch:GetLength()
            if len > 0 and expected >= len then
                if (tonumber(track.duration) or 0) <= 0 then
                    reportTrackEnded()
                end
                stopActive()
                return
            end
            local actual = ch:GetTime()
            if math.abs(actual - expected) > RESYNC_THRESHOLD then
                pcall(ch.SetTime, ch, expected)
            end
        end
    end
end)

-- =========================================================
-- DEBUG HELPER
-- =========================================================

local function ZM_Log(msg)
    print("[ZoneMusic-UI] " .. msg)
end

-- =========================================================
-- RESEAU : Reception des donnees serveur
-- =========================================================

net.Receive("ZoneMusic_Zones", function()
    ZoneMusic.Zones = net.ReadTable() or {}
    print("[ZoneMusic] Zones recues : " .. table.Count(ZoneMusic.Zones))
    if active.id then
        if not ZoneMusic.Zones[active.id] then
            stopActive()
        elseif ZoneMusic.Playing[active.id] then
            startZone(active.id)
        end
    end
end)

-- ZoneMusic_Play : ordre des champs DOIT correspondre a sv_zonemusic.lua
-- (sendPlay ecrit de maniere sequentielle, pas de net.WriteTable ici).
net.Receive("ZoneMusic_Play", function()
    local id = net.ReadString()
    ZoneMusic.Playing[id] = {
        url           = net.ReadString(),
        outdoor_url   = net.ReadString(),
        title         = net.ReadString(),
        start         = net.ReadFloat(),
        duration      = net.ReadFloat(),
        thumbnail     = net.ReadString(),
        requester     = net.ReadString(),
        paused        = net.ReadBool(),
        pausedAt      = (function() local v = net.ReadFloat(); return v > 0 and v or nil end)(),
    }
    print("[ZoneMusic] Play recu zone=" .. id .. " title=" .. ZoneMusic.Playing[id].title .. " thumbnail=" .. ZoneMusic.Playing[id].thumbnail)
    if active.id == id then
        startZone(id)
    end
    ZM_Log("ZoneMusic_Play received for id=" .. id)
    ZM_NextPush = 0
end)

-- Forcer resync a la connexion
hook.Add("InitPostEntity", "ZoneMusic_ForceResync", function()
    timer.Simple(5, function()
        RunConsoleCommand("zonemusic_debug")
        ZM_Log("Requesting full sync from server...")
        -- Le serveur renvoie tout a PlayerInitialSpawn (4s apres join)
    end)
end)

net.Receive("ZoneMusic_Queue", function()
    local id = net.ReadString()
    ZoneMusic.QueueState[id] = net.ReadTable() or {}
end)

net.Receive("ZoneMusic_Stop", function()
    local id = net.ReadString()
    ZoneMusic.Playing[id] = nil
    if active.id == id then
        stopActive()
    end
end)

net.Receive("ZoneMusic_Volume", function()
    local val = math.Clamp(net.ReadUInt(11), 0, 2000)
    RunConsoleCommand("zonemusic_volume", tostring(val / 100))
end)

hook.Remove("ShutDown", "ZoneMusic_Cleanup")
hook.Add("ShutDown", "ZoneMusic_Cleanup", function()
    stopActive()
    timer.Remove("ZoneMusic_Check")
    timer.Remove("ZoneMusic_Resync")
end)

-- =========================================================
-- WIDGET SPOTIFY-STYLE (v7.0.0)
-- =========================================================

local ZM_Player, ZM_HTML
local ZM_Expanded   = false
local ZM_CursorEnabled = false
local ZM_Alpha      = 0
local ZM_HUDZoneID  = nil
local ZM_Ready      = false
local ZM_NextPush   = 0
local ZM_F3WasDown  = false
local ZM_MutedVolume = nil
local ZM_FFT        = {}
local ZM_InputState = nil
local ZM_ClickerOwned = false

local MINI_W, MINI_H = 440, 96
local FULL_W, FULL_H = 440, 760

local function ZM_VoteCount(action)
    local state = ZM_HUDZoneID and ZoneMusic.QueueState and ZoneMusic.QueueState[ZM_HUDZoneID]
    local votes = state and state.votes and state.votes[action] or {}
    local n = 0
    for _ in pairs(votes) do n = n + 1 end
    return n
end

local function ZM_Send(action, value)
    local id = ZM_HUDZoneID or active.id
    if not id then return end
    net.Start("ZoneMusic_Action")
    net.WriteString(action)
    net.WriteString(tostring(id))
    if action == "admin_volume" then
        net.WriteUInt(math.Clamp(math.floor(tonumber(value) or 100), 0, 2000), 11)
    elseif action == "admin_remove" then
        net.WriteString(string.sub(tostring(value or ""), 1, 80))
    end
    net.SendToServer()
end

local function ZM_Spectrum()
    local ch = validChannel(active.indoor) and active.indoor
        or (validChannel(active.outdoor) and active.outdoor or nil)
    local bars = {}
    if ch and isfunction(ch.FFT) then
        local ok, count = pcall(ch.FFT, ch, ZM_FFT, FFT_256)
        if ok and (tonumber(count) or 0) > 0 then
            for i = 1, 24 do
                local idx = math.floor(1 + (i - 1) ^ 1.6)
                bars[i] = math.Clamp((ZM_FFT[idx] or 0) * 9, 0, 1)
            end
            return bars
        end
    end
    for i = 1, 24 do bars[i] = 0 end
    return bars
end

-- Construis l'etat envoye au widget HTML.
local function ZM_State()
    local ply = LocalPlayer()
    local id = ZM_HUDZoneID and tostring(ZM_HUDZoneID) or nil
    local zone = id and ZoneMusic.Zones[id]
    local track = id and ZoneMusic.Playing[id]
    local qs = id and ZoneMusic.QueueState and ZoneMusic.QueueState[id] or {}

    local current, duration = 0, 0
    if track then
        current = expectedTrackTime(track)
        duration = tonumber(track.duration) or 0
        if active.id == id then
            local ch = validChannel(active.indoor) and active.indoor
                or (validChannel(active.outdoor) and active.outdoor or nil)
            if ch then
                local ok, r = pcall(ch.GetTime, ch)
                if ok and tonumber(r) then current = r end
                ok, r = pcall(ch.GetLength, ch)
                if ok and tonumber(r) and r > 0 then duration = r end
            end
        end
    end

    local queue = {}
    for i, item in ipairs(qs.queue or {}) do
        queue[i] = {
            id              = tostring(item.id or ""),
            title           = tostring(item.title or "Musique"),
            short_title     = tostring(item.short_title or ""),
            primary_artist  = tostring(item.primary_artist or ""),
            featured_artists= item.featured_artists or {},
            requester       = tostring(item.requester or "Inconnu"),
            thumbnail       = tostring(item.thumbnail or ""),
            duration        = tonumber(item.duration) or 0
        }
    end
    local history = {}
    for i, item in ipairs(qs.history or {}) do
        history[i] = {
            title    = tostring(item.title or ""),
            requester = tostring(item.requester or "")
        }
    end

    return {
        zone       = zone and zone.name or "",
        expanded   = ZM_Expanded,
        cursor     = ZM_CursorEnabled,
        admin      = IsValid(ply) and ply:Alive() and zone ~= nil
            and ZoneMusic.IsInZone(ply:GetPos(), zone) and cfg.IsAdmin(ply),
        globalVolume = tonumber(qs.globalVolume) or 100,
        version    = ZoneMusic.Version or "7.0.0",
        track      = track and {
            title         = tostring(track.title or "Musique"),
            short_title   = tostring(track.short_title or ""),
            primary_artist= tostring(track.primary_artist or ""),
            requester     = tostring(track.requester or "Inconnu"),
            thumbnail     = tostring(track.thumbnail or ""),
            paused        = track.paused == true,
            current       = current,
            duration      = duration
        } or false,
        volume     = math.floor(VOLUME_CVAR:GetFloat() * 100 + 0.5),
        maxVolume  = math.floor((cfg.MaxVolume or 20) * 100),
        votes      = {skip = ZM_VoteCount("skip"), previous = ZM_VoteCount("previous")},
        queue      = queue,
        history    = history,
        spectrum   = ZM_Spectrum()
    }
end

-- Page HTML embarquée (sans Google Fonts, design Spotify-style).
local ZM_PAGE = [==[
<!DOCTYPE html><html><head><meta charset="utf-8">
<style>
*{box-sizing:border-box;margin:0;padding:0;user-select:none}
html,body{background:transparent;overflow:hidden;font-family:'Segoe UI',system-ui,-apple-system,BlinkMacSystemFont,Roboto,Arial,sans-serif;color:#fff}
:root{--g:#1ed760;--g2:#1db954;--bg:#121212;--card:#181818;--mut:#b3b3b3;--line:rgba(255,255,255,.1)}
#p{position:absolute;inset:0;margin:6px;border-radius:18px;overflow:hidden;background:var(--bg);box-shadow:none}
#bgart{position:absolute;inset:0;background-size:cover;background-position:center;filter:blur(40px) saturate(1.6);opacity:.55;transition:background-image .6s}
#shade{position:absolute;inset:0;background:linear-gradient(180deg,rgba(18,18,18,.25) 0%,rgba(18,18,18,.85) 55%,#121212 100%)}
#c{position:relative;height:100%;display:flex;flex-direction:column}
#mini{display:flex;align-items:center;gap:12px;padding:12px 14px;height:84px;flex:none;cursor:pointer}
#mini .meta{overflow:hidden}
#zn{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
#mini:hover{background:rgba(255,255,255,.035)}
.art{background:#282828 center/cover no-repeat;border-radius:8px;box-shadow:0 6px 18px rgba(0,0,0,.5);flex:none;display:flex;align-items:center;justify-content:center;color:#535353;font-size:26px}
#mart{width:60px;height:60px}
.meta{flex:1 1 0;min-width:0}
.tag{font-size:10px;font-weight:800;letter-spacing:1.6px;color:var(--g);text-transform:uppercase;display:flex;align-items:center;gap:6px}
.tag .dot{width:6px;height:6px;border-radius:50%;background:var(--g);box-shadow:0 0 8px var(--g);animation:pl 1.4s infinite}
@keyframes pl{50%{opacity:.3}}
.t{font-size:15px;font-weight:800;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;margin-top:3px}
.s{font-size:12px;color:var(--mut);font-weight:500;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;margin-top:2px}
#eq{display:flex;align-items:flex-end;gap:2px;height:28px;flex:none}
#eq i{display:block;width:3px;border-radius:2px;background:var(--g);height:3px;transition:height .1s}
.ib{width:34px;height:34px;border-radius:50%;border:none;background:rgba(255,255,255,.07);color:#fff;display:flex;align-items:center;justify-content:center;cursor:pointer;flex:none;transition:.15s}
.ib:hover{background:rgba(255,255,255,.16);transform:scale(1.06)}
.ib svg{width:16px;height:16px;fill:currentColor}
#mbar{position:absolute;left:0;right:0;top:82px;height:2px;background:rgba(255,255,255,.08)}
#mbar div{height:100%;background:var(--g);width:0}
#full{flex:1;display:none;flex-direction:column;padding:6px 22px 16px;min-height:0;overflow-y:auto}
#full>*{flex-shrink:0}
#full::-webkit-scrollbar{width:5px}#full::-webkit-scrollbar-thumb{background:var(--mut);border-radius:4px}
.expanded #full{display:flex}
.expanded #mbar{display:none}
#bigart{width:180px;height:180px;margin:6px auto 8px;border-radius:10px;font-size:64px;box-shadow:0 20px 50px rgba(0,0,0,.65)}
#ft{font-size:21px;font-weight:900;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
#fs{font-size:13px;color:var(--mut);margin-top:4px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
#prog{margin-top:14px}
#track{position:relative;height:4px;border-radius:4px;background:rgba(255,255,255,.2)}
#fill{position:absolute;left:0;top:0;bottom:0;border-radius:4px;background:#fff;width:0}
#prog:hover #fill{background:var(--g)}
#knob{position:absolute;top:50%;width:12px;height:12px;margin:-6px 0 0 -6px;border-radius:50%;background:#fff;opacity:0;transition:opacity .15s}
#prog:hover #knob{opacity:1}
#times{display:flex;justify-content:space-between;font-size:11px;color:var(--mut);margin-top:6px;font-weight:600}
#ctl{display:flex;align-items:center;justify-content:center;gap:26px;margin-top:6px}
.cb{position:relative;border:none;background:none;color:#b3b3b3;cursor:pointer;display:flex;align-items:center;justify-content:center;transition:.15s}
.cb:hover{color:#fff;transform:scale(1.08)}
.cb svg{width:22px;height:22px;fill:currentColor}
.cb .v{position:absolute;top:-6px;right:-12px;font-size:9px;font-weight:800;background:var(--g);color:#000;border-radius:8px;padding:1px 5px;display:none}
#play{width:54px;height:54px;border-radius:50%;background:#fff;color:#000}
#play:hover{transform:scale(1.07);background:#fff;color:#000}
#play svg{width:24px;height:24px}
#play.dis{opacity:.35;pointer-events:none}
#vol{display:flex;align-items:center;gap:10px;margin-top:14px}
#vol input{flex:1;-webkit-appearance:none;height:4px;border-radius:4px;background:linear-gradient(90deg,var(--g) var(--p,30%),rgba(255,255,255,.2) var(--p,30%));outline:none}
#vol input::-webkit-slider-thumb{-webkit-appearance:none;width:12px;height:12px;border-radius:50%;background:#fff;cursor:pointer}
#vv{font-size:11px;color:var(--mut);width:44px;text-align:right;font-weight:700}
#qh{display:flex;justify-content:space-between;align-items:baseline;margin-top:16px;padding-top:12px;border-top:1px solid var(--line)}
#qh b{font-size:14px;font-weight:800}
#qh span{font-size:11px;color:var(--mut);font-weight:600}
#q{flex:1 0 96px;overflow-y:auto;margin-top:8px;min-height:96px}
#q::-webkit-scrollbar{width:5px}#q::-webkit-scrollbar-thumb{background:#535353;border-radius:4px}
.row{display:flex;align-items:center;gap:10px;padding:6px 8px;border-radius:6px}
.row:hover{background:rgba(255,255,255,.08)}
.row .n{width:16px;font-size:12px;color:var(--mut);text-align:right;font-weight:600}
.row .art{width:40px;height:40px;border-radius:4px;font-size:16px}
.row .meta .t{font-size:13px;margin:0}
.row .d{font-size:11px;color:var(--mut)}
.empty{color:var(--mut);font-size:12px;text-align:center;padding:16px}
.hint{font-size:10px;color:#6a6a6a;text-align:center;margin-top:8px}
.hint b{color:var(--mut)}
#admin{display:none;border-top:1px solid var(--line);margin-top:12px;padding-top:10px;flex:none}
.adminlabel{font-size:10px;color:var(--g);font-weight:800}
#adminctl{display:flex;gap:14px;justify-content:center;margin:8px 0}
#global{display:flex;align-items:center;gap:10px;font-size:11px;color:var(--mut)}
#gv{flex:1;min-width:0;accent-color:var(--g)}#gval{width:46px;text-align:right}
.ib:disabled{opacity:.3;cursor:default;transform:none}.danger:hover{color:#ff7474}
@media(max-height:690px){#bigart{width:112px;height:112px;margin:4px auto 8px}#full{padding:4px 16px 10px}#qh{margin-top:10px}#vol{margin-top:8px}}
@media(max-height:590px){#bigart{width:80px;height:80px;margin:0 auto 6px}#ctl{gap:20px}#play{width:44px;height:44px}#prog{margin-top:8px}#admin{margin-top:8px;padding-top:6px}}
@media(max-width:380px){#eq{display:none}#mini{gap:8px;padding:12px 10px}#mart{width:48px;height:48px}}
@media(prefers-reduced-motion:reduce){*{animation:none!important;transition:none!important}}
</style></head><body>
<div id="p"><div id="bgart"></div><div id="shade"></div><div id="c">
 <div id="mini" role="button" tabindex="0" aria-label="Ouvrir ou refermer le lecteur" onclick="if(window.zm)zm.toggle()">
  <div id="mart" class="art">&#9835;</div>
  <div class="meta"><div class="tag"><span class="dot"></span><span id="zn">Zone Music</span></div>
   <div class="t" id="mt">Aucune musique</div><div class="s" id="ms">Tape /music <titre ou lien></div></div>
  <div id="eq"></div>
  <button class="ib" id="tog" title="Ouvrir / refermer" onclick="if(window.zm)zm.toggle()"><svg viewBox="0 0 24 24" id="togi"><path d="M7 10l5 5 5-5z"/></svg></button>
 </div>
 <div id="mbar"><div id="mfill"></div></div>
 <div id="full">
  <div id="bigart" class="art">&#9835;</div>
  <div id="ft">Aucune musique</div><div id="fs">&nbsp;</div>
  <div id="prog"><div id="track"><div id="fill"></div><div id="knob"></div></div>
   <div id="times"><span id="tc">0:00</span><span id="td">--:--</span></div></div>
  <div id="ctl">
   <button class="cb" onclick="if(window.zm)zm.action('previous')" title="Voter : precedent"><svg viewBox="0 0 24 24"><path d="M6 6h2v12H6zm3.5 6l8.5 6V6z"/></svg><span class="v" id="vp"></span></button>
   <button class="cb" id="play" onclick="if(window.zm)zm.action(S.track&&S.track.paused?'resume':'pause')"><svg viewBox="0 0 24 24" id="pi"></svg></button>
   <button class="cb" onclick="if(window.zm)zm.action('skip')" title="Voter : passer"><svg viewBox="0 0 24 24"><path d="M6 18l8.5-6L6 6v12zM16 6v12h2V6h-2z"/></svg><span class="v" id="vs"></span></button>
  </div>
  <div id="vol">
   <button class="ib" onclick="if(window.zm)zm.mute()" style="width:28px;height:28px;background:none"><svg viewBox="0 0 24 24" id="vi"></svg></button>
   <input type="range" id="vr" min="0" max="2000" step="5" oninput="volIn(this.value)">
   <span id="vv">100%</span>
  </div>
  <div id="admin">
   <div class="adminlabel">Administration</div>
   <div id="adminctl">
    <button class="ib" id="aprev" onclick="if(window.zm)zm.admin('admin_previous')" title="Precedent immediat"><svg viewBox="0 0 24 24"><path d="M6 6h2v12H6zm3.5 6l8.5 6V6z"/></svg></button>
    <button class="ib" id="apause" onclick="if(window.zm)zm.admin(S.track&&S.track.paused?'admin_resume':'admin_pause')" title="Pause / reprise"><svg viewBox="0 0 24 24" id="api"></svg></button>
    <button class="ib" id="anext" onclick="if(window.zm)zm.admin('admin_skip')" title="Suivant immediat"><svg viewBox="0 0 24 24"><path d="M6 18l8.5-6L6 6v12zM16 6v12h2V6h-2z"/></svg></button>
    <button class="ib danger" id="astop" onclick="if(window.zm)zm.admin('admin_stop')" title="Arreter et vider la file"><svg viewBox="0 0 24 24"><path d="M6 6h12v12H6z"/></svg></button>
   </div>
   <label id="global"><span>Volume de la zone</span><input type="range" id="gv" min="0" max="2000" step="5" oninput="globalDrag=Date.now();$('gval').textContent=this.value+'%'" onchange="if(window.zm)zm.admin('admin_volume',Number(this.value))"><span id="gval">100%</span></label>
  </div>
  <div id="qh"><b>File d'attente</b><span id="qc">0 titre</span></div>
  <div id="q"></div>
  <div class="hint"><b>F3</b> pour activer / couper la souris &middot; votes : precedent / passer &middot; v<span id="ver"></span></div>
 </div>
</div></div>
<script>
var S={},dragging=0,lastArt=null,lastQ=null;
var IC={play:'<path d="M8 5v14l11-7z"/>',pause:'<path d="M6 19h4V5H6v14zm8-14v14h4V5h-4z"/>',
 von:'<path d="M3 9v6h4l5 5V4L7 9H3zm13.5 3A4.5 4.5 0 0014 8v8a4.5 4.5 0 002.5-4zM14 3.2v2.1a7 7 0 010 13.4v2.1a9 9 0 000-17.6z"/>',
 voff:'<path d="M16.5 12A4.5 4.5 0 0014 8v2.2l2.45 2.45c.03-.2.05-.42.05-.65zM19 12c0 .94-.2 1.82-.54 2.64l1.51 1.51A8.8 8.8 0 0021 12a9 9 0 00-7-8.77v2.06A7 7 0 0119 12zM4.27 3L3 4.27 7.73 9H3v6h4l5 5v-6.73l4.25 4.25c-.67.52-1.42.93-2.25 1.18v2.06a9 9 0 003.69-1.81L19.73 21 21 19.73l-9-9L4.27 3zM12 4L9.91 6.09 12 8.18V4z"/>',
 down:'<path d="M7 10l5 5 5-5z"/>',up:'<path d="M7 14l5-5 5 5z"/>'};
var globalDrag=0;
var eq=document.getElementById('eq');for(var i=0;i<12;i++)eq.appendChild(document.createElement('i'));
function $(id){return document.getElementById(id)}
function esc(s){return String(s==null?'':s).replace(/[&<>"']/g,function(c){return{'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]})}
function fmt(v){v=Math.max(0,Math.floor(v||0));return Math.floor(v/60)+':'+('0'+v%60).slice(-2)}
function img(el,url){if(/^https?:\/\//.test(url||'')){el.style.backgroundImage='url("'+url.replace(/"/g,'%22')+'")';el.innerHTML=''}else{el.style.backgroundImage='';el.innerHTML='&#9835;'}}
function volIn(v){dragging=Date.now();paintVol(v);if(window.zm)zm.volume(Number(v))}
function paintVol(v){var r=$('vr');r.value=v;r.style.setProperty('--p',(v/r.max*100)+'%');$('vv').textContent=v+'%';$('vi').innerHTML=v>0?IC.von:IC.voff}
function U(s){S=s;var t=s.track;
 document.body.className=s.expanded?'expanded':'';
 $('togi').innerHTML=s.expanded?IC.up:IC.down;
 $('zn').textContent=s.zone||'Zone Music';
 $('ver').textContent=s.version||'7.0.0';
 var art=t?t.thumbnail:'';
 if(art!==lastArt){lastArt=art;img($('mart'),art);img($('bigart'),art);
  $('bgart').style.backgroundImage=/^https?:/.test(art)?'url("'+art.replace(/"/g,'%22')+'")':'none'}
 $('mt').textContent=t?t.title:'Aucune musique';
 $('ft').textContent=t?t.title:'Aucune musique en cours';
 var sub = '';
 if(t){
   sub = (t.paused?'En pause · ':'')+'Demandée par '+t.requester;
   if(t.short_title&&t.short_title!=''){sub+='  |  '+t.short_title;}
   if(t.primary_artist&&t.primary_artist!=''){sub+='  ·  '+t.primary_artist;}
 }
 $('ms').textContent=t?sub:'Tape /music <titre ou lien>';
 $('fs').textContent=t?'Demandée par '+t.requester:'La zone attend sa première musique';
 var pct=t&&t.duration>0?Math.min(1,t.current/t.duration)*100:0;
 $('fill').style.width=pct+'%';$('knob').style.left=pct+'%';$('mfill').style.width=pct+'%';
 $('tc').textContent=fmt(t?t.current:0);$('td').textContent=t&&t.duration>0?fmt(t.duration):'--:--';
 $('pi').innerHTML=t&&t.paused?IC.play:IC.pause;
 $('play').className='cb'+(s.admin&&t?'':' dis');$('play').title=s.admin?'Pause / lecture':'Reserve aux administrateurs';
 var vp=$('vp'),vs=$('vs');vp.textContent=s.votes.previous;vp.style.display=s.votes.previous>0?'block':'none';
 vs.textContent=s.votes.skip;vs.style.display=s.votes.skip>0?'block':'none';
 $('admin').style.display=s.admin?'block':'none';
 $('api').innerHTML=t&&t.paused?IC.play:IC.pause;
 $('aprev').disabled=!s.history.length;$('anext').disabled=!t&&!s.queue.length;
 $('apause').disabled=!t;$('astop').disabled=!t&&!s.queue.length&&!s.history.length;
 if(Date.now()-globalDrag>800){$('gv').value=s.globalVolume;$('gval').textContent=s.globalVolume+'%'}
 $('vr').max=s.maxVolume;if(Date.now()-dragging>800)paintVol(s.volume);
 var bars=eq.children,sp=s.spectrum||[];for(var i=0;i<bars.length;i++){var v=(sp[i*2]||0)+(sp[i*2+1]||0);bars[i].style.height=(3+Math.min(1,v)*25)+'px'}
 eq.style.opacity=t&&!t.paused?1:.3;
 var qk=JSON.stringify([s.queue,s.admin]);if(qk!==lastQ){lastQ=qk;var h='';
  $('qc').textContent=s.queue.length+(s.queue.length>1?' titres':' titre');
  if(!s.queue.length)h='<div class="empty">Rien a suivre. Ajoute un son avec /music</div>';
  s.queue.forEach(function(q,i){var a=/^https?:/.test(q.thumbnail)?' style="background-image:url("'+esc(q.thumbnail)+'")">':'>&#9835;';
   var extra='';
   if(q.short_title&&q.short_title!=''){extra+=' <span style="font-size:10px;color:#b3b3b3;margin-left:4px">['+esc(q.short_title)+']</span>';}
   if(q.primary_artist&&q.primary_artist!=''){extra+=' <span style="font-size:10px;color:#8b93a1">· '+esc(q.primary_artist)+'</span>';}
   h+='<div class="row"><span class="n">'+(i+1)+'</span><div class="art"'+a+'</div><div class="meta"><div class="t">'+esc(q.title)+extra+'</div><div class="s">'+esc(q.requester)+'</div></div><span class="d">'+(q.duration>0?fmt(q.duration):'')+'</span>'+(s.admin?'<button class="ib danger" data-id="'+esc(q.id)+'" onclick="if(window.zm)zm.admin(\'admin_remove\',this.getAttribute(\'data-id\'))" title="Supprimer ce titre"><svg viewBox="0 0 24 24"><path d="M6 7h12l-1 14H7L6 7zm2-4h8v2H8zM4 5h16v2H4z"/></svg></button>':'')+'</div>'});
  $('q').innerHTML=h}
}
</script></body></html>
]==]

local function ZM_Push()
    if not ZM_Ready or not IsValid(ZM_HTML) then return end
    local json = util.TableToJSON(ZM_State()) or "{}"
    ZM_HTML:RunJavascript("if(window.U)U(" .. json .. ");")
end

local function ZM_SetInput(enabled)
    enabled = enabled == true
    if ZM_InputState == enabled then return end
    ZM_InputState = enabled

    if IsValid(ZM_Player) then
        ZM_Player:SetMouseInputEnabled(enabled)
        ZM_Player:SetKeyboardInputEnabled(false)
    end
    if IsValid(ZM_HTML) then
        ZM_HTML:SetMouseInputEnabled(enabled)
        ZM_HTML:SetKeyboardInputEnabled(false)
    end

    if enabled then
        gui.EnableScreenClicker(true)
        ZM_ClickerOwned = true
        if IsValid(ZM_Player) then ZM_Player:MoveToFront() end
    elseif ZM_ClickerOwned then
        gui.EnableScreenClicker(false)
        ZM_ClickerOwned = false
    end
    ZM_NextPush = 0
end

local function ZM_ToggleCursor()
    if not ZM_HUDZoneID or not IsValid(ZM_Player) then
        ZM_CursorEnabled = false
        ZM_SetInput(false)
        return
    end
    ZM_CursorEnabled = not ZM_CursorEnabled
    ZM_SetInput(ZM_CursorEnabled)
    ZM_Log("Cursor toggled: " .. tostring(ZM_CursorEnabled))
end

-- Creation du panneau joueur (UI root + DHTML)
local function ZM_CreatePlayer()
    ZM_Log("Creating player panel...")

    if IsValid(ZM_Player) then
        ZM_Player:Remove()
        ZM_Log("Removed existing player panel")
    end

    ZM_Expanded = false
    ZM_CursorEnabled = false
    ZM_Ready = false
    ZM_InputState = nil
    ZM_ClickerOwned = false

    -- Panneau racine (PAS ParentToHUD : un panneau HUD ne recoit jamais les clics)
    ZM_Player = vgui.Create("DPanel")
    if not IsValid(ZM_Player) then
        ZM_Log("ERROR: Failed to create DPanel")
        return false
    end

    ZM_Player:SetSize(MINI_W, MINI_H)
    ZM_Player:SetPos(ScrW() - MINI_W - 16, 16)
    ZM_Player:SetPaintBackground(false)
    ZM_Player.Paint = function() end
    ZM_Player:SetAlpha(0)
    ZM_Player:SetVisible(false)
    ZM_Player:SetZPos(32767) -- Au-dessus de tout

    ZM_HTML = vgui.Create("DHTML", ZM_Player)
    if not IsValid(ZM_HTML) then
        ZM_Log("ERROR: Failed to create DHTML")
        ZM_Player:Remove()
        return false
    end

    ZM_HTML:Dock(FILL)
    ZM_HTML:SetAllowLua(false)
    if isfunction(ZM_HTML.SetPaintBackgroundEnabled) then
        ZM_HTML:SetPaintBackgroundEnabled(false)
    end
    ZM_HTML:SetMouseInputEnabled(false)
    ZM_HTML:SetKeyboardInputEnabled(false)

    -- Callbacks JS -> Lua
    ZM_HTML:AddFunction("zm", "toggle", function()
        if not ZM_HUDZoneID then return end
        ZM_Expanded = not ZM_Expanded
        ZM_NextPush = 0
        ZM_Log("Expanded toggled: " .. tostring(ZM_Expanded))
    end)

    ZM_HTML:AddFunction("zm", "action", function(action)
        action = tostring(action or "")
        if action == "skip" or action == "previous" or action == "pause" or action == "resume" then
            ZM_Send(action)
        end
    end)

    ZM_HTML:AddFunction("zm", "admin", function(action, value)
        if not cfg.IsAdmin(LocalPlayer()) then return end
        if action == "admin_stop" then
            local id = ZM_HUDZoneID
            if not id then return end
            Derma_Query("Arreter la musique et vider la file ainsi que l'historique ?",
                "Zone Music", "Arreter", function()
                    if ZM_HUDZoneID == id then ZM_Send("admin_stop") end
                end, "Annuler")
            return
        end
        local allowed = {admin_skip=true, admin_previous=true, admin_pause=true, admin_resume=true, admin_stop=true, admin_volume=true, admin_remove=true}
        if allowed[tostring(action)] then ZM_Send(tostring(action), value) end
    end)

    ZM_HTML:AddFunction("zm", "volume", function(value)
        value = math.Clamp((tonumber(value) or 100) / 100, 0, cfg.MaxVolume or 20)
        RunConsoleCommand("zonemusic_volume", tostring(value))
    end)

    ZM_HTML:AddFunction("zm", "mute", function()
        if VOLUME_CVAR:GetFloat() > 0 then
            ZM_MutedVolume = VOLUME_CVAR:GetFloat()
            RunConsoleCommand("zonemusic_volume", "0")
        else
            RunConsoleCommand("zonemusic_volume", tostring(ZM_MutedVolume or cfg.DefaultVolume or 1))
        end
        ZM_NextPush = 0
    end)

    ZM_HTML.OnDocumentReady = function()
        ZM_Log("Document ready!")
        ZM_Ready = true
        ZM_NextPush = 0
        ZM_Push()
    end

    -- FORCER READY IMMEDIATEMENT (ne pas attendre OnDocumentReady qui bugge)
    ZM_Ready = true
    ZM_NextPush = 0

    -- Log erreurs JS console
    ZM_HTML.ConsoleMessage = function(self, msg, file, line)
        ZM_Log("JS Console: " .. tostring(msg) .. " (" .. tostring(file) .. ":" .. tostring(line) .. ")")
    end

    -- Charger le HTML
    ZM_HTML:SetHTML(ZM_PAGE)
    ZM_Log("HTML set, ZM_Ready forced true")

    -- Push IMMEDIAT + timer agressif
    ZM_Push()

    -- Push agressif : toutes les 0.5s pendant 5s pour forcer l'affichage
    local pushCount = 0
    timer.Create("ZM_ForcePush", 0.5, 10, function()
        if not IsValid(ZM_HTML) then return end
        pushCount = pushCount + 1
        ZM_Log("ForcePush #" .. pushCount)
        ZM_Push()
    end)

    ZM_SetInput(false)
    return true
end

-- Think global : detection zone, animation, F3, push etat
hook.Remove("Think", "ZoneMusic_PlayerThink")
hook.Add("Think", "ZoneMusic_PlayerThink", function()
    -- Attendre que le panneau existe
    if not IsValid(ZM_Player) then return end

    local ply = LocalPlayer()
    if not IsValid(ply) then return end

    -- Detection zone actuelle (avec marge de sortie pour eviter clignotement)
    local pos = ply:GetPos()
    local found = nil

    if ZM_HUDZoneID and ZoneMusic.Zones[ZM_HUDZoneID] then
        local z = ZoneMusic.Zones[ZM_HUDZoneID]
        -- Marge de 24 unites pour hysteresis
        if pos:WithinAABox(z.min - Vector(24, 24, 24), z.max + Vector(24, 24, 24)) and ply:Alive() then
            found = ZM_HUDZoneID
        end
    end

    if not found and ply:Alive() then
        for id, zone in pairs(ZoneMusic.Zones or {}) do
            if ZoneMusic.IsInZone(pos, zone) then
                found = tostring(id)
                break
            end
        end
    end

    if found ~= ZM_HUDZoneID then
        ZM_Log("Zone changed: " .. tostring(ZM_HUDZoneID) .. " -> " .. tostring(found))
        ZM_HUDZoneID = found
        ZM_NextPush = 0
    end

    local visible = ZM_HUDZoneID ~= nil

    -- Sortie de zone : fermer curseur et lecteur
    if not visible and (ZM_CursorEnabled or ZM_Expanded) then
        ZM_CursorEnabled = false
        ZM_Expanded = false
        ZM_SetInput(false)
    end

    -- F3 (front montant) - ignorer si chat/console/menu ouvert
    local f3 = input.IsKeyDown(KEY_F3)
    if f3 and not ZM_F3WasDown and visible and not gui.IsGameUIVisible() and not vgui.GetKeyboardFocus() then
        ZM_ToggleCursor()
    end
    ZM_F3WasDown = f3

    -- Resync si un autre menu a coupe le curseur
    if ZM_CursorEnabled and not vgui.CursorVisible() then
        ZM_CursorEnabled = false
        ZM_ClickerOwned = false
        ZM_InputState = nil
        ZM_SetInput(false)
    end

    -- Animation alpha (fade in/out)
    ZM_Alpha = Lerp(math.Clamp(FrameTime() * 8, 0, 1), ZM_Alpha, visible and 255 or 0)
    if visible and ZM_Alpha > 253 then ZM_Alpha = 255 end
    if not visible and ZM_Alpha < 2 then ZM_Alpha = 0 end

    ZM_Player:SetAlpha(ZM_Alpha)
    ZM_Player:SetVisible(ZM_Alpha > 0)

    -- Animation taille (mini/full)
    local targetW = math.min(ZM_Expanded and FULL_W or MINI_W, ScrW() - 20)
    local targetH = math.min(ZM_Expanded and FULL_H or MINI_H, ScrH() - 40)
    local w = Lerp(math.Clamp(FrameTime() * 12, 0, 1), ZM_Player:GetWide(), targetW)
    local h = Lerp(math.Clamp(FrameTime() * 12, 0, 1), ZM_Player:GetTall(), targetH)
    if math.abs(w - targetW) < 1 then w = targetW end
    if math.abs(h - targetH) < 1 then h = targetH end
    ZM_Player:SetSize(w, math.floor(h))
    ZM_Player:SetPos(ScrW() - w - 16, 16)

    -- Push etat vers JS (throttle 100ms)
    if visible and RealTime() >= ZM_NextPush then
        ZM_NextPush = RealTime() + 0.1
        ZM_Push()
    end
end)

-- Commandes console alternatives
concommand.Add("zonemusic_cursor", function() ZM_ToggleCursor() end)

concommand.Add("zonemusic_version", function()
    chat.AddText(Color(120, 200, 255), "[ZoneMusic] ", color_white, "Version client : " .. (ZoneMusic.Version or "inconnue"))
end)

concommand.Add("zonemusic_debug", function()
    ZM_Log("=== DEBUG ===")
    ZM_Log("ZM_Player valid: " .. tostring(IsValid(ZM_Player)))
    ZM_Log("ZM_HTML valid: " .. tostring(IsValid(ZM_HTML)))
    ZM_Log("ZM_Ready: " .. tostring(ZM_Ready))
    ZM_Log("ZM_HUDZoneID: " .. tostring(ZM_HUDZoneID))
    ZM_Log("ZM_Alpha: " .. tostring(ZM_Alpha))
    ZM_Log("ZM_Expanded: " .. tostring(ZM_Expanded))
    ZM_Log("ZM_CursorEnabled: " .. tostring(ZM_CursorEnabled))
    ZM_Log("ZoneMusic.Zones count: " .. table.Count(ZoneMusic.Zones or {}))
    ZM_Log("ZoneMusic.Playing count: " .. table.Count(ZoneMusic.Playing or {}))
    for id, track in pairs(ZoneMusic.Playing or {}) do
        ZM_Log("  Playing[" .. id .. "]: title=" .. tostring(track.title) .. " thumbnail=" .. tostring(track.thumbnail))
    end
    ZM_Log("active.id: " .. tostring(active.id))
    if IsValid(LocalPlayer()) then
        ZM_Log("LocalPlayer pos: " .. tostring(LocalPlayer():GetPos()))
        ZM_Log("LocalPlayer alive: " .. tostring(LocalPlayer():Alive()))
    end
end)

concommand.Add("zonemusic_resync", function()
    ZM_Log("Manual resync requested")
    net.Start("ZoneMusic_RequestSync")
    net.SendToServer()
end)

-- Initialisation differee : creer le panneau des que LocalPlayer est valide
local initAttempts = 0
timer.Remove("ZoneMusic_CreatePlayer")
timer.Create("ZoneMusic_CreatePlayer", 0.5, 0, function()
    initAttempts = initAttempts + 1
    if not IsValid(LocalPlayer()) then
        if initAttempts % 10 == 0 then ZM_Log("Waiting for LocalPlayer... (attempt " .. initAttempts .. ")") end
        return
    end

    if IsValid(ZM_Player) then
        ZM_Log("Player panel already exists, stopping timer")
        timer.Remove("ZoneMusic_CreatePlayer")
        return
    end

    ZM_Log("Initializing player panel (attempt " .. initAttempts .. ")")
    local ok, err = pcall(ZM_CreatePlayer)
    if ok and IsValid(ZM_Player) then
        timer.Remove("ZoneMusic_CreatePlayer")
        ZM_Log("Player panel initialized successfully!")
    elseif not ok then
        ZM_Log("ERROR creating player: " .. tostring(err))
    end
end)

hook.Remove("ShutDown", "ZoneMusic_PlayerCleanup")
hook.Add("ShutDown", "ZoneMusic_PlayerCleanup", function()
    if ZM_ClickerOwned then gui.EnableScreenClicker(false) end
    if IsValid(ZM_Player) then ZM_Player:Remove() end
end)

ZM_Log("Client module loaded (v7.0.0)")

print("[ZoneMusic] Interface style Spotify chargee (rewrite v7.0.0).")
