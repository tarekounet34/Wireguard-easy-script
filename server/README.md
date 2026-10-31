# Serveur de distribution et console clients

Sert le script aux machines de vos clients et vous montre qui l'utilise.

```
Machine client ──(jeton client wges_…)──▶ ce serveur ──(votre jeton GitHub)──▶ dépôt privé
```

- **Un jeton par client** : création, expiration, révocation, régénération.
- **Par client** : nombre de machines (actives sur 7 jours), de comptes WireGuard
  et de clients VPN, avec le détail de chaque machine (versions, dernier rapport).
- Votre jeton GitHub reste sur le serveur : les clients n'accèdent ni à GitHub
  ni aux fichiers hors du script (code du serveur, CI, outils de release).
- Les jetons clients ne sont stockés que sous forme d'empreinte SHA-256.

## Installation

Il faut une machine joignable depuis Internet (VPS ou box avec redirection des
ports 80 et 443), Docker, et un nom de domaine qui pointe vers elle.

```bash
git clone https://github.com/tarekounet34/Wireguard-easy-script.git   # ou copiez le dossier server/
cd Wireguard-easy-script/server
cp .env.example .env
nano .env          # DOMAIN, ADMIN_PASSWORD, SECRET_KEY, GITHUB_TOKEN
docker compose up -d --build
```

Caddy obtient le certificat HTTPS automatiquement. La console est sur
`https://votre-domaine/admin`.

`SECRET_KEY` se génère avec :

```bash
python3 -c "import secrets; print(secrets.token_urlsafe(48))"
```

## Tester en local

Sans domaine, sans HTTPS et sans GitHub : le serveur sert les fichiers de votre
dossier de projet (y compris des modifications non publiées).

```bash
cd server
docker compose -f docker-compose.local.yml up --build
```

Console : <http://localhost:8765/admin> (mot de passe : `test`). Créez un client,
puis sur la VM de test (en root) :

```bash
export WG_DIST_URL=http://IP_DU_PC:8765 WG_GITHUB_TOKEN=wges_...
curl -fsSLO -H "Authorization: token $WG_GITHUB_TOKEN" $WG_DIST_URL/raw/main/admin_menu.sh
bash admin_menu.sh
```

Windows doit autoriser le port 8765 en entrée (pare-feu Windows).

## Ajouter un client

1. Console → **Nouveau client** : nom, durée de validité.
2. Le jeton s'affiche **une seule fois**, avec la commande d'installation à lancer
   sur la machine du client.
3. Sur une machine déjà installée : `admin_menu.sh` → **Système → Accès aux mises
   à jour** → saisir l'adresse du serveur puis le jeton.

Pour que toutes les nouvelles installations utilisent ce serveur sans saisie,
mettez son adresse dans `DEFAULT_DIST_URL` en tête de `admin_menu.sh` et de
`config_wg.sh`, puis publiez une version.

## Déployer les mises à jour

Les machines interrogent la console **toutes les 15 minutes** (timer systemd
`wireguard-easy-report`). Aucune connexion entrante n'est nécessaire chez le
client : une consigne s'applique au plus tard 15 minutes après.

- **Script** : chaque machine installe la dernière version publiée. Pour un
  déploiement progressif, **figez** un client sur une version (fiche client →
  Mises à jour), publiez, testez sur un client pilote, puis défigez les autres.
- **wg-easy** : fiche client → **Déployer** une version. Chaque machine
  sauvegarde ses clients VPN, met à jour le container, et revient à l'ancienne
  version en cas d'échec. La colonne « Déploiement » suit chaque machine
  (en attente, à jour, échec).

## Ce que les machines envoient

Toutes les 15 minutes et à chaque ouverture du menu admin :

| Champ | Contenu |
|---|---|
| `machine_id` | empreinte de `/etc/machine-id` (anonyme, stable) |
| `hostname` | nom de la machine |
| `script_version`, `wg_easy_version` | versions installées |
| `accounts` | comptes ayant le gestionnaire WireGuard |
| `vpn_clients`, `vpn_connected` | clients VPN configurés / connectés (poignée de main < 3 min) |
| `rx_bytes`, `tx_bytes` | trafic WireGuard total (compteurs du container) |

Seuls des totaux sont envoyés : aucun nom d'appareil, aucune clé, aucune IP
d'utilisateur VPN. L'adresse IP de la machine est enregistrée. L'historique
(graphiques) est conservé 90 jours.

## Sauvegarde

Toutes les données sont dans le volume Docker `data` (fichier SQLite) :

```bash
docker compose exec app python -c "import sqlite3; sqlite3.connect('/data/wges.db').backup(sqlite3.connect('/data/backup.db'))"
docker compose cp app:/data/backup.db ./wges-backup-$(date +%F).db
```
