"""Tile Deck bridge on the Car Thing (Python 3.7, standard library only).

- Bluetooth: RFCOMM server on channel 22. The paired Mac connects and stays
  connected; taps go to it as JSON lines and results come back the same way.
  Only encrypted links from paired devices are accepted.
- Screen: when no USB host is attached (phone charger), serves the deck on
  127.0.0.1:8891 and points Chromium at it. When the Mac's USB is attached,
  it frees the port so DeskThing works as before.
- Keeps the adapter connectable: the stock firmware boots non-connectable and
  bluetoothd resets it once it finishes starting.
- Logs uptime and USB state every minute, to diagnose unexplained drops.
- Media: RFCOMM channel 23 receives files from the Mac into /var/tiledeck/media
  (at most 25 items, 200 MB; each file checked against its SHA-1 before it is kept).
"""
import base64
import hashlib
import http.client
import json
import os
import re
import signal
import socket
import struct
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
CHANNEL = 22
PORT = int(os.environ.get("TILEDECK_PORT", "8891"))
FORCE_SCREEN = os.environ.get("TILEDECK_FORCE_SCREEN") == "1"  # testing over USB
DECK_URL = "http://127.0.0.1:%d/" % PORT
HOME_URL = "file:///usr/share/qt-superbird-app/webapp/index.html"
SOL_BLUETOOTH, BT_SECURITY, BT_SECURITY_MEDIUM = 274, 4, 2
MEDIA_CHANNEL = 23
MEDIA_DIR = os.path.join(HERE, "media")
ID_RE = re.compile(r"^[0-9a-f]{20}$")
MAX_FILE, MAX_TOTAL, MAX_ITEMS = 64 << 20, 220 << 20, 25


def log(*a):
    print(time.strftime("%H:%M:%S"), *a, flush=True)


def sh(*cmd):
    try:
        return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              stdin=subprocess.DEVNULL, timeout=10).stdout.decode(errors="replace")
    except Exception as e:  # noqa: BLE001 - keep the bridge alive whatever happens
        return str(e)


# --- Bluetooth link to the Mac ------------------------------------------------

class MacLink:
    def __init__(self):
        self.conn = None
        self.lock = threading.Lock()
        self.seq = 0
        self.waiting = {}  # seq -> [threading.Event, result]
        self.profile = None  # last profile the Mac sent: name, auto, profiles, tiles
        self.rev = 0
        self.contrib = None  # GitHub contribution calendar the Mac fetched
        self.crev = 0
        self.mstatus = ""  # media sync status text from the Mac
        self.clock = None  # (Mac epoch ms, local monotonic when received, tz minutes)
        self.clips = []  # clipboard previews from the Mac, memory only (never written to disk)
        self.cliprev = 0

    @property
    def connected(self):
        return self.conn is not None

    def serve(self):
        srv = socket.socket(socket.AF_BLUETOOTH, socket.SOCK_STREAM, socket.BTPROTO_RFCOMM)
        srv.setsockopt(SOL_BLUETOOTH, BT_SECURITY, bytes([BT_SECURITY_MEDIUM, 0]))
        srv.bind((socket.BDADDR_ANY, CHANNEL))
        srv.listen(2)
        log("bluetooth: listening on RFCOMM", CHANNEL)
        while True:
            conn, addr = srv.accept()
            # A new link replaces any old one (a stale half-open link must not block).
            old, self.conn = self.conn, conn
            if old:
                try:
                    old.close()
                except OSError:
                    pass
            # The Mac pings every 15 s; silence for 60 s means the link is dead.
            conn.settimeout(60)
            log("bluetooth: Mac connected", addr[0][-5:])
            threading.Thread(target=self.read, args=(conn,), daemon=True).start()

    def read(self, conn):
        buf = b""
        try:
            while True:
                data = conn.recv(4096)
                if not data:
                    break
                buf += data
                while b"\n" in buf:
                    line, buf = buf.split(b"\n", 1)
                    try:
                        msg = json.loads(line.decode())
                    except ValueError:
                        continue
                    if msg.get("t") == "ping":
                        conn.sendall(b'{"t":"pong"}\n')
                    elif msg.get("t") == "clips":
                        self.clips = [{"id": int(c.get("id") or 0), "text": str(c.get("text") or "")[:240],
                                       "len": int(c.get("len") or 0), "lines": int(c.get("lines") or 1)}
                                      for c in (msg.get("items") or [])[:9]]
                        self.cliprev += 1
                    elif msg.get("t") == "profile":
                        self.profile = {k: msg.get(k) for k in ("name", "auto", "profiles", "tiles", "snippets")}
                        self.rev += 1
                        log("profile:", msg.get("name"), "(auto)" if msg.get("auto") else "")
                    elif msg.get("t") == "contrib":
                        self.contrib = {k: msg.get(k) for k in ("user", "total", "start", "counts", "levels")}
                        self.crev += 1
                        log("contrib:", msg.get("total"), "contributions")
                    elif msg.get("t") == "mstatus":
                        self.mstatus = str(msg.get("text") or "")[:120]
                    elif msg.get("t") == "clock":
                        self.clock = (float(msg.get("epoch") or 0), time.monotonic(), int(msg.get("tz") or 0))
                    elif msg.get("t") == "result":
                        w = self.waiting.get(msg.get("seq"))
                        if w:
                            w[1] = msg
                            w[0].set()
        except socket.timeout:
            log("bluetooth: no ping from the Mac for 60 s")
        except OSError as e:
            log("bluetooth: link error", e)
        finally:
            if self.conn is conn:
                self.conn = None
            try:
                conn.close()
            except OSError:
                pass
            log("bluetooth: Mac disconnected")

    def select(self, profile):
        conn = self.conn
        if conn is None:
            return {"ok": False, "error": "Mac not connected"}
        try:
            conn.sendall((json.dumps({"t": "select", "profile": profile}) + "\n").encode())
            return {"ok": True}
        except OSError as e:
            return {"ok": False, "error": "link error: %s" % e}

    def tap(self, tile_id, timeout=5.0):
        return self.request({"t": "tap", "id": tile_id}, timeout)

    def clip(self, clip_id):
        return self.request({"t": "clip", "id": clip_id}, 5.0)

    def clipdel(self, clip_id):
        return self.request({"t": "clipdel", "id": clip_id}, 5.0)

    def request(self, msg, timeout):
        conn = self.conn
        if conn is None:
            return {"ok": False, "error": "Mac not connected"}
        with self.lock:
            self.seq += 1
            seq = self.seq
        w = [threading.Event(), None]
        self.waiting[seq] = w
        try:
            msg["seq"] = seq
            conn.sendall((json.dumps(msg) + "\n").encode())
            if not w[0].wait(timeout):
                return {"ok": False, "error": "Mac not responding"}
            r = w[1]
            return {"ok": bool(r.get("ok")), "error": r.get("error")}
        except OSError as e:
            return {"ok": False, "error": "link error: %s" % e}
        finally:
            self.waiting.pop(seq, None)


LINK = MacLink()


# --- Media store, filled by the Mac over RFCOMM 23 -----------------------------------

class MediaStore:
    def __init__(self):
        os.makedirs(MEDIA_DIR, exist_ok=True)
        self.rev = self.mtime()

    def mtime(self):
        try:
            return int(os.path.getmtime(os.path.join(MEDIA_DIR, "manifest.json")) * 1000)
        except OSError:
            return 0

    def path(self, name):
        return os.path.join(MEDIA_DIR, name)

    def listing(self):
        files, partial = {}, {}
        for n in os.listdir(MEDIA_DIR):
            size = os.path.getsize(self.path(n))
            if ID_RE.match(n):
                files[n] = size
            elif n.endswith(".part") and ID_RE.match(n[:-5]):
                partial[n[:-5]] = size
        return {"files": files, "partial": partial}

    def total(self):
        return sum(os.path.getsize(self.path(n)) for n in os.listdir(MEDIA_DIR))

    def serve(self):
        srv = socket.socket(socket.AF_BLUETOOTH, socket.SOCK_STREAM, socket.BTPROTO_RFCOMM)
        srv.setsockopt(SOL_BLUETOOTH, BT_SECURITY, bytes([BT_SECURITY_MEDIUM, 0]))
        srv.bind((socket.BDADDR_ANY, MEDIA_CHANNEL))
        srv.listen(2)
        log("media: listening on RFCOMM", MEDIA_CHANNEL)
        while True:
            conn, _ = srv.accept()
            threading.Thread(target=self.handle, args=(conn,), daemon=True).start()

    def handle(self, conn):
        f = conn.makefile("rb")

        def reply(obj):
            conn.sendall((json.dumps(obj) + "\n").encode())
        try:
            while True:
                line = f.readline(1 << 20)
                if not line:
                    break
                try:
                    msg = json.loads(line.decode())
                except ValueError:
                    continue
                op = msg.get("op")
                if op == "list":
                    reply(self.listing())
                elif op == "put":
                    err = self.put(f, msg)
                    reply({"ok": err is None, "error": err})
                    if err and err.startswith("!"):  # the byte stream is out of step: drop the link
                        break
                elif op == "manifest":
                    err = self.manifest(msg.get("items"))
                    reply({"ok": err is None, "error": err})
        except (OSError, ValueError) as e:
            log("media: link error", e)
        finally:
            try:
                conn.close()
            except OSError:
                pass

    def put(self, f, msg):
        fid, size, off = str(msg.get("id")), int(msg.get("size") or 0), int(msg.get("offset") or 0)
        part = self.path(fid + ".part")
        have = os.path.getsize(part) if os.path.exists(part) else 0
        if not ID_RE.match(fid) or not 0 < size <= MAX_FILE or not 0 <= off <= min(size, have):
            return "!bad put"
        if self.total() - have + size > MAX_TOTAL:
            return "!storage limit"
        with open(part, "r+b" if have else "wb") as out:
            out.truncate(off)
            out.seek(off)
            left = size - off
            while left:
                chunk = f.read(min(65536, left))
                if not chunk:
                    return "!link closed mid-file"
                out.write(chunk)
                left -= len(chunk)
        h = hashlib.sha1()
        with open(part, "rb") as src:
            for chunk in iter(lambda: src.read(65536), b""):
                h.update(chunk)
        if h.hexdigest()[:20] != fid:
            os.remove(part)
            return "checksum mismatch"
        os.rename(part, self.path(fid))
        log("media: stored", fid, size, "bytes")
        return None

    def manifest(self, items):
        if not isinstance(items, list) or len(items) > MAX_ITEMS:
            return "bad manifest"
        keep = set()
        for it in items:
            ids = [str(it.get("id")), str(it.get("thumb"))]
            if it.get("kind") not in ("image", "gif", "anim") or not all(ID_RE.match(i) and os.path.exists(self.path(i)) for i in ids):
                return "missing file for %s" % it.get("name")
            keep.update(ids)
        tmp = self.path("manifest.tmp")
        with open(tmp, "w") as out:
            json.dump({"items": items}, out)
        os.rename(tmp, self.path("manifest.json"))
        for n in os.listdir(MEDIA_DIR):  # drop files no longer listed (keep partial uploads)
            if ID_RE.match(n) and n not in keep:
                os.remove(self.path(n))
        self.rev = self.mtime()
        log("media: manifest with", len(items), "items")
        return None


MEDIA = MediaStore()


# --- Backlight: top buttons 1 and 5 step it; the level is kept across restarts -----------
# The stock light-sensor service (sp-als-backlight) would undo a manual level within
# seconds, so while a manual level is set it is paused (SIGSTOP) and resumed for Auto.

class Backlight:
    STEPS = 10
    SAVED = os.path.join(HERE, "brightness")

    def __init__(self):
        dirs = sorted(os.listdir("/sys/class/backlight")) if os.path.isdir("/sys/class/backlight") else []
        self.dir = os.path.join("/sys/class/backlight", dirs[0]) if dirs else None
        self.wanted = None
        try:
            with open(self.SAVED) as f:
                self.wanted = int(f.read().strip())
        except (OSError, ValueError):
            pass
        if self.wanted is not None:
            self.sensor(False)

    @staticmethod
    def sensor(on):
        """Resume (on) or pause the light-sensor service."""
        for pid in os.listdir("/proc"):
            if not pid.isdigit():
                continue
            try:
                with open("/proc/%s/cmdline" % pid, "rb") as f:
                    if f.read().split(b"\0")[0].endswith(b"sp-als-backlight"):
                        os.kill(int(pid), signal.SIGCONT if on else signal.SIGSTOP)
            except OSError:
                pass

    def read(self, name):
        with open(os.path.join(self.dir, name)) as f:
            return int(f.read().strip())

    def write(self, level):
        with open(os.path.join(self.dir, "brightness"), "w") as f:
            f.write(str(level))

    def step(self, step):
        if not self.dir:
            return {"ok": False, "error": "no backlight found"}
        top = self.read("max_brightness")
        unit = max(1, top // self.STEPS)
        if self.wanted is None and step > 0:  # already on Auto: stay there
            return {"ok": True, "auto": True, "level": self.read("brightness"), "max": top}
        cur = self.wanted if self.wanted is not None else self.read("brightness")
        level = (cur + unit // 2) // unit * unit + step * unit
        if step > 0 and cur >= top:  # one step past the top hands back to the light sensor
            self.wanted = None
            try:
                os.remove(self.SAVED)
            except OSError:
                pass
            self.sensor(True)
            log("backlight: auto")
            return {"ok": True, "auto": True, "level": cur, "max": top}
        level = max(unit, min(top, level))  # never fully dark
        self.sensor(False)
        self.wanted = level
        self.write(level)
        with open(self.SAVED, "w") as f:
            f.write(str(level))
        return {"ok": True, "level": level, "max": top}

    def hold(self):
        """Re-applies the chosen level if something else (the light sensor service) changes it."""
        while True:
            try:
                if self.dir and self.wanted is not None and self.read("brightness") != self.wanted:
                    self.write(self.wanted)
            except (OSError, ValueError):
                pass
            time.sleep(1)


BACKLIGHT = Backlight()


# --- Deck web server (charger mode only) ----------------------------------------

def saved_screensaver():
    try:
        with open(os.path.join(HERE, "screensaver")) as f:
            return f.read().strip() or None
    except OSError:
        return None


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, code, body, ctype="application/json"):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def send_file(self, p):
        try:
            f = open(p, "rb")
        except OSError:
            return self.send(404, {"ok": False})
        with f:
            head = f.read(4)
            ctype = "image/gif" if head.startswith(b"GIF8") else "image/jpeg" if head.startswith(b"\xff\xd8") else "application/octet-stream"
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Cache-Control", "max-age=31536000, immutable")  # files are named by their hash
            self.send_header("Content-Length", str(os.path.getsize(p)))
            self.end_headers()
            self.wfile.write(head)
            for chunk in iter(lambda: f.read(65536), b""):
                self.wfile.write(chunk)

    def do_GET(self):
        path = self.path.split("?")[0].split("#")[0]
        if path == "/status":
            p = LINK.profile or {}
            return self.send(200, {"mac": LINK.connected, "rev": LINK.rev, "profile": p.get("name"),
                                   "auto": p.get("auto"), "profiles": p.get("profiles") or [],
                                   "crev": LINK.crev, "mrev": MEDIA.rev, "mstatus": LINK.mstatus, "ss": saved_screensaver(),
                                   "cliprev": LINK.cliprev,
                                   "now": LINK.clock and LINK.clock[0] + (time.monotonic() - LINK.clock[1]) * 1000,
                                   "tz": LINK.clock and LINK.clock[2]})
        if path == "/media/manifest.json":
            try:
                with open(MEDIA.path("manifest.json"), "rb") as f:
                    return self.send(200, f.read())
            except OSError:
                return self.send(200, {"items": []})
        m = re.match(r"^/media/([0-9a-f]{20})$", path)
        if m:
            return self.send_file(MEDIA.path(m.group(1)))
        if path == "/snippets.json":
            return self.send(200, (LINK.profile or {}).get("snippets") or [])
        if path == "/clips.json":
            return self.send(200, LINK.clips if LINK.connected else [])
        if path == "/contrib.json":
            return self.send(200, LINK.contrib or {})
        if path == "/tiles.json":
            if LINK.profile:
                return self.send(200, LINK.profile.get("tiles") or [])
            with open(os.path.join(HERE, "tiles.json"), "rb") as f:  # before the Mac has sent any
                return self.send(200, f.read())
        with open(os.path.join(HERE, "deck.html"), "rb") as f:  # any other path: the deck
            return self.send(200, f.read(), "text/html; charset=utf-8")

    def do_POST(self):
        if self.path not in ("/tap", "/clip", "/clipdel", "/select", "/brightness", "/screensaver"):
            return self.send(404, {"ok": False})
        try:
            body = json.loads(self.rfile.read(min(4096, int(self.headers.get("Content-Length", "0") or 0))) or b"{}")
        except ValueError:
            return self.send(400, {"ok": False, "error": "bad request"})
        if self.path == "/screensaver":
            name = str(body.get("name") or "")[:200]
            with open(os.path.join(HERE, "screensaver"), "w") as f:
                f.write(name)
            return self.send(200, {"ok": True})
        if self.path == "/brightness":
            try:
                return self.send(200, BACKLIGHT.step(int(body.get("step") or 0)))
            except (OSError, ValueError) as e:
                return self.send(200, {"ok": False, "error": "brightness: %s" % e})
        if self.path in ("/clip", "/clipdel"):
            try:
                fn = LINK.clipdel if self.path == "/clipdel" else LINK.clip
                return self.send(200, fn(int(body.get("id") or 0)))
            except (TypeError, ValueError):
                return self.send(400, {"ok": False, "error": "bad clip id"})
        if self.path == "/select":
            return self.send(200, LINK.select(str(body.get("profile", ""))[:64]))
        self.send(200, LINK.tap(str(body.get("id", ""))[:64]))


# --- Chromium control over its local DevTools port ------------------------------

def current_page():
    """The kiosk page's (url, websocket path) from Chromium's DevTools port, or None.
    Chrome 69 ignores HTTP/1.0 here and keeps the connection open, so use http.client."""
    try:
        c = http.client.HTTPConnection("127.0.0.1", 2222, timeout=3)
        c.request("GET", "/json")
        pages = [p for p in json.loads(c.getresponse().read()) if p.get("type") == "page"]
        c.close()
        if not pages or "webSocketDebuggerUrl" not in pages[0]:
            return None
        return pages[0]["url"], "/" + pages[0]["webSocketDebuggerUrl"].split("/", 3)[3]
    except (OSError, ValueError, KeyError, IndexError, http.client.HTTPException):
        return None


def navigate(url):
    """Point the kiosk page at url via the DevTools protocol (127.0.0.1:2222)."""
    page = current_page()
    if not page:
        return False
    try:
        with socket.create_connection(("127.0.0.1", 2222), timeout=3) as s:
            key = base64.b64encode(os.urandom(16)).decode()
            s.sendall(("GET %s HTTP/1.1\r\nHost: 127.0.0.1:2222\r\nUpgrade: websocket\r\n"
                       "Connection: Upgrade\r\nSec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n"
                       % (page[1], key)).encode())
            if b" 101 " not in s.recv(4096):
                return False
            payload = json.dumps({"id": 1, "method": "Page.navigate", "params": {"url": url}}).encode()
            mask = os.urandom(4)
            n = len(payload)
            header = bytes([0x81]) + (bytes([0x80 | n]) if n < 126 else bytes([0x80 | 126]) + struct.pack(">H", n))
            s.sendall(header + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(payload)))
            s.recv(4096)
        return True
    except OSError as e:
        log("chromium: navigate failed", e)
        return False


def usb_host_attached():
    try:
        for d in os.listdir("/sys/class/udc"):
            with open("/sys/class/udc/%s/state" % d) as f:
                if f.read().strip() == "configured":
                    return True
    except OSError:
        pass
    return False


def screen_loop():
    """Own port 8891 and the screen only while no USB host is attached."""
    server = None
    while True:
        usb = usb_host_attached() and not FORCE_SCREEN
        if not usb and server is None:
            try:
                server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
                threading.Thread(target=server.serve_forever, daemon=True).start()
                log("screen: charger mode, serving deck on", PORT)
            except OSError as e:
                server = None
                log("screen: port busy", e)
        elif usb and server is not None:
            server.shutdown()
            server.server_close()
            server = None
            log("screen: USB host attached, handing the screen back to DeskThing")
            page = current_page()
            if page and page[0].startswith(DECK_URL):
                navigate(HOME_URL)
        if server is not None and not FORCE_SCREEN:
            # Keep the kiosk on the deck (Chromium may start late or restart).
            page = current_page()
            if page and not page[0].startswith(DECK_URL):
                ok = navigate(DECK_URL)
                log("screen: Chromium was on %s, pointed it at the deck: %s" % (page[0][:60], ok))
        time.sleep(3)


# --- Keep Bluetooth connectable, and log health -----------------------------------

def bt_loop():
    last_health = 0.0
    while True:
        # btmgmt prints nothing without a terminal, so check page scan via hciconfig.
        state = sh("hciconfig", "hci0")
        if "UP RUNNING" in state and "PSCAN" not in state:
            sh("hciconfig", "hci0", "pscan")
            log("bluetooth: page scan was off, turned it back on")
        if time.time() - last_health > 60:
            last_health = time.time()
            with open("/proc/uptime") as f:
                up = float(f.read().split()[0])
            log("health: up %.0fs, usb host %s, mac %s" % (up, usb_host_attached(), LINK.connected))
        time.sleep(10)


if __name__ == "__main__":
    log("bridge starting")
    threading.Thread(target=bt_loop, daemon=True).start()
    threading.Thread(target=screen_loop, daemon=True).start()

    def media_server():
        while True:
            try:
                MEDIA.serve()
            except OSError as e:
                log("media: server error, retrying", e)
                time.sleep(5)
    threading.Thread(target=media_server, daemon=True).start()
    threading.Thread(target=BACKLIGHT.hold, daemon=True).start()
    while True:
        try:
            LINK.serve()
        except OSError as e:
            log("bluetooth: server error, retrying", e)
            time.sleep(5)
