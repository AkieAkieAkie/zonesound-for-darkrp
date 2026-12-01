--[[
    ZoneMusic SERVER — v7.0.0 (rewrite from scratch)
    =================================================
    Gestion des zones musicales, file d'attente, votes,
    historique et administration pour Garry's Mod (DarkRP).
    Pont avec le resolver Python via POST JSON (/resolve).
    Aucun secret n'est affiché dans le chat ni transmis au client.
]]

util.AddNetworkString("ZoneMusic_Zones")
util.AddNetworkString("ZoneMusic_Play")
util.AddNetworkString("ZoneMusic_Stop")
util.AddNetworkString("ZoneMusic_Volume")
util.AddNetworkString("ZoneMusic_BoundsPreview")
util.AddNetworkString("ZoneMusic_TrackEnded")
util.AddNetworkString("ZoneMusic_Queue")
util.AddNetworkString("ZoneMusic_Action")
util.AddNetworkString("ZoneMusic_RequestSync")

-- ---------------------------------------------------------------------------
-- Configuration et état partagé
-- ---------------------------------------------------------------------------

local cfg = ZoneMusic.Config

ZoneMusic.Zones       = ZoneMusic.Zones or {}       -- id -> {name, min, max}
ZoneMusic.Playing     = ZoneMusic.Playing or {}     -- id -> track en cours
ZoneMusic.Queues      = ZoneMusic.Queues or {}      -- id -> {track, ...}
ZoneMusic.History     = ZoneMusic.History or {}     -- id -> {track, ...}
ZoneMusic.Votes       = ZoneMusic.Votes or {}       -- id -> {skip={steamid=true}, previous={...}}
ZoneMusic.ZoneVolumes = ZoneMusic.ZoneVolumes or {} -- id -> volume (0-2000)

local trackSerial = 0
local MAX_QUEUE, MAX_HISTORY = 20, 10

-- ---------------------------------------------------------------------------
-- Utilitaires
-- ---------------------------------------------------------------------------

local function notify(ply, msg)
    if IsValid(ply) then
        ply:ChatPrint("[ZoneMusic] " .. tostring(msg))
    end
end

-- Lit la clé partagée avec le resolver (data/zonemusic/resolver_key.txt).
-- Cette valeur ne doit jamais être affichée ni envoyée au client.
local function resolverKey()
    return string.Trim(file.Read("zonemusic/resolver_key.txt", "DATA") or "")
end

-- Fichier de persistance des zones (une par map).
local function dataFile()
    file.CreateDir("zonemusic")
    return "zonemusic/" .. game.GetMap() .. ".json"
end

-- Retourne l'id et la zone contenant la position donnée.
local function zoneAt(pos)
    for id, zone in pairs(ZoneMusic.Zones) do
        if ZoneMusic.IsInZone(pos, zone) then
            return tostring(id), zone
        end
    end
end

-- Retourne les joueurs vivants situés dans une zone.
local function playersInZone(id)
    local result = {}
    local zone = ZoneMusic.Zones[id]
    if not zone then return result end
    for _, ply in ipairs(player.GetAll()) do
        if IsValid(ply) and ply:Alive() and ZoneMusic.IsInZone(ply:GetPos(), zone) then
            result[#result + 1] = ply
        end
    end
    return result
end

-- Construit une table de track cohérente pour l'envoi au client.
local function buildTrackPayload(track)
    return {
        url              = track.url or "",
        outdoor_url      = track.outdoor_url or track.url or "",
        title            = track.title or "Musique",
        short_title      = track.short_title or "",
        primary_artist   = track.primary_artist or "",
        featured_artists = track.featured_artists or {},
        artists          = track.artists or {},
        thumbnail        = track.thumbnail or "",
        duration         = math.max(0, tonumber(track.duration) or 0),
        requester        = track.requester or "Inconnu",
        requester_steamid= track.requester_steamid or "",
        start            = track.start or CurTime(),
        paused           = track.paused == true,
        pausedAt         = track.pausedAt or 0,
    }
end

-- ---------------------------------------------------------------------------
-- Diffusion de l'état aux clients
-- ---------------------------------------------------------------------------

local function sendQueue(id, target)
    local current = ZoneMusic.Playing[id]
    local payload = {
        current    = current and buildTrackPayload(current) or nil,
        queue      = {},
        history    = {},
        votes      = ZoneMusic.Votes[id] or {skip = {}, previous = {}},
        paused     = current and current.paused == true or false,
        globalVolume = ZoneMusic.ZoneVolumes[id] or 100,
    }

    local queue = ZoneMusic.Queues[id] or {}
    for i = 1, math.min(#queue, MAX_QUEUE) do
        local t = queue[i]
        payload.queue[#payload.queue + 1] = {
            id              = t.queueID or "",
            title           = t.title or "Musique",
            short_title     = t.short_title or "",
            primary_artist  = t.primary_artist or "",
            featured_artists= t.featured_artists or {},
            thumbnail       = t.thumbnail or "",
            duration        = math.max(0, tonumber(t.duration) or 0),
            requester       = t.requester or "Inconnu",
        }
    end

    local history = ZoneMusic.History[id] or {}
    local startIdx = math.max(1, #history - 4)
    for i = startIdx, #history do
        local t = history[i]
        if t then
            payload.history[#payload.history + 1] = {
                title    = t.title or "",
                requester = t.requester or "Inconnu",
            }
        end
    end

    net.Start("ZoneMusic_Queue")
    net.WriteString(tostring(id))
    net.WriteTable(payload)
    if IsValid(target) then net.Send(target) else net.Broadcast() end
end

local function sendPlay(id, target)
    local t = ZoneMusic.Playing[id]
    if not t then return end
    net.Start("ZoneMusic_Play")
    net.WriteString(tostring(id))
    net.WriteString(t.url or "")
    net.WriteString(t.outdoor_url or t.url or "")
    net.WriteString(t.title or "Musique")
    net.WriteFloat(t.start or CurTime())
    net.WriteFloat(tonumber(t.duration) or 0)
    net.WriteString(t.thumbnail or "")
    net.WriteString(t.requester or "Inconnu")
    net.WriteBool(t.paused == true)
    net.WriteFloat(t.pausedAt or 0)
    if IsValid(target) then net.Send(target) else net.Broadcast() end
end

local function sendStop(id)
    net.Start("ZoneMusic_Stop")
    net.WriteString(tostring(id))
    net.Broadcast()
end

-- ---------------------------------------------------------------------------
-- Gestion de lecture
-- ---------------------------------------------------------------------------

local function resetVotes(id)
    ZoneMusic.Votes[id] = {skip = {}, previous = {}}
end

local function stopZone(id)
    local hadTracks = ZoneMusic.Playing[id] ~= nil
        or #(ZoneMusic.Queues[id] or {}) > 0
        or #(ZoneMusic.History[id] or {}) > 0
    ZoneMusic.Playing[id] = nil
    ZoneMusic.Queues[id] = {}
    ZoneMusic.History[id] = {}
    resetVotes(id)
    sendStop(id)
    sendQueue(id)
    return hadTracks
end

local function pushHistory(id, track)
    ZoneMusic.History[id] = ZoneMusic.History[id] or {}
    local h = ZoneMusic.History[id]
    h[#h + 1] = track
    while #h > MAX_HISTORY do
        table.remove(h, 1)
    end
end

-- Lance le morceau suivant (ou précédent) dans la file d'une zone.
local function startNext(id, previous)
    local queue = ZoneMusic.Queues[id] or {}
    local old = ZoneMusic.Playing[id]
    local nextTrack

    if previous then
        local history = ZoneMusic.History[id] or {}
        if #history < 1 then return false end
        if old then table.insert(queue, 1, old) end
        nextTrack = table.remove(history)
    else
        if old then pushHistory(id, old) end
        nextTrack = table.remove(queue, 1)
    end

    if not nextTrack then
        if old then
            ZoneMusic.Playing[id] = nil
            sendStop(id)
        end
        resetVotes(id)
        sendQueue(id)
        return false
    end

    trackSerial = trackSerial + 1
    nextTrack.queueID = tostring(SysTime()) .. ":" .. tostring(trackSerial)
    nextTrack.start = CurTime()
    nextTrack.paused = false
    nextTrack.pausedAt = nil
    ZoneMusic.Playing[id] = nextTrack
    resetVotes(id)
    sendPlay(id)
    sendQueue(id)
    return true
end

-- Ajoute un morceau à la zone (ou lance la lecture si rien ne joue).
local function addTrack(ply, id, data)
    if not ZoneMusic.Zones[id] then return end
    if not data then return end

    trackSerial = trackSerial + 1
    data.queueID = tostring(SysTime()) .. ":" .. tostring(trackSerial)
    data.requester = IsValid(ply) and ply:Nick() or "Console"
    data.requester_steamid = IsValid(ply) and ply:SteamID64() or "console"
    data.title = string.sub(tostring(data.title or "Musique"), 1, 160)
    data.short_title = string.sub(tostring(data.short_title or ""), 1, 120)
    data.primary_artist = string.sub(tostring(data.primary_artist or ""), 1, 120)
    data.thumbnail = string.sub(tostring(data.thumbnail or ""), 1, 1000)
    data.duration = math.max(0, tonumber(data.duration) or 0)
    data.outdoor_url = data.outdoor_url or data.url

    if not ZoneMusic.Playing[id] then
        data.start = CurTime()
        ZoneMusic.Playing[id] = data
        resetVotes(id)
        sendPlay(id)
        sendQueue(id)
        if IsValid(ply) then
            local suffix = data.short_title ~= "" and (" [" .. data.short_title .. "]") or ""
            notify(ply, "Lecture : " .. data.title .. suffix)
        end
        return
    end

    ZoneMusic.Queues[id] = ZoneMusic.Queues[id] or {}
    if #ZoneMusic.Queues[id] >= MAX_QUEUE then
        if IsValid(ply) then
            notify(ply, "La file d'attente est pleine (20 titres maximum).")
        end
        return
    end
    table.insert(ZoneMusic.Queues[id], data)
    sendQueue(id)
    if IsValid(ply) then
        notify(ply, "Ajouté à la file d'attente : " .. data.title .. " (position " .. #ZoneMusic.Queues[id] .. ").")
    end
end

-- ---------------------------------------------------------------------------
-- Votes (skip / previous)
-- ---------------------------------------------------------------------------

local function voteAction(ply, id, action)
    if not IsValid(ply) or not ZoneMusic.Zones[id] then return end
    if zoneAt(ply:GetPos()) ~= id then
        return notify(ply, "Tu dois être dans la zone concernée.")
    end
    if not ZoneMusic.Playing[id] then
        return notify(ply, "Aucune musique en cours.")
    end
    if action ~= "skip" and action ~= "previous" then return end

    local history = ZoneMusic.History[id] or {}
    if action == "previous" and #history == 0 then
        return notify(ply, "Aucun morceau précédent dans l'historique.")
    end

    ZoneMusic.Votes[id] = ZoneMusic.Votes[id] or {skip = {}, previous = {}}
    local votes = ZoneMusic.Votes[id][action]
    local sid = ply:SteamID64()
    if votes[sid] then return notify(ply, "Tu as déjà voté.") end
    votes[sid] = true

    local voters = playersInZone(id)
    local total, count = #voters, 0
    for _, voter in ipairs(voters) do
        if votes[voter:SteamID64()] then count = count + 1 end
    end
    local needed = math.max(1, math.floor(total / 2) + 1)
    sendQueue(id)

    if count >= needed then
        notify(ply, "Vote accepté !")
        startNext(id, action == "previous")
    else
        for _, voter in ipairs(voters) do
            notify(voter, "Vote " .. action .. " : " .. count .. "/" .. needed)
        end
    end
end

-- ---------------------------------------------------------------------------
-- Prévisualisation des bounds (édition de zone)
-- ---------------------------------------------------------------------------

local function sendBoundsPreview(ply)
    if not IsValid(ply) then return end
    net.Start("ZoneMusic_BoundsPreview")
    if not ply.ZM_Pos1 then
        net.WriteBool(false)
    else
        net.WriteBool(true)
        net.WriteVector(ply.ZM_Pos1)
        net.WriteBool(ply.ZM_Pos2 ~= nil)
        if ply.ZM_Pos2 then net.WriteVector(ply.ZM_Pos2) end
    end
    net.Send(ply)
end

-- ---------------------------------------------------------------------------
-- Persistance des zones
-- ---------------------------------------------------------------------------

function ZoneMusic.Save()
    file.CreateDir("zonemusic")
    file.Write(dataFile(), util.TableToJSON(ZoneMusic.Zones, true) or "{}")
end

function ZoneMusic.Load()
    local raw = file.Read(dataFile(), "DATA")
    if not raw then ZoneMusic.Zones = {} return end
    local saved = util.JSONToTable(raw)
    if not istable(saved) then ZoneMusic.Zones = {} return end
    local loaded = {}
    for id, zone in pairs(saved) do
        if istable(zone) and zone.min and zone.max and isstring(zone.name) then
            local function toVector(v)
                if isvector(v) then return v end
                if not istable(v) then return nil end
                local x = tonumber(v.x or v[1])
                local y = tonumber(v.y or v[2])
                local z = tonumber(v.z or v[3])
                if not x or not y or not z then return nil end
                return Vector(x, y, z)
            end
            local mn, mx = toVector(zone.min), toVector(zone.max)
            if mn and mx then
                OrderVectors(mn, mx)
                loaded[tostring(id)] = {
                    name = string.sub(zone.name, 1, 64),
                    min = mn,
                    max = mx,
                }
            end
        end
    end
    ZoneMusic.Zones = loaded
    print("[ZoneMusic] " .. table.Count(loaded) .. " zone(s) chargée(s).")
end

function ZoneMusic.SendZones(target)
    net.Start("ZoneMusic_Zones")
    net.WriteTable(ZoneMusic.Zones)
    if IsValid(target) then net.Send(target) else net.Broadcast() end
end

-- ---------------------------------------------------------------------------
-- Commandes chat
-- ---------------------------------------------------------------------------

local Commands = {}

Commands["/musicpos1"] = function(ply)
    if not cfg.IsAdmin(ply) then return notify(ply, "Réservé aux administrateurs.") end
    ply.ZM_Pos1, ply.ZM_Pos2 = ply:GetPos(), nil
    sendBoundsPreview(ply)
    notify(ply, "Position 1 définie.")
end

Commands["/musicpos2"] = function(ply)
    if not cfg.IsAdmin(ply) then return notify(ply, "Réservé aux administrateurs.") end
    ply.ZM_Pos2 = ply:GetPos()
    sendBoundsPreview(ply)
    notify(ply, "Position 2 définie.")
end

Commands["/musiccreate"] = function(ply, args)
    if not cfg.IsAdmin(ply) then return notify(ply, "Réservé aux administrateurs.") end
    if not ply.ZM_Pos1 or not ply.ZM_Pos2 then
        return notify(ply, "Utilise /musicpos1 puis /musicpos2.")
    end
    local mn, mx = Vector(ply.ZM_Pos1), Vector(ply.ZM_Pos2)
    OrderVectors(mn, mx)
    if mx.z - mn.z < (cfg.MinHeight or 200) then mx.z = mn.z + (cfg.MinHeight or 200) end
    local name = string.sub(string.Trim(args or ""), 1, 64)
    if name == "" then name = "Zone " .. (table.Count(ZoneMusic.Zones) + 1) end
    local id = tostring(os.time()) .. tostring(math.random(100, 999))
    ZoneMusic.Zones[id] = {name = name, min = mn, max = mx}
    ply.ZM_Pos1, ply.ZM_Pos2 = nil, nil
    sendBoundsPreview(ply)
    ZoneMusic.Save()
    ZoneMusic.SendZones()
    notify(ply, 'Zone "' .. name .. '" créée.')
end

Commands["/musicdelete"] = function(ply)
    if not cfg.IsAdmin(ply) then return notify(ply, "Réservé aux administrateurs.") end
    local id, zone = zoneAt(ply:GetPos())
    if not id then return notify(ply, "Tu n'es dans aucune zone.") end
    stopZone(id)
    ZoneMusic.Zones[id] = nil
    ZoneMusic.Save()
    ZoneMusic.SendZones()
    notify(ply, 'Zone "' .. (zone and zone.name or "inconnue") .. '" supprimée.')
end

Commands["/musiczones"] = function(ply)
    if not cfg.IsAdmin(ply) then return notify(ply, "Réservé aux administrateurs.") end
    local n = 0
    for _, z in pairs(ZoneMusic.Zones) do
        n = n + 1
        notify(ply, "- " .. z.name)
    end
    if n == 0 then notify(ply, "Aucune zone sur cette map.") end
end

Commands["/musicstop"] = function(ply)
    local id = zoneAt(ply:GetPos())
    if not id then return notify(ply, "Tu dois être dans une zone musicale.") end
    if not stopZone(id) then return notify(ply, "Aucune musique en cours.") end
    notify(ply, "Musique et file arrêtées.")
end

Commands["/musicvolume"] = function(ply, args)
    local value = tonumber(args)
    if not value then return notify(ply, "Usage : /musicvolume 0-2000") end
    value = math.Clamp(math.floor(value + 0.5), 0, 2000)
    net.Start("ZoneMusic_Volume")
    net.WriteUInt(value, 11)
    net.Send(ply)
    notify(ply, "Volume réglé à " .. value .. "%.")
end

Commands["/musicversion"] = function(ply)
    notify(ply, "ZoneMusic version " .. (ZoneMusic.Version or "inconnue"))
end

local function setPaused(ply, paused)
    if not IsValid(ply) or not cfg.IsAdmin(ply) then
        return notify(ply, "Cette commande est réservée aux administrateurs.")
    end
    local id = zoneAt(ply:GetPos())
    if not ply:Alive() then return notify(ply, "Tu dois être vivant dans la zone concernée.") end
    if not id or not ZoneMusic.Playing[id] then
        return notify(ply, "Aucune musique dans ta zone.")
    end
    local t = ZoneMusic.Playing[id]
    if t.paused == paused then
        return notify(ply, paused and "Déjà en pause." or "La musique joue déjà.")
    end
    if paused then
        t.paused = true
        t.pausedAt = CurTime()
    else
        local elapsed = CurTime() - (t.pausedAt or CurTime())
        t.start = (t.start or CurTime()) + elapsed
        t.paused = false
        t.pausedAt = nil
    end
    sendPlay(id)
    sendQueue(id)
    notify(ply, paused and "Musique mise en pause." or "Lecture reprise.")
end

Commands["/musicpause"] = function(ply) setPaused(ply, true) end
Commands["/musicresume"] = function(ply) setPaused(ply, false) end

-- Recherche / résolution via le resolver Python (POST JSON).
Commands["/music"] = function(ply, args)
    local id, zone = zoneAt(ply:GetPos())
    if not id then return notify(ply, "Tu dois être dans une zone musicale.") end
    if args == "" then return notify(ply, "Usage : /music <lien ou titre>") end
    if (ply.ZM_Next or 0) > CurTime() and not cfg.IsAdmin(ply) then
        return notify(ply, "Attends avant de proposer une autre musique.")
    end
    ply.ZM_Next = CurTime() + (cfg.PlayCooldown or 10)

    local key = resolverKey()
    if key == "" then
        return notify(ply, "Clé du résolveur absente (data/zonemusic/resolver_key.txt).")
    end
    local base = string.Trim(cfg.ResolverURL or "")
    if base == "" then return notify(ply, "Résolveur non configuré.") end

    -- Si c'est une URL directe (non YouTube/Spotify/etc.), on l'envoie telle quelle.
    if ZoneMusic.IsDirectURL(args) then
        addTrack(ply, id, {
            url = args,
            outdoor_url = args,
            title = args,
            duration = 0,
            thumbnail = "",
        })
        return
    end

    notify(ply, "Recherche et préparation audio en cours...")

    local body = util.TableToJSON({
        query = args,
        zone_id = id,
        requester_name = ply:Nick(),
        requester_steamid = ply:SteamID64(),
        priority = 0,
    })

    http.Post(base .. "/resolve", body, function(responseBody, size, headers, code)
        if not IsValid(ply) then return end
        local currentID = zoneAt(ply:GetPos())
        if currentID ~= id then
            return notify(ply, "Recherche annulée : tu as quitté la zone.")
        end
        if code ~= 200 or not responseBody or responseBody == "" then
            return notify(ply, "Recherche impossible (HTTP " .. tostring(code) .. ").")
        end
        local data = util.JSONToTable(responseBody or "")
        if not istable(data) then
            return notify(ply, "Réponse du résolveur invalide.")
        end
        if data.error then
            return notify(ply, "Erreur résolveur : " .. tostring(data.error))
        end
        if not isstring(data.url) or data.url == "" then
            return notify(ply, "Réponse du résolveur invalide (pas d'URL audio).")
        end

        addTrack(ply, id, {
            url = data.url,
            outdoor_url = data.outdoor_url or data.url,
            title = data.title or args,
            short_title = data.short_title or "",
            primary_artist = data.primary_artist or "",
            featured_artists = data.featured_artists or {},
            artists = data.artists or {},
            thumbnail = data.thumbnail_url or data.thumbnail or "",
            duration = tonumber(data.duration) or 0,
        })
    end, function(err)
        if IsValid(ply) then
            notify(ply, "Résolveur injoignable : " .. tostring(err))
        end
    end, {
        ["X-Zone-Music-Key"] = key,
        ["Content-Type"] = "application/json",
    })
end

-- ---------------------------------------------------------------------------
-- Hooks et réseau
-- ---------------------------------------------------------------------------

hook.Remove("PlayerSay", "ZoneMusic_Commands")
hook.Add("PlayerSay", "ZoneMusic_Commands", function(ply, message)
    local command, args = string.match(string.Trim(message), "^(%S+)%s*(.*)$")
    local fn = command and Commands[string.lower(command)]
    if fn then
        fn(ply, string.Trim(args or ""))
        return ""
    end
end)

net.Receive("ZoneMusic_Action", function(_, ply)
    local action = net.ReadString()
    local id = net.ReadString()
    if not isstring(id) or #id > 64 then return end
    if not IsValid(ply) then return end
    if (ply.ZM_ActionNext or 0) > CurTime() then return end
    ply.ZM_ActionNext = CurTime() + 0.15

    if string.sub(action, 1, 6) == "admin_" then
        if not cfg.IsAdmin(ply) then return notify(ply, "Réservé aux administrateurs.") end
        if not ply:Alive() or zoneAt(ply:GetPos()) ~= id then
            return notify(ply, "Tu dois être dans la zone concernée.")
        end
        if action == "admin_skip" then
            startNext(id, false)
        elseif action == "admin_previous" then
            if not startNext(id, true) then
                notify(ply, "Aucun morceau précédent.")
            end
        elseif action == "admin_pause" then
            setPaused(ply, true)
        elseif action == "admin_resume" then
            setPaused(ply, false)
        elseif action == "admin_stop" then
            stopZone(id)
        elseif action == "admin_volume" then
            local value = net.ReadUInt(11)
            ZoneMusic.ZoneVolumes[id] = math.Clamp(value, 0, 2000)
            sendQueue(id)
        elseif action == "admin_remove" then
            local queueID = net.ReadString()
            if #queueID > 80 then return end
            for i, track in ipairs(ZoneMusic.Queues[id] or {}) do
                if track.queueID == queueID then
                    table.remove(ZoneMusic.Queues[id], i)
                    sendQueue(id)
                    return
                end
            end
            notify(ply, "Ce titre n'est plus dans la file d'attente.")
        end
        return
    end

    if action == "skip" or action == "previous" then
        voteAction(ply, id, action)
    elseif action == "pause" then
        if zoneAt(ply:GetPos()) ~= id then return end
        setPaused(ply, true)
    elseif action == "resume" then
        if zoneAt(ply:GetPos()) ~= id then return end
        setPaused(ply, false)
    end
end)

net.Receive("ZoneMusic_TrackEnded", function(_, ply)
    local id = net.ReadString()
    local zone = ZoneMusic.Zones[id]
    local track = ZoneMusic.Playing[id]
    if not IsValid(ply) or not zone or not track then return end
    if (tonumber(track.duration) or 0) > 0 then return end
    if track.paused then return end
    if (track.endReportAt or 0) > CurTime() then return end
    local pos = ply:GetPos()
    local closest = Vector(
        math.Clamp(pos.x, zone.min.x, zone.max.x),
        math.Clamp(pos.y, zone.min.y, zone.max.y),
        math.Clamp(pos.z, zone.min.z, zone.max.z)
    )
    if pos:DistToSqr(closest) > (cfg.SoundMaxDistance + 300)^2 then return end
    track.endReportAt = CurTime() + 8
    startNext(id, false)
end)

hook.Remove("PlayerInitialSpawn", "ZoneMusic_Sync")
hook.Remove("PlayerInitialSpawn", "ZoneMusic_InitialSync")
hook.Add("PlayerInitialSpawn", "ZoneMusic_Sync", function(ply)
    timer.Simple(4, function()
        if not IsValid(ply) then return end
        ZoneMusic.SendZones(ply)
        for id in pairs(ZoneMusic.Zones) do
            if ZoneMusic.Playing[id] then sendPlay(id, ply) end
            sendQueue(id, ply)
        end
    end)
end)

-- Vérification automatique de fin de morceau (quand durée inconnue).
timer.Remove("ZoneMusic_AutoStop")
timer.Create("ZoneMusic_AutoStop", 1, 0, function()
    for id, t in pairs(ZoneMusic.Playing) do
        if not t.paused then
            local duration = tonumber(t.duration) or 0
            if duration > 0 and CurTime() - (t.start or CurTime()) >= duration then
                startNext(id, false)
            end
        end
    end
end)

-- Chargement initial des zones.
timer.Simple(0, function()
    ZoneMusic.Load()
    ZoneMusic.SendZones()
end)

-- Resync à la demande du client.
net.Receive("ZoneMusic_RequestSync", function(_, ply)
    if not IsValid(ply) then return end
    ZoneMusic.SendZones(ply)
    for id in pairs(ZoneMusic.Zones) do
        if ZoneMusic.Playing[id] then sendPlay(id, ply) end
        sendQueue(id, ply)
    end
end)

print("[ZoneMusic] Serveur v7.0.0 chargé : zones, queue, votes, historique et administration.")
