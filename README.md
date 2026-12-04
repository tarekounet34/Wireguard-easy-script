# Wireguard Easy Script

Menus en mode texte (whiptail) pour installer et administrer un serveur VPN
[wg-easy](https://github.com/wg-easy/wg-easy) sous Debian, sans taper de commandes.

Le projet contient deux outils :

| Script | Lancé par | Rôle |
|---|---|---|
| `admin_menu.sh` | root | Administration de la machine : utilisateurs, Docker, réseau, SSH, pare-feu, mises à jour, alimentation |
| `config_wg.sh` | l'utilisateur WireGuard | Gestion du service wg-easy : installation, démarrage, mise à jour, ports, journaux, sauvegardes |

Le serveur de distribution et sa console clients (`WG_DIST_URL`) ont leur propre
dépôt : [Wireguard-easy-console](https://github.com/tarekounet34/Wireguard-easy-console).

## Installation

Sur une Debian (12 ou 13), en root.

### Avec la console de votre prestataire (recommandé)

Votre prestataire vous fournit l'adresse de sa console et un **jeton client** (`wges_…`).
La console vous envoie les mises à jour au bon moment (version validée, fenêtre de
maintenance), reçoit l'état de la machine et ses sauvegardes, et permet le support à distance.

```bash
apt-get install -y curl
mkdir -p /opt/wireguard-easy-script && cd /opt/wireguard-easy-script
read -rs -p "Jeton client : " WG_GITHUB_TOKEN && export WG_GITHUB_TOKEN && echo
export WG_DIST_URL=https://console.exemple.fr       # adresse fournie par le prestataire
curl -fsSLO -K <(printf 'header = "Authorization: token %s"\n' "$WG_GITHUB_TOKEN") \
  "$WG_DIST_URL/raw/main/admin_menu.sh"
bash admin_menu.sh
```

Le jeton n'apparaît nulle part en clair : `read -s` ne l'affiche pas et ne le
garde pas dans l'historique, et `curl -K` le lit par un descripteur au lieu de la
ligne de commande (invisible avec `ps`). La variable s'appelle `WG_GITHUB_TOKEN`
pour des raisons historiques : elle porte le jeton client.

L'adresse et le jeton sont enregistrés dans `/etc/wireguard-easy-script/` (lisible
par root seulement), puis copiés chez chaque utilisateur qui reçoit le gestionnaire
WireGuard. Ils se changent dans **Système → Accès aux mises à jour**.

### Directement depuis GitHub

Sans console : le dépôt est public, aucun jeton n'est nécessaire. Les mises à jour
arrivent dès leur publication, sans rapport ni support à distance.

```bash
apt-get install -y curl
mkdir -p /opt/wireguard-easy-script && cd /opt/wireguard-easy-script
curl -fsSLO https://raw.githubusercontent.com/tarekounet34/Wireguard-easy-script/main/admin_menu.sh
bash admin_menu.sh
```

Au premier lancement, le script télécharge le reste du projet depuis la dernière
version publiée et vérifie chaque fichier avec `SHA256SUMS`. Il propose ensuite
d'installer Docker s'il est absent.

Créez ensuite un utilisateur depuis **Utilisateurs → Ajouter** : le gestionnaire
WireGuard (`config_wg.sh`) est installé dans son dossier et se lance
automatiquement à sa connexion.

## admin_menu.sh

- **Utilisateurs** : création (mot de passe saisi ou généré), mot de passe, groupes,
  verrouillage, expiration, clés SSH, installation du gestionnaire WireGuard,
  lancement automatique, suppression
- **Docker et WireGuard** : installation de Docker depuis le dépôt officiel,
  état des containers, réinitialisation complète de WireGuard (avec sauvegarde)
- **Système** : mise à jour des paquets, nettoyage, nom de la machine, journal du script
- **Réseau** : IP fixe ou DHCP (ifupdown), redémarrage du réseau
- **SSH** : clés autorisées par compte, port, connexion root, authentification
  par mot de passe (refusée tant qu'aucune clé n'existe), service
- **Pare-feu et sécurité** : UFW préconfiguré (SSH + WireGuard), Fail2ban pour SSH et pour
  l'interface web de wg-easy (wg-easy 15 ou plus récent ; derrière un reverse proxy installé sur la
  machine, réglez `TRUSTED_PROXIES`), mises à jour de sécurité automatiques
- **Alimentation** : redémarrage/arrêt immédiat ou programmé (dans X minutes,
  à une heure, à une date)

## config_wg.sh

- Configuration initiale guidée (ports, mode HTTP ou HTTPS via reverse proxy)
- Démarrer / arrêter / redémarrer le service
- Mise à jour du container vers la version validée par le projet, avec
  sauvegarde automatique et retour arrière en cas d'échec
- Test d'accès et adresse de l'interface web
- Journaux du container
- Changement des ports web et WireGuard
- Sauvegarde et restauration des clients et réglages (10 dernières conservées
  dans `~/docker-wireguard/backups/`)

## Avec la console

Toutes les 15 minutes, la machine envoie son rapport à la console. Il contient aussi le redémarrage en
attente et le système (`/etc/os-release`). La machine reçoit en retour ses consignes : mise à jour de
wg-easy, commandes à distance et sauvegarde quotidienne du volume wg-easy. Cette sauvegarde est envoyée
à la console, qui la garde chiffrée. Commandes disponibles : redémarrer ou sauvegarder wg-easy,
diagnostic, occupation du disque, test de débit, mise à jour du système, redémarrage, restauration
d'une sauvegarde.

## Fichiers

```
~/docker-wireguard/docker-compose.yml   configuration wg-easy de l'utilisateur
~/docker-wireguard/backups/             sauvegardes du volume wg-easy
~/wireguard-script-manager/             gestionnaire WireGuard de l'utilisateur
/var/log/wireguard-easy-script.log      journal des actions d'administration
```

## Mises à jour du script

Chaque lancement compare la version locale à `version.txt` sur GitHub. Une
nouvelle version est téléchargée depuis son tag `vX.Y.Z` et n'est installée que
si tous les fichiers correspondent à `SHA256SUMS`. Pour tester une copie locale
sans qu'elle soit remplacée : `WG_SKIP_UPDATE=1 ./admin_menu.sh`.

L'interface utilise whiptail. Pour forcer le mode texte simple : `WG_UI=text`.

## Développement

- `deploy_vm.sh` : copie la version locale sur une VM de test par SSH
  (`./deploy_vm.sh -r admin root@IP`)
- La CI vérifie la syntaxe (ShellCheck) et, sur les tags, `SHA256SUMS`, sa signature et `version.txt`

### Publier une version

GitHub → **Actions** → **Release** → **Run workflow** : choisir le type (patch, minor,
major) et, si besoin, les notes du CHANGELOG (éléments séparés par `;`). Sans notes, le
CHANGELOG reprend les titres des commits depuis la version précédente.

Le workflow vérifie le code, puis **attend votre approbation** (environnement `release`)
avant de signer `SHA256SUMS` et de pousser `main` et le tag ensemble. Il refuse de
publier sans signature valide. La logique est dans `.github/scripts/release.sh`.

Mise en place, une seule fois (clé de signature : voir le README de la console) :

```powershell
$R = "tarekounet34/Wireguard-easy-script"
Get-Content -Raw "$HOME\wges-signing.pem" | gh secret set WG_SIGNING_KEY --env release -R $R
gh secret set WG_SIGNING_PASSPHRASE --env release -R $R    # demande la phrase de passe
```

La clé privée est alors chez GitHub : protégez le compte par une clé physique ou une
passkey. Qui contrôle le compte peut publier une version signée.

## Licence

Voir [LICENSE](LICENSE).
