# Zone Music (DarkRP) - v7.0.0

Installation : copier `zonemusic` dans `garrysmod/addons/`. Rien à installer côté joueurs.
Pour YouTube / Spotify / recherche par titre : installer `zonemusic-resolver` (voir son README).

## Ce que /music accepte
- Lien mp3/ogg/webradio direct : toujours, sans résolveur
- Lien YouTube, SoundCloud : avec résolveur
- Lien Spotify : avec résolveur (le titre est recherché sur YouTube)
- Un titre : `/music daft punk one more time` (1er résultat YouTube)

## Commandes
`/musicpos1`, `/musicpos2`, `/musiccreate <nom>`, `/musicdelete`, `/musiczones` (admin)
`/music <lien ou titre>`, `/musicstop`, `/musicpause`, `/musicresume` (joueur dans la zone)
`/musicvolume 0-2000`, `/musicversion` (affiche la version)
Console : `zonemusic_volume 0.5`, `zonemusic_version`, `zonemusic_debug`, `zonemusic_cursor`

## Résolveur - Validation périodique des cookies (v7.0.0)

Les cookies YouTube expirent régulièrement. Contrairement aux versions précédentes, la v7.0.0 **ne régénère pas automatiquement** les cookies (aucun navigateur, aucune donnée personnelle dans le conteneur).

**Workflow recommandé :**
1. Sur ton PC, ouvre une fenêtre de navigation privée, connecte-toi à YouTube, exporte les cookies (`cookies.txt`, format Netscape).
2. Sur le panel admin du résolveur, uploade le fichier `cookies.txt`.
3. Le résolveur valide périodiquement les cookies (intervalle configurable, défaut 300 s) et affiche l'état (valide / présent / absent, dernière validation, prochaines vérifications, échecs consécutifs).
4. Si les cookies expirent, renouvelle l'export manuel et ré-uploade via le panel.

Endpoint : `POST /admin/cookies/validate` (authentifié) — bouton "Valider les cookies maintenant" sur le panel admin.

## Lecteur et administration (v7)
F3 active la souris. Cliquer sur le bandeau du petit lecteur le déroule ou le referme.
Les administrateurs (`Config.IsAdmin`) disposent de boutons pour précédent/suivant sans vote, pause/reprise, arrêt et suppression individuelle de titres en attente.
L'arrêt demande confirmation et vide la file et l'historique. Les joueurs conservent les votes précédent/suivant.
Le volume de la zone (0–2000 %, 100 % par défaut) multiplie le volume personnel de chaque auditeur, sans annuler sa sourdine ; la sortie finale reste plafonnée par `MaxVolume`.
Ces commandes sont vérifiées côté serveur et exigent que l'administrateur soit vivant dans la zone.

Nouveautés v7.0.0 :
- Métadonnées enrichies : titre court (`short_title`), artiste principal (`primary_artist`), artistes invités (`featured_artists`), liste complète des artistes (`artists`), pochette (`thumbnail`).
- Widget style Spotify en DHTML avec égaliseur visuel, barre de progression, file d'attente et historique.
- Audio 3D indoor/outdoor : version club stéréo à l'intérieur, version mono 3D atténuée à l'extérieur, fondu d'entrée/sortie, occlusion par les murs.

## Mise à jour
Remplacer les fichiers client ET serveur de l'addon, puis redémarrer le serveur. Garder `garrysmod/data/zonemusic/resolver_key.txt` et la configuration du résolveur : aucune clé ni aucun cookie ne sont inclus dans cette archive.

Vérifications en jeu : F3, clic sur un long titre, entrée/sortie de zone, contrôles admin, et volume de zone avec deux joueurs dont un en sourdine.

## Vérifications de cette version
Tests automatisés avec simulations des fonctions Garry's Mod : permissions admin, pause/reprise, précédent/suivant, suppression par identifiant, arrêt et historique, F3, entrée/sortie de zone, mort du joueur, confirmation et respect de la sourdine.
Le HTML du lecteur a également été vérifié dans Chromium avec de longs titres et plusieurs tailles de fenêtre. Ces contrôles ne remplacent pas un essai sur le serveur Garry's Mod : la lecture réelle, les effets 3D, les pochettes et les interactions avec les autres addons restent à vérifier en jeu.

Depuis la racine du dépôt :
```
lua zonemusic/tests/check_syntax.lua
lua zonemusic/tests/admin_controls.lua
lua zonemusic/tests/client_controls.lua
```