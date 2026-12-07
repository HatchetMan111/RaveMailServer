#!/usr/bin/env python3
"""Rave Control – kleine Status-/Verwaltungs-API für einen Rave-LXC.

Läuft im Container neben Rave (systemd, nicht als root). Bewusst nur
Python-Standardbibliothek: kein pip, kein venv, kein Node – das Frontend
liegt gebaut in /opt/rave-control/web.

Konfiguration über /etc/rave-control/control.env (EnvironmentFile):
  RAVE_CONTROL_PORT   Port, auf dem dieses Dashboard lauscht (Default 3002)
  RAVE_PORT           Port von Rave (Default 3001)
  RAVE_CONTROL_TOKEN_FILE  Datei mit dem Bearer-Token (Default /etc/rave-control/token)
  RAVE_VERSION        gepinnte Rave-Version (nur Anzeige)

Sicherheit: alles außer /api/health verlangt den Token. Der Token steht in der
Installations-Zusammenfassung und in /etc/rave-control/token (root:ravecontrol,
0600) – er wird nie an den Browser ausgeliefert, sondern nur serverseitig
verglichen.
"""

from __future__ import annotations

import hmac
import json
import os
import re
import shutil
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import unquote, urlparse

WEB_ROOT = Path("/opt/rave-control/web")
RAVE_ADMIN = "/usr/sbin/rave-admin"
SERVICE_UNITS = ("rave", "dovecot", "tika", "rave-control")
LOGIN_RE = re.compile(r"^[a-z0-9][a-z0-9._%+-]*@[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$")

CONTROL_PORT = int(os.environ.get("RAVE_CONTROL_PORT", "3002"))
RAVE_PORT = int(os.environ.get("RAVE_PORT", "3001"))
TOKEN_FILE = Path(os.environ.get("RAVE_CONTROL_TOKEN_FILE", "/etc/rave-control/token"))
RAVE_VERSION = os.environ.get("RAVE_VERSION", "")
TIKA_ENABLED = os.environ.get("RAVE_TIKA", "1") == "1"
PUBLIC_DOMAIN = os.environ.get("RAVE_PUBLIC_DOMAIN", "")
HTTPS_MODE = os.environ.get("RAVE_HTTPS_MODE", "none")

# Befehle, die das Dashboard auslösen darf. Alles andere wird nicht ausgeführt
# (keine freie Kommandozeile aus dem Browser).
SUDO = ["sudo", "-n", "--"]
ALLOWED_ACTIONS = {
    "restart-rave": (SUDO + ["systemctl", "restart", "rave"], "Rave neu gestartet"),
    "restart-dovecot": (SUDO + ["systemctl", "restart", "dovecot"], "Dovecot neu gestartet"),
    "restart-tika": (SUDO + ["systemctl", "restart", "tika"], "Tika neu gestartet"),
    "rave-update": (SUDO + [RAVE_ADMIN, "update"], "Rave-Update ausgeführt"),
}


_CACHE: dict[str, tuple[float, object]] = {}
CACHE_TTL = float(os.environ.get("RAVE_CONTROL_CACHE_TTL", "30"))


def cached(key: str, fn, ttl: float = CACHE_TTL):
    """Wert für ttl Sekunden zwischenspeichern (teure rave-admin-Aufrufe)."""
    now = time.monotonic()
    hit = _CACHE.get(key)
    if hit and now - hit[0] < ttl:
        return hit[1]
    value = fn()
    _CACHE[key] = (now, value)
    return value


def invalidate_cache() -> None:
    _CACHE.clear()


def read_token() -> str:
    try:
        return TOKEN_FILE.read_text(encoding="utf-8").strip()
    except OSError:
        return ""


def run(cmd: list[str], timeout: int = 30) -> tuple[int, str, str]:
    """Befehl ohne Shell ausführen; Ausgabe immer zurückgeben (Fehlerkette)."""
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, check=False, cwd="/")
        return p.returncode, p.stdout.strip(), p.stderr.strip()
    except FileNotFoundError:
        return 127, "", f"Befehl nicht gefunden: {cmd[0]}"
    except subprocess.TimeoutExpired:
        return 124, "", f"Zeitüberschreitung nach {timeout}s: {' '.join(cmd)}"


def systemd_states(units: list[str]) -> list[dict]:
    """Alle Units in wenigen systemctl-Aufrufen (je Unit wäre ~0,7 s)."""
    # `systemctl show -p Id -p Description -p ActiveState --value` gibt je Unit
    # Id, Description, ActiveState aus, durch Leerzeilen getrennt.
    _, props, _ = run(["systemctl", "show"] + units +
                      ["-p", "Id", "-p", "Description", "-p", "ActiveState", "--value"], timeout=10)
    meta: dict[str, dict] = {}
    block: list[str] = []
    for line in props.splitlines() + [""]:
        if line.strip():
            block.append(line.strip())
            continue
        if len(block) >= 3:
            meta[block[0]] = {"description": block[1], "state": block[2]}
        block = []
    enabled_out = run(["systemctl", "is-enabled"] + units, timeout=8)[1]
    enabled_states = enabled_out.splitlines() if enabled_out else []
    result = []
    for idx, unit in enumerate(units):
        name = unit if unit.endswith(".service") else unit + ".service"
        info = meta.get(name, {})
        enabled = enabled_states[idx].strip() if idx < len(enabled_states) else ""
        result.append({
            "unit": unit,
            "active": info.get("state") == "active",
            "state": info.get("state") or ("active" if enabled else "unknown"),
            "enabled": enabled in ("enabled", "enabled-runtime", "static"),
            "since": "",
            "description": info.get("description", ""),
        })
    return result


def rave_health() -> dict:
    url = f"http://127.0.0.1:{RAVE_PORT}/api/health"
    try:
        with urllib.request.urlopen(url, timeout=4) as r:
            body = json.loads(r.read().decode("utf-8"))
        return {"ok": body.get("status") == "ok", "raw": body, "url": url}
    except (urllib.error.URLError, OSError, ValueError) as e:
        return {"ok": False, "error": str(e), "url": url}


def rave_version_installed() -> str:
    try:
        target = Path("/opt/rave/current").resolve()
        return target.name
    except OSError:
        return RAVE_VERSION


def users() -> list[dict]:
    """rave-admin list parst (LOGIN MAIL RAVE HOME), tolerant gegenüber Spalten."""
    return cached("users", _users_uncached)


def _users_uncached() -> list[dict]:
    code, out, err = run(SUDO + [RAVE_ADMIN, "list"], timeout=20)
    result: list[dict] = []
    if code != 0:
        return result
    for line in out.splitlines()[1:]:
        parts = line.split()
        if len(parts) < 4 or not LOGIN_RE.match(parts[0].lower()):
            continue
        result.append({"login": parts[0], "mail": parts[1], "rave": parts[2], "home": parts[3]})
    return result


def admins() -> list[str]:
    """Administratoren; eigener rave-admin-Aufruf (~1,9 s), deshalb gecacht."""
    return cached("admins", _admins_uncached)


def _admins_uncached() -> list[str]:
    # `rave-admin admin` ohne Argument gibt die Logins aus – je nach Version
    # blank ("anna@…") oder mit "Administrators: a, b". Beides akzeptieren.
    code, out, _ = run(SUDO + [RAVE_ADMIN, "admin"], timeout=15)
    if code != 0:
        return []
    found: list[str] = []
    for line in out.splitlines():
        text = line.split(":", 1)[1] if ":" in line else line
        for part in re.split(r"[,\s]+", text):
            part = part.strip()
            if LOGIN_RE.match(part) and part not in found:
                found.append(part)
    return found


def disk() -> dict:
    def du(path: str) -> str:
        # du -sb: schnell (kein Datei-für-Datei-Stat aus Python) und in Bytes.
        code, out, _ = run(["du", "-sb", path], timeout=20)
        if code != 0 or not out:
            return "-"
        try:
            return human(int(out.split()[0]))
        except (ValueError, IndexError):
            return "-"

    try:
        usage = shutil.disk_usage("/")
        root = {"total": human(usage.total), "used": human(usage.used), "free": human(usage.free),
                "percent": round(usage.used / usage.total * 100) if usage.total else 0}
    except OSError:
        root = {}
    return {"root": root, "mail": du("/srv/vmail"), "data": du("/var/lib/rave")}


def human(n: int) -> str:
    for unit in ("B", "K", "M", "G", "T"):
        if n < 1024 or unit == "T":
            return f"{n:.0f}{unit}" if unit == "B" else f"{n:.1f}{unit}"
        n /= 1024
    return f"{n:.1f}T"


def overview() -> dict:
    # rave-admin list/admin und die systemctl-Abfragen laufen parallel: sonst
    # summiert sich das auf >6 s (list allein braucht ~2,4 s, es ruft du auf).
    units = [u for u in SERVICE_UNITS if u != "tika" or TIKA_ENABLED]
    with ThreadPoolExecutor(max_workers=6) as pool:
        services_f = pool.submit(systemd_states, units)
        health_f = pool.submit(rave_health)
        users_f = pool.submit(users)
        admins_f = pool.submit(admins)
        disk_f = pool.submit(disk)
        services = services_f.result()
        health = health_f.result()
        user_list = users_f.result()
        admin_list = admins_f.result()
        disk_info = disk_f.result()
    return {
        "app": "Rave",
        "installed_version": rave_version_installed(),
        "pinned_version": RAVE_VERSION,
        "services": services,
        "health": health,
        "domain": PUBLIC_DOMAIN,
        "https_mode": HTTPS_MODE,
        "users": user_list,
        "admins": admin_list,
        "disk": disk_info,
        "tika": TIKA_ENABLED,
        "rave_port": RAVE_PORT,
    }


class Handler(BaseHTTPRequestHandler):
    server_version = "RaveControl/1.0"
    token = ""

    # ── Antworten ──────────────────────────────────────────────────────────
    def _send(self, code: int, body: bytes, ctype: str = "application/json; charset=utf-8") -> None:
        try:
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Referrer-Policy", "no-referrer")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            # Client ist gegangen (Tab zu, Reload) – kein Traceback ins Log.
            return

    def _json(self, code: int, data: object) -> None:
        self._send(code, json.dumps(data, ensure_ascii=False).encode("utf-8"))

    def _authorized(self) -> bool:
        header = self.headers.get("Authorization", "")
        supplied = header[7:] if header.startswith("Bearer ") else ""
        if not supplied:
            supplied = self.headers.get("X-Rave-Token", "")
        return bool(self.token) and hmac.compare_digest(supplied, self.token)

    def log_message(self, fmt: str, *args: object) -> None:  # ruhiger als der Default
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))

    def _static(self, path: str) -> None:
        # Erst dekodieren, dann prüfen: %2e%2e/ muss genauso scheitern wie ../.
        rel = unquote(path).lstrip("/") or "index.html"
        # Pfad-Traversal hart abweisen (nicht auf den SPA-Fallback durchfallen
        # lassen: sonst liefert /../etc/passwd die index.html mit HTTP 200).
        parts = [p for p in rel.split("/") if p not in ("", ".")]
        if any(p == ".." or p.startswith(".") for p in parts) or "\\" in rel:
            self._send(400, b"bad path", "text/plain; charset=utf-8")
            return
        root = WEB_ROOT.resolve()
        target = (root / Path(*parts)).resolve()
        if root not in target.parents and target != root:
            self._send(400, b"bad path", "text/plain; charset=utf-8")
            return
        if not target.is_file():
            # SPA-Fallback nur für Navigationspfade ohne Dateiendung.
            if target.suffix:
                self._send(404, b"not found", "text/plain; charset=utf-8")
                return
            target = root / "index.html"
            if not target.is_file():
                self._send(404, b"web root missing", "text/plain; charset=utf-8")
                return

        ctype = {
            ".html": "text/html; charset=utf-8",
            ".js": "text/javascript; charset=utf-8",
            ".css": "text/css; charset=utf-8",
            ".svg": "image/svg+xml",
            ".png": "image/png",
            ".webmanifest": "application/manifest+json",
            ".ico": "image/x-icon",
        }.get(target.suffix, "application/octet-stream")
        self._send(200, target.read_bytes(), ctype)

    # ── HTTP ───────────────────────────────────────────────────────────────
    def do_GET(self) -> None:  # noqa: N802 (http.server-Konvention)
        path = urlparse(self.path).path
        if path == "/api/health":
            self._json(200, {"status": "ok"})
            return
        if not path.startswith("/api/"):
            self._static(path)
            return
        if not self._authorized():
            self._json(401, {"error": "Token fehlt oder falsch", "hinweis": "Token aus der Installations-Zusammenfassung (oder /etc/rave-control/token) eintragen."})
            return
        if path == "/api/overview":
            self._json(200, overview())
        elif path == "/api/users":
            self._json(200, {"users": users(), "admins": admins()})
        elif path == "/api/logs":
            query = urlparse(self.path).query
            match = re.search(r"(?:^|&)unit=([^&]*)", query)
            unit = match.group(1) if match else "rave"
            unit = unit if re.fullmatch(r"[a-z0-9-]+", unit) and unit in SERVICE_UNITS + ("rave-mailhomes",) else "rave"
            code, out, err = run(SUDO + ["journalctl", "-u", unit, "-n", "150", "--no-pager", "-o", "short-iso"], timeout=15)
            self._json(200, {"unit": unit, "lines": out.splitlines() if code == 0 else [err.splitlines()[-1] if err else ""], "exit": code})
        else:
            self._json(404, {"error": "unbekannter Endpunkt"})

    def do_POST(self) -> None:  # noqa: N802
        path = urlparse(self.path).path
        if not path.startswith("/api/"):
            self._send(405, b"method not allowed", "text/plain; charset=utf-8")
            return
        if not self._authorized():
            self._json(401, {"error": "Token fehlt oder falsch"})
            return
        try:
            length = min(int(self.headers.get("Content-Length") or 0), 64 * 1024)
        except ValueError:
            length = 0
        raw = self.rfile.read(length) if length else b""
        try:
            data = json.loads(raw) if raw else {}
        except ValueError:
            self._json(400, {"error": "Body ist kein JSON"})
            return

        if path == "/api/action":
            name = str(data.get("action", ""))
            if name not in ALLOWED_ACTIONS:
                self._json(400, {"error": f"unbekannte Aktion: {name}", "erlaubt": sorted(ALLOWED_ACTIONS)})
                return
            cmd, label = ALLOWED_ACTIONS[name]
            code, out, err = run(cmd, timeout=180)
            invalidate_cache()
            self._json(200 if code == 0 else 500,
                       {"action": name, "label": label, "exit": code, "stdout": out[-4000:], "stderr": err[-4000:]})
        elif path == "/api/users":
            login = str(data.get("login", "")).strip().lower()
            if not LOGIN_RE.match(login):
                self._json(400, {"error": "E-Mail-Adresse erwartet (z. B. anna@example.com)"})
                return
            password = str(data.get("password", ""))
            if len(password) < 10:
                self._json(400, {"error": "Passwort mit mindestens 10 Zeichen"})
                return
            if ":" in password or "\n" in password:
                self._json(400, {"error": "Passwort darf ':' und Zeilenumbruch nicht enthalten"})
                return
            make_admin = bool(data.get("admin", False))
            # Das Passwort geht über stdin, nicht auf die Kommandozeile.
            try:
                p = subprocess.run(SUDO + [RAVE_ADMIN, "adduser", "--password-stdin", "--no-restart"]
                                   + (["--admin"] if make_admin else []) + [login],
                                   input=password + "\n", capture_output=True, text=True, timeout=60, check=False)
                code, out, err = p.returncode, p.stdout.strip(), p.stderr.strip()
            except (FileNotFoundError, subprocess.TimeoutExpired) as e:
                code, out, err = 1, "", str(e)
            if code == 0:
                invalidate_cache()
                # rave-admin wurde mit --no-restart aufgerufen; der neue Benutzer
                # braucht aber keinen Neustart – die Benutzerliste wird gelesen.
                run(SUDO + ["systemctl", "restart", "rave"], timeout=60)
            self._json(200 if code == 0 else 400,
                       {"login": login, "admin": make_admin, "exit": code, "stdout": out[-2000:], "stderr": err[-2000:]})
        else:
            self._json(404, {"error": "unbekannter Endpunkt"})


def main() -> int:
    token = read_token()
    if not token:
        print(f"Rave Control: Token-Datei {TOKEN_FILE} fehlt oder ist leer", file=sys.stderr)
        return 1
    Handler.token = token
    if not (WEB_ROOT / "index.html").is_file():
        print(f"Rave Control: kein Frontend unter {WEB_ROOT}/index.html", file=sys.stderr)
        return 1
    server = ThreadingHTTPServer(("0.0.0.0", CONTROL_PORT), Handler)
    server.daemon_threads = True
    print(f"Rave Control hört auf 0.0.0.0:{CONTROL_PORT} (Rave: 127.0.0.1:{RAVE_PORT})", file=sys.stderr)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        return 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
