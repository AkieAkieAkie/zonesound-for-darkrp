--[[
    ZoneMusic - Configuration partagee client/serveur (v7.0.0)
    ============================================================
    Aucun secret ne doit etre place dans ce fichier : il est
    transmett aux clients (AddCSLuaFile cote serveur).
]]

ZoneMusic = ZoneMusic or {}

ZoneMusic.Version = "7.0.0"

-- ---------------------------------------------------------------------------
-- Configuration partagee
-- ---------------------------------------------------------------------------

ZoneMusic.Config = {

    -- Verification des droits administrateur.
    IsAdmin = function(ply)
        return IsValid(ply) and (ply:IsAdmin() or ply:IsSuperAdmin())
    end,

    -- Hauteur minimale d'une zone (en unites GMod).
    MinHeight = 200,

    -- Intervalle de verification de la position client (secondes).
    CheckInterval = 0.10,

    -- Delai entre deux propositions de morceau par un joueur non-admin (secondes).
    PlayCooldown = 10,

    -- Volume par defait (multiplicateur, 1.0 = 100 %).
    DefaultVolume = 3.0,

    -- Volume maximal autorise (multiplicateur, 20.0 = 2000 %).
    MaxVolume = 20.0,

    -- Audio spatial : la source est placee au centre de la zone.
    Sound3D = true,

    -- Distance maximale d'audibilite d'une zone (en unites GMod).
    SoundMaxDistance = 2400,

    -- Distance de transition interieur/exterieur (porte de la salle).
    DoorTransitionDistance = 350,

    -- Marge de sortie de zone pour eviter le clignotement (en unites GMod).
    ExitMargin = 150,

    -- Vitesse de fondu du volume (transition).
    TransitionSpeed = 4.0,

    -- Multiplicateur du volume exterieur quand un mur occlude la ligne de vue.
    OccludedOutdoorMultiplier = 0.28,

    -- Intervalle de resynchronisation du temps de lecture (secondes).
    ResyncInterval = 3,

    -- Seuil de resynchronisation (secondes) au-delà duquel on recale le temps.
    ResyncThreshold = 0.45,

    -- URL publique du resolver Python (joignable depuis le serveur GMod).
    ResolverURL = "http://51.254.203.252:8765",

    -- Timeout des requetes HTTP vers le resolver (secondes).
    ResolverTimeout = 10,

    -- Nombre maximal de titres dans la file d'attente d'une zone.
    MaxQueue = 20,

    -- Nombre maximal de titres conserves dans l'historique d'une zone.
    MaxHistory = 10,

    -- Nombre maximal de votes simultanés (skip/previous) tracks par zone.
    MaxVotes = 50,
}

-- ---------------------------------------------------------------------------
-- Encodage d'une valeur pour l'injection dans une URL (query string).
-- ---------------------------------------------------------------------------

function ZoneMusic.URLEncode(value)
    return string.gsub(tostring(value or ""), "([^%w%-_%.~])", function(char)
        return string.format("%%%02X", string.byte(char))
    end)
end

-- ---------------------------------------------------------------------------
-- Indique si une valeur est une URL directe (non resolue par le resolver).
-- Les liens YouTube/Spotify/Deezer/SoundCloud passent par le resolver.
-- ---------------------------------------------------------------------------

function ZoneMusic.IsDirectURL(value)
    value = string.Trim(tostring(value or ""))
    if value == "" then return false end
    if not string.match(value, "^https?://") then return false end

    local lower = string.lower(value)
    if string.find(lower, "youtube%.com")
        or string.find(lower, "youtu%.be")
        or string.find(lower, "spotify%.com")
        or string.find(lower, "deezer%.com")
        or string.find(lower, "soundcloud%.com") then
        return false
    end

    return true
end

-- ---------------------------------------------------------------------------
-- Teste si une position se trouve dans une zone.
-- ---------------------------------------------------------------------------

function ZoneMusic.IsInZone(pos, zone)
    if not zone then return false end
    if not isvector(zone.min) or not isvector(zone.max) then return false end
    return pos:WithinAABox(zone.min, zone.max)
end

-- ---------------------------------------------------------------------------
-- Retourne la liste des domaines resolus par le resolver Python.
-- Utilisable cote client pour afficher un indice a l'utilisateur.
-- ---------------------------------------------------------------------------

ZoneMusic.ResolverDomains = {
    "youtube.com",
    "youtu.be",
    "spotify.com",
    "deezer.com",
    "soundcloud.com",
}
