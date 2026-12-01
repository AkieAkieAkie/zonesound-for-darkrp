# ZoneMusic Resolver — cookies exportés manuellement

Service Python/Docker pour YouTube, recherches par titre, Spotify (titre recherché sur YouTube) et SoundCloud. Deux MP3 mono sont produits : intérieur renforcé et extérieur étouffé, compatibles avec l’audio 3D GMod. La spatialisation et le volume restent gérés par l’addon.

## Mise à jour sur le VPS

Remplacer `resolver.py`, **`cookie_support.py`**, `Dockerfile`, `requirements.txt`, `.dockerignore` et le `docker-compose.yml` à la racine. **Conserver le `.env` existant, sa clé et le cache.** Ne pas recopier `.env.example` sur un `.env` déjà configuré.

```bash
cd /opt/zonemusic/deploy_vps
mkdir -p zonemusic-resolver/cookies
docker compose build --pull --no-cache zonemusic-resolver
docker compose up -d --no-deps zonemusic-resolver
docker compose logs --tail=80 zonemusic-resolver
```

La reconstruction installe le dernier `yt-dlp[default]` (dont EJS) et Deno. Aucun profil navigateur n’est monté : les anciennes variables `COOKIE_BROWSER`, `COOKIE_BROWSER_PROFILE`, `COOKIE_AUTO_REFRESH` et `COOKIE_REFRESH_BEFORE_EXPIRY` sont ignorées.

## Exporter et installer les cookies

1. Sur ton PC, ouvrir une **nouvelle fenêtre privée**, te connecter à YouTube et ouvrir `https://www.youtube.com/robots.txt` dans cette même fenêtre.
2. Exporter les cookies de cette session au format **Netscape cookies.txt**, avec une extension de confiance autorisée en navigation privée. Ne pas choisir JSON.
3. Fermer immédiatement toute la fenêtre privée, sans réutiliser cette session : YouTube renouvelle les cookies pendant la navigation.
4. Via WinSCP, placer l’export dans `zonemusic-resolver/cookies/cookies.txt` sur le VPS. Ne copier ni profil Chromium, ni mots de passe de navigateur.
5. Restreindre les permissions : `chmod 600 zonemusic-resolver/cookies/cookies.txt`. Le Dockerfile actuel tourne en root dans le conteneur ; si un utilisateur personnalisé est configuré, lui donner accès à ce fichier.

Le fichier source reste inchangé : chaque opération yt-dlp utilise une copie temporaire distincte. L’extraction YouTube est validée au démarrage puis toutes les 300 secondes, même sans navigateur. `valid: true` signifie qu’une vidéo de test a pu être extraite, pas que toutes les vidéos ou tous les téléchargements sont garantis. Un fichier absent n’interdit pas les sources qui n’exigent pas de connexion.

**Un export expiré ne peut pas être régénéré automatiquement.** Refaire ces étapes si YouTube refuse la session. Ne jamais partager les cookies ni les inclure dans Git : ils donnent accès à ta session.

## Diagnostic protégé

Exécuter ceci **sur le VPS** : la clé est lue dans le conteneur, pas saisie dans la commande ni affichée.

```bash
docker compose exec -T zonemusic-resolver python - <<'PY'
import json, os, urllib.request
request = urllib.request.Request(
    'http://127.0.0.1:8765/admin/cookies/validate',
    data=b'', method='POST',
    headers={'X-ZoneMusic-Key': os.environ['RESOLVER_KEY']},
)
with urllib.request.urlopen(request, timeout=120) as response:
    print(json.dumps(json.load(response), ensure_ascii=False, indent=2))
PY
```

Pour consulter seulement le dernier état, utiliser `/cookies/status` sans `data` ni `method`. Les deux opérations exigent la clé en en-tête. Aucun contenu de cookie ni sortie brute de yt-dlp n’est renvoyé.

### « Sign in to confirm you’re not a bot »

Cette erreur arrive **pendant l’extraction des métadonnées**, avant FFmpeg ou la lecture 3D. Vérifier d’abord le montage et l’export connecté ci-dessus, puis reconstruire l’image pour actualiser yt-dlp/Deno/EJS. Si un export récent reste refusé, YouTube peut bloquer l’IP du VPS ou exiger des challenges supplémentaires : **aucune correction de code ni cookie ne garantit de contourner ce blocage**. Tester une autre vidéo publique et vérifier la session depuis ton PC aide à isoler le problème. Un 403 au téléchargement peut aussi nécessiter un traitement PO Token spécifique, non fourni par un cookie seul.

Références officielles :
- https://github.com/yt-dlp/yt-dlp/wiki/Extractors#exporting-youtube-cookies
- https://github.com/yt-dlp/yt-dlp/wiki/EJS
- https://github.com/yt-dlp/yt-dlp/wiki/PO-Token-Guide

## Contrat HTTP

- `GET /health` : santé publique, sans validation YouTube.
- `GET /resolve?q=...` : ancien addon.
- `POST /resolve` : nouvel addon, JSON `{"query":"titre ou lien"}` ou formulaire `query`/`q`.
- Les en-têtes `X-ZoneMusic-Key` et `X-Zone-Music-Key` sont acceptés. Jamais de clé dans l’URL.
- `GET /cookies/status` ou `/admin/cookies/status` : dernier diagnostic, authentifié.
- `POST /admin/cookies/validate` : vérification immédiate, authentifiée.
- `POST /admin/cookies` : contenu **brut** Netscape, authentifié, maximum 1 Mio. Pas de multipart. Remplacement atomique après contrôle local ; lancer ensuite la validation YouTube.
- `/cookies/refresh` : supprimé (410 en POST), aucun faux renouvellement automatique.
- `GET`/`HEAD /audio/{id}.mp3` : MP3 publics avec requêtes Range pour GMod.

Réponse : `url`, `outdoor_url`, `title`, `short_title`, `primary_artist`, `artists`, `featured_artists`, `thumbnail`, `duration`, `video_id`, `webpage_url`. Les métadonnées dépendent de la source.

Utiliser HTTPS et limiter l’accès administratif au serveur/administrateurs : HTTP ne protège pas une clé ou un export en transit. Les URLs audio doivent rester accessibles aux joueurs.

## Variables

| Variable | Défaut | Rôle |
|---|---|---|
| `RESOLVER_KEY` | requis | Même clé que `data/zonemusic/resolver_key.txt` dans GMod |
| `PUBLIC_URL` | requis | Adresse publique accessible aux joueurs |
| `PORT` | `8765` | Port HTTP |
| `COOKIE_FILE` | `/etc/zonemusic/cookies.txt` | Export monté dans Docker |
| `COOKIE_VALIDATION_INTERVAL` | `300` | Secondes entre validations, minimum 30 |
| `COOKIE_VALIDATION_URL` | vidéo publique de test | Vérification de l’extraction |
| `YTDLP_USE_DENO` | `1` | Utiliser Deno s’il est installé |
| `CACHE_DIR` | `/var/cache/zonemusic` | Audio et index |
| `MAX_DURATION` | `900` | Durée maximale en secondes |
| `MAX_FILES` | `300` | Nombre de paires audio |
| `CACHE_TTL` | `604800` | Validité des métadonnées |

## Tests

```bash
python3 -m pip install -r zonemusic-resolver/requirements.txt
python3 -m unittest discover -s zonemusic-resolver/tests -v
```

Tests avec cookies fictifs et téléchargements simulés, mais véritable mastering FFmpeg et streaming HTTP. Ils ne prouvent pas l’acceptation de tes cookies par YouTube sur ton VPS : lancer le diagnostic et `/music` en jeu après installation.
