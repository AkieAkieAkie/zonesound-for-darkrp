import os, sys, tempfile, time, unittest, threading, json, urllib.request
from unittest import mock
HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, HERE)
TMP = tempfile.mkdtemp()
os.environ.update(RESOLVER_KEY="k-test", PUBLIC_URL="http://x", CACHE_DIR=TMP, COOKIE_FILE=os.path.join(TMP, "c", "cookies.txt"))
import cookie_support as cs
try:
    import yt_dlp  # noqa: F401
except ImportError:  # downloads are mocked; allow tests without the package
    import types
    _stub = types.ModuleType("yt_dlp")
    _stub.YoutubeDL = object
    _stub.utils = types.SimpleNamespace(DownloadError=Exception)
    sys.modules["yt_dlp"] = _stub
import resolver as r

FUT = str(int(time.time()) + 86400)
GOOD = (f".youtube.com\tTRUE\t/\tTRUE\t{FUT}\tSID\tsecretvalue\n"
        f".evil.com\tTRUE\t/\tTRUE\t{FUT}\tX\ty\n").encode()

class Cookies(unittest.TestCase):
    def test_filters_foreign_domains(self):
        out = cs.normalize_cookies(GOOD).decode()
        self.assertIn("youtube.com", out); self.assertNotIn("evil.com", out)
    def test_rejects_json(self):
        with self.assertRaises(cs.CookieError): cs.normalize_cookies(b'[{"name":"a"}]')
    def test_rejects_all_expired(self):
        p = os.path.join(TMP, "exp.txt")
        open(p, "wb").write(b".youtube.com\tTRUE\t/\tTRUE\t1000\tSID\tv\n")
        with self.assertRaises(cs.CookieError):
            with cs.cookie_snapshot(p): pass
    def test_snapshot_never_touches_source(self):
        cs.replace_cookies(r.COOKIE_FILE, GOOD)
        before = open(r.COOKIE_FILE, "rb").read()
        with cs.cookie_snapshot(r.COOKIE_FILE) as snap:
            self.assertNotEqual(snap, r.COOKIE_FILE)
            open(snap, "w").write("mutated")
        self.assertEqual(open(r.COOKIE_FILE, "rb").read(), before)
    def test_bot_error_is_classified_without_secrets(self):
        msg = cs.safe_error(Exception("Sign in to confirm you’re not a bot secretvalue"))
        self.assertIn("bloque", msg); self.assertNotIn("secretvalue", msg)

class Downloader(unittest.TestCase):
    def test_downloader_uses_snapshot_cookiefile(self):
        cs.replace_cookies(r.COOKIE_FILE, GOOD)
        seen = {}
        class Fake:
            def __init__(self, o): seen.update(o)
            def __enter__(self): return self
            def __exit__(self, *a): pass
        with mock.patch.object(r.yt_dlp, "YoutubeDL", Fake):
            with r.downloader({"format": "bestaudio"}): pass
        self.assertTrue(seen["cookiefile"]); self.assertNotEqual(seen["cookiefile"], r.COOKIE_FILE)
        self.assertEqual(seen["format"], "bestaudio")

class Http(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.srv = r.ThreadingHTTPServer(("127.0.0.1", 0), r.Handler)
        threading.Thread(target=cls.srv.serve_forever, daemon=True).start()
        cls.base = f"http://127.0.0.1:{cls.srv.server_port}"
    @classmethod
    def tearDownClass(cls): cls.srv.shutdown()
    def call(self, path, headers=None, data=None, method=None):
        req = urllib.request.Request(self.base + path, data=data, headers=headers or {}, method=method)
        try:
            with urllib.request.urlopen(req) as resp: return resp.status, json.load(resp)
        except urllib.error.HTTPError as e: return e.code, json.load(e)
    def test_status_requires_key(self):
        self.assertEqual(self.call("/cookies/status")[0], 403)
        self.assertEqual(self.call("/cookies/status", {"X-Zone-Music-Key": "k-test"})[0], 200)
    def test_get_and_post_resolve(self):
        fake = {"url": "u"}
        with mock.patch.object(r, "resolve", return_value=fake):
            self.assertEqual(self.call("/resolve?q=abc", {"X-ZoneMusic-Key": "k-test"}), (200, fake))
            self.assertEqual(self.call("/resolve", {"X-ZoneMusic-Key": "k-test", "Content-Type": "application/json"},
                                       b'{"query":"abc"}', "POST"), (200, fake))

if __name__ == "__main__": unittest.main()
