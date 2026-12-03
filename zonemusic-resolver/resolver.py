# -*- coding: utf-8 -*-
"""ZoneMusic resolver: recherche yt-dlp, mastering mono et diffusion HTTP.
   Cookies exportés manuellement, isolés par opération ; aucun profil navigateur."""

import hmac
import contextlib
import shutil
import json
import os
import re
import subprocess
import threading
import time
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import yt_dlp

from cookie_support import CookieError, cookie_snapshot, replace_cookies, safe_error


PORT = int(os.environ.get("PORT", "8765"))
PUBLIC_URL = os.environ.get("PUBLIC_URL", "").rstrip("/")
RESOLVER_KEY = os.environ.get("RESOLVER_KEY", "")
CACHE_DIR = os.environ.get("CACHE_DIR", "/var/cache/zonemusic")
COOKIE_FILE = os.environ.get("COOKIE_FILE", "/etc/zonemusic/cookies.txt")
MAX_DURATION = int(os.environ.get("MAX_DURATION", "900"))
MAX_FILES = max(1, int(os.environ.get("MAX_FILES", "300")))
CACHE_TTL = int(os.environ.get("CACHE_TTL", "604800"))
INDEX_FILE = os.path.join(CACHE_DIR, "index.json")

# Un export manuel ne peut pas être renouvelé sans une nouvelle connexion YouTube.
COOKIE_VALIDATION_INTERVAL = max(30, int(os.environ.get("COOKIE_VALIDATION_INTERVAL", "300")))
COOKIE_VALIDATION_URL = os.environ.get("COOKIE_VALIDATION_URL", "https://www.youtube.com/watch?v=dQw4w9WgXcQ")
MAX_COOKIE_UPLOAD = 1024 * 1024

if not RESOLVER_KEY or RESOLVER_KEY in ("change-moi", "changeme"):
    raise RuntimeError("RESOLVER_KEY doit etre defini dans l'environnement.")
if not PUBLIC_URL:
    raise RuntimeError("PUBLIC_URL doit etre defini avec une URL joignable par le serveur GMod.")

os.makedirs(CACHE_DIR, exist_ok=True)
os.makedirs(os.path.dirname(os.path.abspath(COOKIE_FILE)), exist_ok=True)

_state_lock = threading.Lock()
_index_lock = threading.Lock()
_query_locks = {}
_video_locks = {}
_cookie_lock = threading.Lock()
_cookie_validation_thread = None
_cookie_last_validated = 0
_cookie_last_uploaded = 0
_cookie_valid = None
_cookie_message = "Pas encore vérifié"
_cookie_consecutive_failures = 0
_shutdown_event = threading.Event()

try:
    with open(INDEX_FILE, "r", encoding="utf-8") as stream:
        search_cache = json.load(stream)
    if not isinstance(search_cache, dict):
        search_cache = {}
except (OSError, ValueError):
    search_cache = {}


def get_lock(lock_map, key):
    with _state_lock:
        if key not in lock_map:
            lock_map[key] = threading.Lock()
        return lock_map[key]


def normalize_query(query):
    return " ".join(query.strip().lower().split())


def save_index():
    with _index_lock:
        temporary = INDEX_FILE + ".tmp"
        with open(temporary, "w", encoding="utf-8") as stream:
            json.dump(search_cache, stream, ensure_ascii=False)
        os.replace(temporary, INDEX_FILE)


# ============================================================
# GESTION DES COOKIES
# ============================================================

def _log_cookie(msg):
    print(f"[ZoneMusic][Cookies] {msg}", flush=True)


class SafeYtdlpLogger:
    def debug(self, _message):
        pass

    def warning(self, _message):
        pass

    def error(self, _message):
        pass


def ytdlp_options():
    options = {
        "quiet": True, "no_warnings": True, "noplaylist": True,
        "socket_timeout": 25, "retries": 3, "fragment_retries": 3,
        "concurrent_fragment_downloads": 4, "logger": SafeYtdlpLogger(),
    }
    if os.environ.get("YTDLP_USE_DENO", "1") == "1" and shutil.which("deno"):
        options["js_runtimes"] = {"deno": {}}
    return options


@contextlib.contextmanager
def downloader(extra_options=None):
    # yt-dlp réécrit son cookiefile à la fermeture : jamais le fichier source.
    with cookie_snapshot(COOKIE_FILE) as snapshot:
        options = ytdlp_options()
        if snapshot:
            options["cookiefile"] = snapshot
        options.update(extra_options or {})
        with yt_dlp.YoutubeDL(options) as ydl:
            yield ydl


def _validate_cookies(cookie_file):
    if not os.path.isfile(cookie_file):
        return False, "Fichier cookies absent : importer un export Netscape YouTube."
    try:
        with cookie_snapshot(cookie_file) as snapshot:
            options = ytdlp_options()
            options.update({"cookiefile": snapshot, "skip_download": True,
                            "socket_timeout": 10, "retries": 0})
            with yt_dlp.YoutubeDL(options) as ydl:
                info = ydl.extract_info(COOKIE_VALIDATION_URL, download=False)
        return (True, "Extraction YouTube réussie avec cet export") if info else (False, "Aucun résultat de validation")
    except Exception as error:
        return False, safe_error(error)


def validate_cookies_now():
    global _cookie_last_validated, _cookie_valid, _cookie_message, _cookie_consecutive_failures
    with _cookie_lock:
        _cookie_valid, _cookie_message = _validate_cookies(COOKIE_FILE)
        _cookie_last_validated = time.time()
        _cookie_consecutive_failures = 0 if _cookie_valid else _cookie_consecutive_failures + 1
        _log_cookie(_cookie_message)
        return cookie_status()


def cookie_status():
    # Aucun contenu, taille de fichier, nom de profil ou sortie brute de yt-dlp.
    return {
        "cookie_file_exists": os.path.isfile(COOKIE_FILE),
        "valid": _cookie_valid,
        "message": _cookie_message,
        "last_validated": _cookie_last_validated,
        "last_uploaded": _cookie_last_uploaded,
        "consecutive_failures": _cookie_consecutive_failures,
        "validation_interval": COOKIE_VALIDATION_INTERVAL,
        "next_validation": _cookie_last_validated + COOKIE_VALIDATION_INTERVAL if _cookie_last_validated else None,
        "auto_refresh_enabled": False,
    }


def _cookie_validation_loop():
    while not _shutdown_event.is_set():
        validate_cookies_now()
        if _shutdown_event.wait(COOKIE_VALIDATION_INTERVAL):
            break


def start_cookie_validation_thread():
    global _cookie_validation_thread
    if _cookie_validation_thread and _cookie_validation_thread.is_alive():
        return
    _cookie_validation_thread = threading.Thread(target=_cookie_validation_loop, daemon=True, name="CookieValidator")
    _cookie_validation_thread.start()


def spotify_to_query(url):
    endpoint = "https://open.spotify.com/oembed?url=" + urllib.parse.quote(url, safe="")
    with urllib.request.urlopen(endpoint, timeout=15) as response:
        data = json.load(response)
    title = data.get("title")
    if not title:
        raise ValueError("Impossible de lire le titre Spotify.")
    return title + " audio"


def extract_info(target):
    with downloader() as ydl:
        info = ydl.extract_info(target, download=False)

    if not info:
        raise ValueError("Aucun resultat.")
    if "entries" in info:
        entries = [entry for entry in (info.get("entries") or []) if entry]
        if not entries:
            raise ValueError("Aucun resultat.")
        info = entries[0]

    duration = float(info.get("duration") or 0)
    if duration > MAX_DURATION:
        raise ValueError(f"Morceau trop long (maximum {MAX_DURATION // 60} minutes).")

    video_id = re.sub(r"[^\w-]", "", str(info.get("id") or ""))
    if not video_id:
        raise ValueError("Identifiant audio invalide.")

    thumbnail = info.get("thumbnail")
    if not thumbnail:
        thumbnails = info.get("thumbnails") or []
        for item in reversed(thumbnails):
            if isinstance(item, dict) and item.get("url"):
                thumbnail = item["url"]
                break

    if not thumbnail:
        thumbnail = f"https://i.ytimg.com/vi/{video_id}/hqdefault.jpg"

    return {
        "id": video_id,
        "title": str(info.get("title") or "Titre inconnu")[:160],
        "short_title": str(info.get("track") or info.get("title") or "Titre inconnu")[:160],
        "primary_artist": str(info.get("artist") or info.get("creator") or info.get("uploader") or "")[:160],
        "artists": [str(artist)[:160] for artist in (info.get("artists") or []) if artist],
        "featured_artists": [],
        "duration": duration,
        "thumbnail": str(thumbnail)[:1000],
        "webpage_url": info.get("webpage_url") or target,
        "created": int(time.time()),
    }


def master_audio(source, indoor_path, outdoor_path):
    filters = (
        "[0:a]asplit=2[club][outside];"
        "[club]"
        "highpass=f=30,"
        "equalizer=f=60:t=q:w=1:g=3,"
        "equalizer=f=100:t=q:w=1:g=2,"
        "equalizer=f=2500:t=q:w=1:g=1.5,"
        "acompressor=threshold=0.25:ratio=3:attack=10:release=100,"
        "loudnorm=I=-14:TP=-1.0:LRA=7:linear=false,"
        "alimiter=limit=0.95:attack=5:release=80"
        "[clubout];"
        "[outside]"
        "highpass=f=45,"
        "lowpass=f=850,"
        "equalizer=f=120:t=q:w=1:g=3,"
        "equalizer=f=350:t=q:w=1:g=1,"
        "equalizer=f=1800:t=q:w=1:g=-8,"
        "equalizer=f=4000:t=q:w=1:g=-15,"
        "acompressor=threshold=0.25:ratio=4:attack=15:release=150,"
        "loudnorm=I=-16:TP=-1.5:LRA=8:linear=false,"
        "alimiter=limit=0.90:attack=5:release=100"
        "[outsideout]"
    )

    command = [
        "ffmpeg", "-hide_banner", "-loglevel", "error", "-y",
        "-i", source,
        "-filter_complex", filters,
        "-map", "[clubout]", "-ar", "48000", "-ac", "1",
        "-c:a", "libmp3lame", "-b:a", "160k", indoor_path,
        "-map", "[outsideout]", "-ar", "48000", "-ac", "1",
        "-c:a", "libmp3lame", "-b:a", "96k", outdoor_path,
    ]

    result = subprocess.run(command, capture_output=True, text=True, timeout=600)
    if result.returncode != 0:
        raise RuntimeError("FFmpeg a echoue : " + (result.stderr or "")[-1200:])

    for path in (indoor_path, outdoor_path):
        if not os.path.isfile(path) or os.path.getsize(path) < 1024:
            raise RuntimeError("Fichier audio genere absent ou vide.")


def download_audio(info):
    video_id = info["id"]
    indoor = os.path.join(CACHE_DIR, video_id + ".mp3")
    outdoor = os.path.join(CACHE_DIR, video_id + "_outside.mp3")
    indoor_tmp = indoor + ".tmp.mp3"
    outdoor_tmp = outdoor + ".tmp.mp3"

    if os.path.isfile(indoor) and os.path.isfile(outdoor):
        return indoor, outdoor

    options = {
        "format": "bestaudio/best",
        "outtmpl": os.path.join(CACHE_DIR, video_id + ".source.%(ext)s"),
        "buffersize": 1024 * 1024,
        "overwrites": True,
    }

    source = None
    try:
        print("[ZoneMusic] Telechargement :", info["title"], flush=True)
        with downloader(options) as ydl:
            downloaded = ydl.extract_info(info["webpage_url"], download=True)
            source = ydl.prepare_filename(downloaded)

        if not source or not os.path.isfile(source):
            raise RuntimeError("Source audio telechargee introuvable.")

        print("[ZoneMusic] Mastering interieur/exterieur :", video_id, flush=True)
        master_audio(source, indoor_tmp, outdoor_tmp)

        os.replace(indoor_tmp, indoor)
        os.replace(outdoor_tmp, outdoor)
    finally:
        for path in (source, indoor_tmp, outdoor_tmp):
            if path and os.path.isfile(path):
                try:
                    os.remove(path)
                except OSError:
                    pass

    clean_cache()
    return indoor, outdoor


def clean_cache():
    groups = {}
    for name in os.listdir(CACHE_DIR):
        if not name.endswith(".mp3") or name.endswith(".tmp.mp3"):
            continue
        key = name[:-12] if name.endswith("_outside.mp3") else name[:-4]
        path = os.path.join(CACHE_DIR, name)
        groups.setdefault(key, []).append(path)

    ordered = sorted(
        groups.items(),
        key=lambda item: max(os.path.getmtime(path) for path in item[1]),
        reverse=True,
    )

    for _, paths in ordered[MAX_FILES:]:
        for path in paths:
            try:
                os.remove(path)
            except OSError:
                pass


def resolve(query):
    query = (query or "").strip()
    if not query:
        raise ValueError("Recherche vide.")

    cache_key = normalize_query(query)
    with get_lock(_query_locks, cache_key):
        with _index_lock:
            cached = search_cache.get(cache_key)

        info = None
        if isinstance(cached, dict):
            age = time.time() - float(cached.get("created", 0))
            if age <= CACHE_TTL:
                info = cached

        if info is None:
            target = spotify_to_query(query) if "spotify.com" in query.lower() else query
            if not re.match(r"^https?://", target, flags=re.I):
                target = "ytsearch1:" + target
            info = extract_info(target)
            with _index_lock:
                search_cache[cache_key] = info
            save_index()

        with get_lock(_video_locks, info["id"]):
            download_audio(info)

        return {
            "url": f"{PUBLIC_URL}/audio/{info['id']}.mp3",
            "outdoor_url": f"{PUBLIC_URL}/audio/{info['id']}_outside.mp3",
            "title": info.get("title", query),
            "short_title": info.get("short_title") or info.get("title", query),
            "primary_artist": info.get("primary_artist", ""),
            "artists": info.get("artists", []),
            "featured_artists": info.get("featured_artists", []),
            "duration": info.get("duration") or 0,
            "video_id": info.get("id", ""),
            "thumbnail": info.get("thumbnail") or (
                f"https://i.ytimg.com/vi/{info.get('id', '')}/hqdefault.jpg"
            ),
            "webpage_url": info.get("webpage_url", ""),
        }


# ============================================================
# SERVEUR HTTP
# ============================================================

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def send_json(self, status, payload):
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def do_GET(self):
        self.handle_request()

    def do_HEAD(self):
        self.handle_request()

    def handle_request(self):
        parsed = urllib.parse.urlparse(self.path)

        if parsed.path == "/health":
            return self.send_json(200, {"ok": True, "service": "zonemusic-resolver"})

        if parsed.path in ("/cookies/status", "/admin/cookies/status"):
            if not self.authorized():
                return self.send_json(403, {"error": "Accès refusé."})
            return self.send_json(200, cookie_status())

        if parsed.path in ("/cookies/refresh", "/admin/cookies/validate", "/admin/cookies"):
            return self.send_json(405, {"error": "Utiliser POST authentifié ; les cookies doivent être réexportés manuellement."})

        if parsed.path == "/resolve":
            if not self.authorized():
                return self.send_json(403, {"error": "Accès refusé."})
            query = urllib.parse.parse_qs(parsed.query).get("q", [""])[0]
            return self.send_resolution(query)

        match = re.fullmatch(r"/audio/([\w-]+)\.mp3", parsed.path)
        if match:
            return self.serve_audio(match.group(1))

        return self.send_json(404, {"error": "Introuvable."})

    def authorized(self):
        supplied = self.headers.get("X-ZoneMusic-Key") or self.headers.get("X-Zone-Music-Key", "")
        return hmac.compare_digest(supplied.encode("utf-8"), RESOLVER_KEY.encode("utf-8"))

    def read_body(self, limit):
        try:
            size = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            raise ValueError("Content-Length invalide") from None
        if size <= 0 or size > limit or self.headers.get("Transfer-Encoding"):
            raise ValueError("Corps absent, trop volumineux ou encodage non accepté")
        self.connection.settimeout(30)
        body = self.rfile.read(size)
        if len(body) != size:
            raise ValueError("Corps incomplet")
        return body

    def do_POST(self):
        global _cookie_last_uploaded, _cookie_valid, _cookie_message, _cookie_last_validated, _cookie_consecutive_failures
        path = urllib.parse.urlparse(self.path).path
        if path not in ("/resolve", "/admin/cookies", "/admin/cookies/validate", "/cookies/refresh"):
            return self.send_json(404, {"error": "Introuvable."})
        if not self.authorized():
            return self.send_json(403, {"error": "Accès refusé."})
        if path == "/cookies/refresh":
            return self.send_json(410, {"error": "Renouvellement navigateur supprimé : réexporter puis importer cookies.txt via POST /admin/cookies."})
        if path == "/admin/cookies/validate":
            return self.send_json(200, validate_cookies_now())
        try:
            if path == "/admin/cookies":
                body = self.read_body(MAX_COOKIE_UPLOAD)
                with _cookie_lock:
                    replace_cookies(COOKIE_FILE, body)
                    _cookie_last_uploaded = time.time()
                    _cookie_valid = None
                    _cookie_last_validated = 0
                    _cookie_consecutive_failures = 0
                    _cookie_message = "Export importé ; validation YouTube à lancer"
                return self.send_json(200, {"success": True, **cookie_status()})
            body = self.read_body(16384).decode("utf-8")
            content_type = self.headers.get("Content-Type", "").split(";")[0].strip()
            if content_type == "application/json":
                payload = json.loads(body)
            else:
                # Anciennes versions : POST form, parfois JSON encapsulé dans une clé.
                form = urllib.parse.parse_qs(body)
                payload = {key: values[0] for key, values in form.items()}
                if not payload and body.lstrip().startswith("{"):
                    payload = json.loads(body)
            if not isinstance(payload, dict):
                raise ValueError("Objet JSON requis")
            query = payload.get("query") or payload.get("q") or ""
            if not isinstance(query, str):
                raise ValueError("Recherche texte requise")
        except CookieError as error:
            return self.send_json(400, {"error": str(error)})
        except (ValueError, UnicodeError, TimeoutError):
            return self.send_json(400, {"error": "Requête invalide : utiliser JSON query/q ou un export Netscape brut pour les cookies."})
        except OSError:
            return self.send_json(500, {"error": "Écriture cookies impossible : vérifier le montage et les permissions."})
        return self.send_resolution(query)

    def send_resolution(self, query):
        try:
            return self.send_json(200, resolve(query))
        except Exception as error:
            message = safe_error(error)
            print("[ZoneMusic] Erreur resolve :", message, flush=True)
            return self.send_json(400 if isinstance(error, ValueError) else 502, {"error": message})

    def serve_audio(self, file_id):
        path = os.path.join(CACHE_DIR, file_id + ".mp3")
        if not os.path.isfile(path):
            return self.send_json(404, {"error": "Audio introuvable."})

        size = os.path.getsize(path)
        if size <= 0:
            return self.send_json(404, {"error": "Audio vide."})

        start, end, status = 0, size - 1, 200
        header = self.headers.get("Range")
        if header:
            match = re.fullmatch(r"bytes=(\d*)-(\d*)", header.strip())
            if not match or (not match.group(1) and not match.group(2)):
                return self.range_error(size)

            first, last = match.groups()
            if not first:
                suffix = int(last)
                if suffix <= 0:
                    return self.range_error(size)
                start = max(0, size - suffix)
            else:
                start = int(first)
                if last:
                    end = int(last)

            if start >= size or end < start:
                return self.range_error(size)
            end = min(end, size - 1)
            status = 206

        length = end - start + 1
        self.send_response(status)
        self.send_header("Content-Type", "audio/mpeg")
        self.send_header("Content-Length", str(length))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Cache-Control", "public, max-age=86400")
        self.send_header("Connection", "close")
        if status == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.end_headers()

        if self.command == "HEAD":
            return

        try:
            with open(path, "rb") as audio:
                audio.seek(start)
                remaining = length
                while remaining:
                    chunk = audio.read(min(65536, remaining))
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    remaining -= len(chunk)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def range_error(self, size):
        self.send_response(416)
        self.send_header("Content-Range", f"bytes */{size}")
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, *_args):
        pass


# ============================================================
# DÉMARRAGE
# ============================================================

if __name__ == "__main__":
    print(f"[ZoneMusic] Resolver sur le port {PORT}", flush=True)
    print(f"[ZoneMusic] Cache : {CACHE_DIR}", flush=True)
    print(f"[ZoneMusic] Cookies : {COOKIE_FILE} ({'actifs' if os.path.isfile(COOKIE_FILE) else 'absents'})", flush=True)
    print("[ZoneMusic] Cookies : export manuel, aucune récupération de profil navigateur", flush=True)
    if os.environ.get("YTDLP_USE_DENO", "1") == "1" and not shutil.which("deno"):
        print("[ZoneMusic] Deno absent : installer Deno pour les challenges YouTube", flush=True)

    # Démarrer le thread de validation cookies
    start_cookie_validation_thread()

    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    server.daemon_threads = True

    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("[ZoneMusic] Arrêt demandé", flush=True)
    finally:
        _shutdown_event.set()
        if _cookie_validation_thread and _cookie_validation_thread.is_alive():
            _cookie_validation_thread.join(timeout=5)
        server.shutdown()
        print("[ZoneMusic] Arrêté proprement", flush=True)