--[[
    ZoneMusic - Point d'entree (v7.0.0)
    ====================================
    Charge la configuration partagee, puis les modules serveur et client.
    Ce fichier est execute automatiquement par Garry's Mod via le dossier
    lua/autorun/.

    Aucun secret (cle du resolver, mot de passe admin) n'est lie ici.
]]

ZoneMusic = ZoneMusic or {}

-- ---------------------------------------------------------------------------
-- Chargement cote serveur
-- ---------------------------------------------------------------------------

if SERVER then
    -- Envoyer les fichiers aux clients.
    AddCSLuaFile("zonemusic/sh_config.lua")
    AddCSLuaFile("zonemusic/cl_zonemusic.lua")

    -- Configuration partagee (disponible sur les deux cotes).
    include("zonemusic/sh_config.lua")

    -- Module serveur : zones, file d'attente, votes, historique, admin.
    include("zonemusic/sv_zonemusic.lua")

    print("[ZoneMusic] Module serveur charge (v" .. (ZoneMusic.Version or "inconnue") .. ").")
end

-- ---------------------------------------------------------------------------
-- Chargement cote client
-- ---------------------------------------------------------------------------

if CLIENT then
    -- Configuration partagee (disponible sur les deux cotes).
    include("zonemusic/sh_config.lua")

    -- Module client : audio 3D, widget Spotify-style, reseau.
    include("zonemusic/cl_zonemusic.lua")

    print("[ZoneMusic] Module client charge (v" .. (ZoneMusic.Version or "inconnue") .. ").")
end

-- ---------------------------------------------------------------------------
-- Chargement partage (serveur ET client)
-- ---------------------------------------------------------------------------

-- sh_config est deja include au-dessus dans chaque branche, mais on s'assure
-- que la table existe quoi qu'il arrive.
if not ZoneMusic.Config then
    include("zonemusic/sh_config.lua")
end

print("[ZoneMusic] Point d'entree initialise (v" .. (ZoneMusic.Version or "inconnue") .. ").")
