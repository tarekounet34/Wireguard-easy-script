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
from datetime import datetime

import httpx
from fastapi import FastAPI, Form, HTTPException, Request
from fastapi.responses import HTMLResponse, PlainTextResponse, RedirectResponse, Response
from fastapi.templating import Jinja2Templates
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
"""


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
    client_from_request(request)
    return Response(github_raw(ref, path), media_type="text/plain; charset=utf-8")


##############################
#   RAPPORT DES MACHINES     #
##############################

def _text(value, limit: int = 64) -> str:
    return re.sub(r"[^\w.\-:]", "", str(value or ""))[:limit]


def _count(value) -> int:
    try:
        return max(0, min(int(value), 100000))
    except (TypeError, ValueError):
        return 0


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
    values = (
        _text(data.get("hostname")), _text(data.get("script_version"), 20),
        _text(data.get("wg_easy_version"), 20), _count(data.get("accounts")),
        _count(data.get("vpn_clients")), client_ip(request),
    )
    with db() as conn:
        conn.execute(
            """INSERT INTO machines (client_id, machine_id, hostname, script_version, wg_easy_version,
                                     accounts, vpn_clients, ip, first_seen, last_seen)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
               ON CONFLICT (client_id, machine_id) DO UPDATE SET
                   hostname = excluded.hostname, script_version = excluded.script_version,
                   wg_easy_version = excluded.wg_easy_version, accounts = excluded.accounts,
                   vpn_clients = excluded.vpn_clients, ip = excluded.ip, last_seen = excluded.last_seen""",
            (client["id"], machine_id, *values, now(), now()),
        )
    return {"ok": True, "client": client["name"]}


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
       MAX(m.last_seen)                                         AS last_report
FROM clients c LEFT JOIN machines m ON m.client_id = c.id
{where}
GROUP BY c.id ORDER BY c.name COLLATE NOCASE
"""


@app.get("/admin", response_class=HTMLResponse)
def dashboard(request: Request):
    if not is_admin(request):
        return admin_redirect()
    with db() as conn:
        clients = conn.execute(STATS_SQL.format(where=""), {"active": now() - ACTIVE_DAYS * 86400}).fetchall()
    totals = {k: sum(c[k] for c in clients) for k in ("machines", "machines_active", "accounts", "vpn_clients")}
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
    row = conn.execute(STATS_SQL.format(where="WHERE c.id = :id"),
                       {"active": now() - ACTIVE_DAYS * 86400, "id": client_id}).fetchone()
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
    new_token_value = request.session.pop("new_token", None)
    return render(request, "client.html", client=client, machines=machines, new_token=new_token_value,
                  server=str(request.base_url).rstrip("/"))


@app.post("/admin/clients/{client_id}/{action}")
def client_action(request: Request, client_id: int, action: str, csrf: str = Form(""),
                  notes: str = Form(""), name: str = Form(""), days: int = Form(0)):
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
