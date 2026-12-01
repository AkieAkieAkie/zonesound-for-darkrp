# ZoneMusic Resolver

Service HTTP qui résout les recherches YouTube/Spotify/SoundCloud, télécharge l'audio, applique un mastering (version "club" intérieur + version "étouffée" extérieur) et sert les fichiers MP3 avec support Range.

## Installation rapide (Docker) — User **ubuntu** (pas root)

```bash
cd /opt/zonemusic/deploy_vps
cp zonemusic-resolver/.env.example zonemusic-resolver/.env
nano zonemusic-resolver/.env          # Remplis RESOLVER_KEY, PUBLIC_URL
docker compose up -d --build
```

## Variables d'environnement

| Variable | Défaut | Description |
|----------|--------|-------------|
| `RESOLVER_KEY` | **requis** | Clé secrète partagée avec l'addon GMod (`data/zonemusic/resolver_key.txt`) |
| `PUBLIC_URL` | **requis** | URL publique du resolver (ex: `http://51.254.203.252:8765`) |
| `CACHE_DIR` | `/var/cache/zonemusic` | Dossier cache audio |
| `MAX_DURATION` | `900` | Durée max par morceau (secondes) |
| `MAX_FILES` | `300` | Nb max fichiers audio en cache |
| `CACHE_TTL` | `604800` | TTL cache recherche (secondes) |
| `PORT` | `8765` | Port d'écoute |

### Gestion automatique des cookies (NOUVEAU v6.1)

Les cookies YouTube expirent régulièrement (6h-24h). Le resolver les renouvelle **automatiquement** depuis un navigateur.

**Configuration pour user ubuntu (recommandé) :**

1. **Sur ton PC** : Connecte-toi à YouTube dans Chrome/Chromium → Ferme complètement le navigateur
2. **Via WinSCP (user ubuntu)** : Copie le dossier `Default` (profil) vers `/home/ubuntu/.config/chromium/Default/`
   - Chrome Windows : `%LOCALAPPDATA%\Google\Chrome\User Data\Default`
   - Chromium Windows : `%LOCALAPPDATA%\Chromium\User Data\Default`
3. **Sur le VPS** : `sudo apt-get install -y chromium`
4. **docker-compose.yml** (généré par `prepare_deploy.bat`) contient déjà :
   ```yaml
   environment:
     - HOME=/home/ubuntu
   volumes:
     - /home/ubuntu/.config/chromium:/home/ubuntu/.config/chromium:ro
   ```

| Variable | Défaut | Description |
|----------|--------|-------------|
| `COOKIE_BROWSER` | `chromium` | Navigateur source : `chromium`, `chrome`, `firefox`, `edge`, `brave`, `opera` |
| `COOKIE_BROWSER_PROFILE` | `Default` | Nom du profil (laisse `Default`) |
| `COOKIE_FILE` | `/etc/zonemusic/cookies.txt` | Fichier cookies Netscape (géré auto) |
| `COOKIE_AUTO_REFRESH` | `1` | `1` = activer renouvellement auto |
| `COOKIE_VALIDATION_INTERVAL` | `1800` | Intervalle validation (secondes, 30 min) |
| `COOKIE_REFRESH_BEFORE_EXPIRY` | `3600` | Renouveler avant expiration estimée (1h) |

#### Endpoints de diagnostic

- `GET /health` — Santé du service
- `GET /cookies/status` — État des cookies (valide, dernière validation, échecs, etc.)
- `POST /cookies/refresh` — Forcer renouvellement manuel
- `GET /resolve?q=...&X-ZoneMusic-Key=...` — Résolution (addon GMod)
- `GET /audio/{id}.mp3` — Streaming audio (support Range)

#### Dépannage cookies

```bash
# Vérifier l'état
curl http://localhost:8765/cookies/status

# Forcer renouvellement
curl -X POST http://localhost:8765/cookies/refresh

# Logs du conteneur
docker logs -f zonemusic-resolver | grep -i cookie
```

**Erreurs courantes :**
- `"valid":false` → Vérifier que `/home/ubuntu/.config/chromium/Default/` existe avec `Cookies`, `Login Data`, `Preferences`
- `Profil navigateur introuvable` → Vérifier `COOKIE_BROWSER_PROFILE` et le montage du volume dans docker-compose.yml
- `Base de données cookies verrouillée` → Fermer le navigateur sur ton PC avant de copier le profil
- `Cookies fraîchement extraits invalides` → Se reconnecter à YouTube dans le navigateur source sur ton PC

## Architecture

```
Requête /resolve (addon GMod)
    │
    ├─ Cache recherche (index.json) → hit ? → Retour URL audio
    │
    └─ Miss → yt-dlp (avec cookies auto depuis /home/ubuntu/.config/chromium) → Téléchargement
                │
                ├─ Mastering FFmpeg → indoor.mp3 (club) + outdoor.mp3 (étouffé)
                │
                └─ Cache audio + nettoyage LRU
```

## Mastering audio

Deux versions générées automatiquement :

- **Indoor (club)** : High-pass 30Hz, boost basses (60Hz +3dB, 100Hz +2dB), présence 2.5kHz, compression, loudnorm -14 LUFS, limiteur -0.95dB
- **Outdoor (étouffé)** : High-pass 45Hz, low-pass 850Hz, boost grave 120Hz, coupe aigus 1.8kHz/4kHz, compression plus forte, loudnorm -16 LUFS

Spatialisation 3D côté client GMod : source au centre de la zone, transition porte, occlusion murs.

## Mise à jour

```bash
cd /opt/zonemusic/deploy_vps
docker compose up -d --build --no-deps zonemusic-resolver
```

Le cache audio (`zonemusic-cache` volume) et les cookies sont préservés.

## Structure des fichiers sur le VPS

```
/opt/zonemusic/deploy_vps/
├── docker-compose.yml              # Config Docker (user ubuntu)
├── zonemusic-resolver/
│   ├── resolver.py                 # Code Python
│   ├── Dockerfile
│   ├── .env                        # Tes secrets (NE PARTAGE PAS)
│   ├── .env.example
│   └── cookies/                    # Fichier cookies.txt généré auto
└── zonemusic/                      # Addon GMod (backup)

/home/ubuntu/.config/chromium/Default/  # Profil Chrome (cookies YouTube source)
```