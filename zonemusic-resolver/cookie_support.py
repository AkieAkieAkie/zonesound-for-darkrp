"""Read-only Netscape cookie source and isolated yt-dlp jars."""

import contextlib
import http.cookiejar
import os
from pathlib import Path
import tempfile
import time


class CookieError(ValueError):
    """A safe message that never includes cookie contents."""


def normalize_cookies(data):
    try:
        text = data.decode("utf-8-sig")
    except UnicodeError:
        raise CookieError("Export cookies illisible : utiliser le format Netscape UTF-8.") from None
    lines = ["# Netscape HTTP Cookie File"]
    for line in text.splitlines():
        if not line.strip() or (line.startswith("#") and not line.startswith("#HttpOnly_")):
            continue
        candidate = line.removeprefix("#HttpOnly_")
        fields = candidate.split("\t")
        if len(fields) != 7:
            raise CookieError("Format cookies invalide : exporter cookies.txt au format Netscape, pas JSON.")
        domain, subdomains, path, secure, expiry, name, _value = fields
        if (not domain or subdomains not in ("TRUE", "FALSE") or secure not in ("TRUE", "FALSE")
                or not path.startswith("/") or not name or not expiry.isdigit()):
            raise CookieError("Export Netscape invalide : refaire l’export des cookies.")
        normalized_domain = domain.lstrip(".").lower()
        if any(normalized_domain == allowed or normalized_domain.endswith("." + allowed)
               for allowed in ("youtube.com", "google.com")):
            lines.append(line)
    if len(lines) == 1:
        raise CookieError("Aucun cookie YouTube/Google dans cet export.")
    return ("\n".join(lines) + "\n").encode("utf-8")


@contextlib.contextmanager
def cookie_snapshot(path):
    if not os.path.isfile(path):
        yield None
        return
    try:
        data = normalize_cookies(Path(path).read_bytes())
    except OSError:
        raise CookieError("Fichier cookies inaccessible : vérifier le montage Docker et ses permissions.") from None
    with tempfile.TemporaryDirectory(prefix="zonemusic-cookies-") as directory:
        snapshot = Path(directory) / "cookies.txt"
        snapshot.write_bytes(data)
        snapshot.chmod(0o600)
        jar = http.cookiejar.MozillaCookieJar(str(snapshot))
        try:
            jar.load(ignore_discard=True, ignore_expires=True)
        except (OSError, ValueError, http.cookiejar.LoadError):
            raise CookieError("Export Netscape invalide : refaire l’export des cookies.") from None
        if not any(cookie.expires is None or cookie.expires == 0 or cookie.expires > time.time()
                   for cookie in jar):
            raise CookieError("Tous les cookies exportés sont expirés : refaire l’export depuis YouTube.")
        yield str(snapshot)


def replace_cookies(path, data):
    normalized = normalize_cookies(data)
    destination = Path(path)
    destination.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=".cookies-", dir=destination.parent)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(normalized)
            stream.flush()
            os.fsync(stream.fileno())
        with cookie_snapshot(temporary):
            pass
        os.replace(temporary, destination)
    finally:
        if os.path.exists(temporary):
            os.remove(temporary)


def safe_error(error):
    """Classify downloader failures without echoing URLs or cookie values."""
    if isinstance(error, CookieError):
        return str(error)
    text = str(error).lower()
    if "not a bot" in text or "confirm you’re not a bot" in text or "confirm you're not a bot" in text:
        return "YouTube bloque cette session ou l’IP du VPS : réexporter les cookies ; un cookie seul ne garantit pas l’accès."
    if any(word in text for word in ("sign in", "login", "expired", "cookie", "authentication")):
        return "Session YouTube refusée : réexporter les cookies depuis une session connectée."
    if any(word in text for word in ("403", "forbidden", "po token")):
        return "Accès YouTube refusé (403) : mettre à jour yt-dlp, puis vérifier la session et l’IP du VPS."
    if any(word in text for word in ("javascript", "js runtime", "signature", "nsig", "challenge", "format is not available")):
        return "Extraction YouTube indisponible : mettre à jour yt-dlp et vérifier Deno et le composant EJS."
    if isinstance(error, (TimeoutError, subprocess_timeout())) or any(word in text for word in ("timed out", "timeout", "connection", "network", "unable to download")):
        return "Connexion distante impossible ou trop lente ; vérifier le réseau du VPS."
    if "ffmpeg" in text:
        return "Traitement FFmpeg impossible : vérifier l’installation et l’espace disque."
    if "morceau trop long" in text:
        return "Morceau trop long pour la limite configurée."
    return "Échec de la recherche ou du traitement audio ; vérifier yt-dlp, FFmpeg et l’espace disque."


def subprocess_timeout():
    import subprocess
    return subprocess.TimeoutExpired