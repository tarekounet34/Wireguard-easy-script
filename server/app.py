"""Serveur de distribution de Wireguard Easy Script.

- Sert les fichiers du script (depuis le dépôt GitHub privé) aux machines qui
  présentent un jeton client valide : GET /raw/<ref>/<fichier>
- Reçoit le rapport quotidien de chaque machine : POST /api/report
- Console d'administration : /admin (clients, jetons, installations)

Configuration (variables d'environnement) :
  ADMIN_PASSWORD   mot de passe de la console (obligatoire)
  SECRET_KEY       clé de signature des sessions (obligatoire, longue et aléatoire)
  GITHUB_TOKEN     jeton GitHub en lecture seule sur le dépôt (obligatoire)
  GITHUB_REPO      propriétaire/dépôt (défaut : tarekounet34/Wireguard-easy-script)
  DATABASE         chemin SQLite (défaut : /data/wges.db)
  HTTPS_ONLY       1 (défaut) : cookie de session réservé à HTTPS
  LOCAL_REPO       (test) dossier du projet servi à la place de GitHub
"""

import hashlib
import hmac
import os
import re
import secrets
import sqlite3
import threading
import time
from contextlib import contextmanager
from datetime import date, datetime, timedelta

import httpx
from fastapi import FastAPI, Form, HTTPException, Request
from fastapi.responses import HTMLResponse, PlainTextResponse, RedirectResponse, Response
from fastapi.templating import Jinja2Templates
from markupsafe import Markup, escape
from starlette.middleware.sessions import SessionMiddleware


def require_env(name: str) -> str:
    value = os.environ.get(name, "")
    if not value:
        raise SystemExit(f"Variable d'environnement manquante : {name}")
    return value


ADMIN_PASSWORD = require_env("ADMIN_PASSWORD")
SECRET_KEY = require_env("SECRET_KEY")
LOCAL_REPO = os.environ.get("LOCAL_REPO", "")
GITHUB_TOKEN = os.environ.get("GITHUB_TOKEN", "") if LOCAL_REPO else require_env("GITHUB_TOKEN")
GITHUB_REPO = os.environ.get("GITHUB_REPO", "tarekounet34/Wireguard-easy-script")
DATABASE = os.environ.get("DATABASE", "/data/wges.db")
HTTPS_ONLY = os.environ.get("HTTPS_ONLY", "1") == "1"

TOKEN_PREFIX = "wges_"
ACTIVE_DAYS = 7  # une machine est « active » si elle s'est manifestée depuis 7 jours

# Seuls les fichiers du script sont servis (jamais le code du serveur ni le reste du dépôt)
ALLOWED_REF = re.compile(r"^(main|v\d+\.\d+\.\d+)$")
ALLOWED_PATH = re.compile(
    r"^(admin_menu\.sh|config_wg\.sh|version\.txt|CHANGELOG\.md|WG_EASY_VERSION|SHA256SUMS"
    r"|lib/[a-z_]+\.sh|lib_admin/[a-z_]+\.sh)$"
)

app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)
app.add_middleware(SessionMiddleware, secret_key=SECRET_KEY, same_site="strict",
                   https_only=HTTPS_ONLY, max_age=12 * 3600)
templates = Jinja2Templates(directory=os.path.join(os.path.dirname(__file__), "templates"))


##############################
#   BASE DE DONNÉES          #
##############################

SCHEMA = """
CREATE TABLE IF NOT EXISTS clients (
    id           INTEGER PRIMARY KEY,
    name         TEXT NOT NULL,
    token_hash   TEXT NOT NULL UNIQUE,
    token_hint   TEXT NOT NULL,
    notes        TEXT NOT NULL DEFAULT '',
    created_at   INTEGER NOT NULL,
    expires_at   INTEGER,
    revoked      INTEGER NOT NULL DEFAULT 0,
    last_used_at INTEGER
);
CREATE TABLE IF NOT EXISTS machines (
    id              INTEGER PRIMARY KEY,
    client_id       INTEGER NOT NULL REFERENCES clients(id) ON DELETE CASCADE,
    machine_id      TEXT NOT NULL,
    hostname        TEXT NOT NULL DEFAULT '',
    script_version  TEXT NOT NULL DEFAULT '',
    wg_easy_version TEXT NOT NULL DEFAULT '',
    accounts        INTEGER NOT NULL DEFAULT 0,
    vpn_clients     INTEGER NOT NULL DEFAULT 0,
    ip              TEXT NOT NULL DEFAULT '',
    first_seen      INTEGER NOT NULL,
    last_seen       INTEGER NOT NULL,
    UNIQUE (client_id, machine_id)
);
CREATE TABLE IF NOT EXISTS metrics (
    machine_pk    INTEGER NOT NULL REFERENCES machines(id) ON DELETE CASCADE,
    ts            INTEGER NOT NULL,
    vpn_clients   INTEGER NOT NULL,
    vpn_connected INTEGER NOT NULL,
    rx_delta      INTEGER NOT NULL,
    tx_delta      INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS metrics_machine_ts ON metrics (machine_pk, ts);
"""

# Colonnes ajoutées après la première version (bases existantes)
MIGRATIONS = {
    "machines": {"vpn_connected": "INTEGER NOT NULL DEFAULT 0", "rx_bytes": "INTEGER NOT NULL DEFAULT 0",
                 "tx_bytes": "INTEGER NOT NULL DEFAULT 0", "wg_update_result": "TEXT NOT NULL DEFAULT ''"},
    "clients": {"pinned_version": "TEXT", "wg_easy_target": "TEXT"},
}
METRICS_DAYS = 90
VERSION_RE = re.compile(r"^\d+\.\d+\.\d+$")


@contextmanager
def db():
    conn = sqlite3.connect(DATABASE)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA foreign_keys = ON")
    try:
        yield conn
        conn.commit()
    finally:
        conn.close()


@app.on_event("startup")
def init_db() -> None:
    os.makedirs(os.path.dirname(DATABASE) or ".", exist_ok=True)
    with db() as conn:
        conn.executescript(SCHEMA)
        for table, columns in MIGRATIONS.items():
            existing = {r["name"] for r in conn.execute(f"PRAGMA table_info({table})")}
            for col, decl in columns.items():
                if col not in existing:
                    conn.execute(f"ALTER TABLE {table} ADD COLUMN {col} {decl}")


def now() -> int:
    return int(time.time())


def hash_token(token: str) -> str:
    return hashlib.sha256(token.encode()).hexdigest()


def new_token() -> str:
    return TOKEN_PREFIX + secrets.token_urlsafe(32)


##############################
#   AUTHENTIFICATION CLIENT  #
##############################

def client_from_request(request: Request) -> sqlite3.Row:
    auth = request.headers.get("authorization", "")
    scheme, _, token = auth.partition(" ")
    if scheme.lower() not in ("token", "bearer") or not token.startswith(TOKEN_PREFIX):
        raise HTTPException(401, "Jeton manquant")
    with db() as conn:
        client = conn.execute("SELECT * FROM clients WHERE token_hash = ?", (hash_token(token.strip()),)).fetchone()
        if client is None:
            raise HTTPException(401, "Jeton inconnu")
        if client["revoked"]:
            raise HTTPException(403, "Jeton révoqué")
        if client["expires_at"] and client["expires_at"] < now():
            raise HTTPException(403, "Jeton expiré")
        conn.execute("UPDATE clients SET last_used_at = ? WHERE id = ?", (now(), client["id"]))
    return client


def client_ip(request: Request) -> str:
    # Derrière Caddy : X-Forwarded-For est fourni par le proxy
    forwarded = request.headers.get("x-forwarded-for", "")
    return (forwarded.split(",")[0].strip() or (request.client.host if request.client else ""))[:64]


##############################
#   DISTRIBUTION DES FICHIERS
##############################

_cache: dict = {}
_cache_lock = threading.Lock()
MAIN_TTL = 60  # secondes ; les tags sont immuables et restent en cache


def github_raw(ref: str, path: str) -> bytes:
    if LOCAL_REPO:
        # Mode test : fichiers du dossier local, quelle que soit la version demandée
        file = os.path.join(LOCAL_REPO, path)
        if not os.path.isfile(file):
            raise HTTPException(404, "Fichier introuvable")
        with open(file, "rb") as fh:
            return fh.read()
    key = (ref, path)
    with _cache_lock:
        hit = _cache.get(key)
    if hit and (ref != "main" or time.time() - hit[0] < MAIN_TTL):
        return hit[1]
    url = f"https://raw.githubusercontent.com/{GITHUB_REPO}/{ref}/{path}"
    resp = httpx.get(url, headers={"Authorization": f"token {GITHUB_TOKEN}"}, timeout=15)
    if resp.status_code == 404:
        raise HTTPException(404, "Fichier introuvable")
    if resp.status_code != 200:
        raise HTTPException(502, f"GitHub a répondu {resp.status_code}")
    with _cache_lock:
        _cache[key] = (time.time(), resp.content)
    return resp.content


@app.get("/raw/{ref}/{path:path}")
def raw_file(ref: str, path: str, request: Request):
    if not ALLOWED_REF.match(ref) or not ALLOWED_PATH.match(path):
        raise HTTPException(404, "Fichier introuvable")
    client = client_from_request(request)
    # Déploiement progressif : un client peut être figé sur une version du script
    if ref == "main" and path == "version.txt" and client["pinned_version"]:
        return Response(client["pinned_version"] + "\n", media_type="text/plain; charset=utf-8")
    # wg-easy : la version proposée aux utilisateurs suit la cible du client
    if ref == "main" and path == "WG_EASY_VERSION" and client["wg_easy_target"]:
        return Response(client["wg_easy_target"] + "\n", media_type="text/plain; charset=utf-8")
    return Response(github_raw(ref, path), media_type="text/plain; charset=utf-8")


##############################
#   RAPPORT DES MACHINES     #
##############################

def _text(value, limit: int = 64) -> str:
    return re.sub(r"[^\w.\-:]", "", str(value or ""))[:limit]


def _count(value, limit: int = 100000) -> int:
    try:
        return max(0, min(int(value), limit))
    except (TypeError, ValueError):
        return 0


def version_tuple(v: str):
    return tuple(int(x) for x in v.split(".")) if VERSION_RE.match(v or "") else (0,)


@app.post("/api/report")
async def report(request: Request):
    client = client_from_request(request)
    try:
        data = await request.json()
    except ValueError:
        raise HTTPException(400, "JSON invalide")
    machine_id = _text(data.get("machine_id"), 64)
    if len(machine_id) < 16:
        raise HTTPException(400, "machine_id invalide")
    vpn_clients = _count(data.get("vpn_clients"))
    vpn_connected = min(_count(data.get("vpn_connected")), vpn_clients)
    rx, tx = _count(data.get("rx_bytes"), 2 ** 62), _count(data.get("tx_bytes"), 2 ** 62)
    wg_version = _text(data.get("wg_easy_version"), 20)
    t = now()
    with db() as conn:
        prev = conn.execute("SELECT id, rx_bytes, tx_bytes FROM machines WHERE client_id = ? AND machine_id = ?",
                            (client["id"], machine_id)).fetchone()
        conn.execute(
            """INSERT INTO machines (client_id, machine_id, hostname, script_version, wg_easy_version, accounts,
                                     vpn_clients, vpn_connected, rx_bytes, tx_bytes, wg_update_result, ip,
                                     first_seen, last_seen)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
               ON CONFLICT (client_id, machine_id) DO UPDATE SET
                   hostname = excluded.hostname, script_version = excluded.script_version,
                   wg_easy_version = excluded.wg_easy_version, accounts = excluded.accounts,
                   vpn_clients = excluded.vpn_clients, vpn_connected = excluded.vpn_connected,
                   rx_bytes = excluded.rx_bytes, tx_bytes = excluded.tx_bytes,
                   wg_update_result = CASE WHEN excluded.wg_update_result != ''
                                           THEN excluded.wg_update_result ELSE machines.wg_update_result END,
                   ip = excluded.ip, last_seen = excluded.last_seen""",
            (client["id"], machine_id, _text(data.get("hostname")), _text(data.get("script_version"), 20),
             wg_version, _count(data.get("accounts")), vpn_clients, vpn_connected, rx, tx,
             _text(data.get("wg_update_result"), 60), client_ip(request), t, t),
        )
        machine_pk = conn.execute("SELECT id FROM machines WHERE client_id = ? AND machine_id = ?",
                                  (client["id"], machine_id)).fetchone()["id"]
        # Les compteurs WireGuard repartent de zéro au redémarrage du container
        rx_delta = rx - prev["rx_bytes"] if prev and rx >= prev["rx_bytes"] else (rx if prev else 0)
        tx_delta = tx - prev["tx_bytes"] if prev and tx >= prev["tx_bytes"] else (tx if prev else 0)
        conn.execute("INSERT INTO metrics VALUES (?, ?, ?, ?, ?, ?)",
                     (machine_pk, t, vpn_clients, vpn_connected, rx_delta, tx_delta))
        conn.execute("DELETE FROM metrics WHERE ts < ?", (t - METRICS_DAYS * 86400,))

    actions = {}
    target = client["wg_easy_target"]
    if target and wg_version and version_tuple(wg_version) < version_tuple(target):
        actions["wg_easy_update"] = target
    return {"ok": True, "client": client["name"], "actions": actions}


@app.get("/healthz")
def healthz():
    return PlainTextResponse("ok")


##############################
#   CONSOLE D'ADMINISTRATION #
##############################

def is_admin(request: Request) -> bool:
    return request.session.get("admin") is True


def admin_redirect() -> RedirectResponse:
    return RedirectResponse("/admin/login", status_code=303)


def fmt_date(ts) -> str:
    return datetime.fromtimestamp(ts).strftime("%d/%m/%Y %H:%M") if ts else "—"


def ago(ts) -> str:
    if not ts:
        return "jamais"
    delta = now() - ts
    if delta < 3600:
        return f"il y a {delta // 60} min"
    if delta < 86400:
        return f"il y a {delta // 3600} h"
    return f"il y a {delta // 86400} j"


def fmt_bytes(n) -> str:
    n = float(n or 0)
    for unit in ("o", "Ko", "Mo", "Go", "To"):
        if n < 1024 or unit == "To":
            return f"{n:.0f} {unit}" if unit == "o" else f"{n:.1f} {unit}".replace(".", ",")
        n /= 1024


def svg_bars(points, color="var(--accent)", height=110, fmt=str) -> Markup:
    """Histogramme SVG : points = [(libellé, valeur), ...]."""
    if not points:
        return Markup('<p class="muted">Pas encore de données.</p>')
    top = max(v for _, v in points) or 1
    width, gap = 720, 2
    bar = (width - gap * (len(points) - 1)) / len(points)
    parts = [f'<svg viewBox="0 0 {width} {height + 18}" class="chart" role="img">']
    for i, (label, value) in enumerate(points):
        h = round(value / top * height, 1)
        x = round(i * (bar + gap), 1)
        parts.append(f'<rect x="{x}" y="{height - h}" width="{max(bar, 1):.1f}" height="{h}" fill="{color}" rx="1">'
                     f'<title>{escape(label)} : {escape(fmt(value))}</title></rect>')
    parts.append(f'<text x="0" y="{height + 14}" class="axis">{escape(points[0][0])}</text>')
    parts.append(f'<text x="{width}" y="{height + 14}" class="axis" text-anchor="end">{escape(points[-1][0])}</text>')
    parts.append(f'<text x="{width}" y="10" class="axis" text-anchor="end">max {escape(fmt(top))}</text>')
    parts.append("</svg>")
    return Markup("".join(parts))


templates.env.filters["bytes"] = fmt_bytes
templates.env.filters["date"] = fmt_date
templates.env.filters["ago"] = ago
templates.env.globals["now"] = now
templates.env.globals["ACTIVE_SECONDS"] = ACTIVE_DAYS * 86400


def client_status(c) -> str:
    if c["revoked"]:
        return "révoqué"
    if c["expires_at"] and c["expires_at"] < now():
        return "expiré"
    return "actif"


templates.env.globals["client_status"] = client_status


def render(request: Request, name: str, **ctx):
    ctx["csrf"] = request.session.setdefault("csrf", secrets.token_urlsafe(24))
    return templates.TemplateResponse(request, name, ctx)


def check_csrf(request: Request, token: str) -> None:
    if not is_admin(request):
        raise HTTPException(303, headers={"Location": "/admin/login"})
    if not hmac.compare_digest(token or "", request.session.get("csrf", "")):
        raise HTTPException(400, "Formulaire expiré, rechargez la page")


@app.get("/", include_in_schema=False)
def root():
    return RedirectResponse("/admin", status_code=303)


@app.get("/admin/login", response_class=HTMLResponse)
def login_page(request: Request):
    return render(request, "login.html", error=None)


@app.post("/admin/login")
def login(request: Request, password: str = Form(...)):
    if hmac.compare_digest(password.encode(), ADMIN_PASSWORD.encode()):
        request.session.clear()
        request.session["admin"] = True
        return RedirectResponse("/admin", status_code=303)
    time.sleep(1.5)  # freine les essais de mot de passe
    return render(request, "login.html", error="Mot de passe incorrect")


@app.post("/admin/logout")
def logout(request: Request):
    request.session.clear()
    return admin_redirect()


STATS_SQL = """
SELECT c.*,
       COUNT(m.id)                                              AS machines,
       COALESCE(SUM(CASE WHEN m.last_seen >= :active THEN 1 END), 0) AS machines_active,
       COALESCE(SUM(m.accounts), 0)                             AS accounts,
       COALESCE(SUM(m.vpn_clients), 0)                          AS vpn_clients,
       COALESCE(SUM(CASE WHEN m.last_seen >= :fresh THEN m.vpn_connected END), 0) AS vpn_connected,
       COALESCE((SELECT SUM(x.rx_delta + x.tx_delta) FROM metrics x JOIN machines y ON y.id = x.machine_pk
                 WHERE y.client_id = c.id AND x.ts >= :month), 0)  AS traffic_30d,
       MAX(m.last_seen)                                         AS last_report
FROM clients c LEFT JOIN machines m ON m.client_id = c.id
{where}
GROUP BY c.id ORDER BY c.name COLLATE NOCASE
"""


def stats_params(**extra):
    t = now()
    return {"active": t - ACTIVE_DAYS * 86400, "fresh": t - 1800, "month": t - 30 * 86400, **extra}


def client_charts(conn, client_id: int):
    """Connectés par heure (7 jours) et trafic par jour (30 jours)."""
    t = now()
    rows = conn.execute(
        """SELECT x.machine_pk, x.ts / 3600 AS h, MAX(x.vpn_connected) AS c
           FROM metrics x JOIN machines m ON m.id = x.machine_pk
           WHERE m.client_id = ? AND x.ts >= ? GROUP BY x.machine_pk, h""", (client_id, t - 7 * 86400)).fetchall()
    per_hour = {}
    for r in rows:
        per_hour[r["h"]] = per_hour.get(r["h"], 0) + r["c"]
    first_h = (t - 7 * 86400) // 3600 + 1
    hours = [(datetime.fromtimestamp(h * 3600).strftime("%d/%m %Hh"), per_hour.get(h, 0))
             for h in range(first_h, t // 3600 + 1)] if per_hour else []

    rows = conn.execute(
        """SELECT x.ts, x.rx_delta + x.tx_delta AS b FROM metrics x JOIN machines m ON m.id = x.machine_pk
           WHERE m.client_id = ? AND x.ts >= ?""", (client_id, t - 30 * 86400)).fetchall()
    per_day = {}
    for r in rows:
        d = date.fromtimestamp(r["ts"])
        per_day[d] = per_day.get(d, 0) + r["b"]
    today = date.today()
    days = [((today - timedelta(days=i)).strftime("%d/%m"), per_day.get(today - timedelta(days=i), 0))
            for i in range(29, -1, -1)] if per_day else []
    return svg_bars(hours), svg_bars(days, color="var(--ok)", fmt=fmt_bytes)


def latest_versions():
    """Dernières versions publiées sur main (script, wg-easy) ; vide si GitHub est injoignable."""
    out = {}
    for key, path in (("script", "version.txt"), ("wg_easy", "WG_EASY_VERSION")):
        try:
            out[key] = github_raw("main", path).decode().strip()
        except Exception:  # noqa: BLE001 - affichage seulement
            out[key] = ""
    return out


@app.get("/admin", response_class=HTMLResponse)
def dashboard(request: Request):
    if not is_admin(request):
        return admin_redirect()
    with db() as conn:
        clients = conn.execute(STATS_SQL.format(where=""), stats_params()).fetchall()
    totals = {k: sum(c[k] for c in clients)
              for k in ("machines", "machines_active", "accounts", "vpn_clients", "vpn_connected", "traffic_30d")}
    return render(request, "dashboard.html", clients=clients, totals=totals)


@app.post("/admin/clients")
def create_client(request: Request, csrf: str = Form(""), name: str = Form(...),
                  days: int = Form(0), notes: str = Form("")):
    check_csrf(request, csrf)
    name = name.strip()[:80]
    if not name:
        raise HTTPException(400, "Nom obligatoire")
    token = new_token()
    expires = now() + days * 86400 if days > 0 else None
    with db() as conn:
        cur = conn.execute(
            "INSERT INTO clients (name, token_hash, token_hint, notes, created_at, expires_at) VALUES (?, ?, ?, ?, ?, ?)",
            (name, hash_token(token), token[-6:], notes.strip()[:500], now(), expires),
        )
        client_id = cur.lastrowid
    request.session["new_token"] = token  # affiché une seule fois
    return RedirectResponse(f"/admin/clients/{client_id}", status_code=303)


def get_client(conn, client_id: int):
    row = conn.execute(STATS_SQL.format(where="WHERE c.id = :id"), stats_params(id=client_id)).fetchone()
    if row is None:
        raise HTTPException(404, "Client introuvable")
    return row


@app.get("/admin/clients/{client_id}", response_class=HTMLResponse)
def client_page(request: Request, client_id: int):
    if not is_admin(request):
        return admin_redirect()
    with db() as conn:
        client = get_client(conn, client_id)
        machines = conn.execute("SELECT * FROM machines WHERE client_id = ? ORDER BY last_seen DESC",
                                (client_id,)).fetchall()
        chart_connected, chart_traffic = client_charts(conn, client_id)
    new_token_value = request.session.pop("new_token", None)
    return render(request, "client.html", client=client, machines=machines, new_token=new_token_value,
                  server=str(request.base_url).rstrip("/"), chart_connected=chart_connected,
                  chart_traffic=chart_traffic, latest=latest_versions(), fresh=now() - 1800,
                  version_tuple=version_tuple)


@app.post("/admin/clients/{client_id}/{action}")
def client_action(request: Request, client_id: int, action: str, csrf: str = Form(""),
                  notes: str = Form(""), name: str = Form(""), days: int = Form(0), version: str = Form("")):
    check_csrf(request, csrf)
    with db() as conn:
        get_client(conn, client_id)
        if action == "revoke":
            conn.execute("UPDATE clients SET revoked = 1 WHERE id = ?", (client_id,))
        elif action == "activate":
            conn.execute("UPDATE clients SET revoked = 0 WHERE id = ?", (client_id,))
        elif action == "regenerate":
            token = new_token()
            conn.execute("UPDATE clients SET token_hash = ?, token_hint = ?, revoked = 0 WHERE id = ?",
                         (hash_token(token), token[-6:], client_id))
            request.session["new_token"] = token
        elif action == "edit":
            expires = now() + days * 86400 if days > 0 else None
            conn.execute("UPDATE clients SET name = ?, notes = ?, expires_at = ? WHERE id = ?",
                         (name.strip()[:80] or "Sans nom", notes.strip()[:500], expires, client_id))
        elif action in ("pin", "wg_target"):
            version = version.strip().lstrip("v")
            if version and not VERSION_RE.match(version):
                raise HTTPException(400, "Version invalide (format X.Y.Z)")
            column = "pinned_version" if action == "pin" else "wg_easy_target"
            conn.execute(f"UPDATE clients SET {column} = ? WHERE id = ?", (version or None, client_id))
            if action == "wg_target":
                conn.execute("UPDATE machines SET wg_update_result = '' WHERE client_id = ?", (client_id,))
        elif action == "delete":
            conn.execute("DELETE FROM clients WHERE id = ?", (client_id,))
            return RedirectResponse("/admin", status_code=303)
        else:
            raise HTTPException(404)
    return RedirectResponse(f"/admin/clients/{client_id}", status_code=303)


@app.post("/admin/machines/{machine_id}/delete")
def delete_machine(request: Request, machine_id: int, csrf: str = Form("")):
    check_csrf(request, csrf)
    with db() as conn:
        row = conn.execute("SELECT client_id FROM machines WHERE id = ?", (machine_id,)).fetchone()
        if row is None:
            raise HTTPException(404)
        conn.execute("DELETE FROM machines WHERE id = ?", (machine_id,))
    return RedirectResponse(f"/admin/clients/{row['client_id']}", status_code=303)
