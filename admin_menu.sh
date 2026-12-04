#!/bin/bash
# Wireguard Easy Script - menu d'administration technique (root)
# Author: Tarek.E
# Repository: https://github.com/tarekounet34/Wireguard-easy-script

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR" || exit 1

if [[ $EUID -ne 0 ]]; then
    if command -v sudo >/dev/null 2>&1; then
        # sudo efface l'environnement : on garde les variables du premier lancement.
        # --preserve-env plutôt que VAR=valeur : le jeton n'apparaît pas dans la liste des processus.
        export WG_SKIP_UPDATE="${WG_SKIP_UPDATE:-0}"
        exec sudo --preserve-env=WG_SKIP_UPDATE,WG_DIST_URL,WG_GITHUB_TOKEN bash "$SCRIPT_DIR/admin_menu.sh" "$@"
    fi
    echo "❌ Ce script doit être lancé en root."
    exit 1
fi

##############################
#   AMORÇAGE (BOOTSTRAP)     #
##############################
# Bloc autonome, identique à celui de config_wg.sh (seules les listes changent).

# Serveur de distribution (console clients/jetons). Vide = téléchargement direct
# depuis GitHub. Remplaçable par WG_DIST_URL ou par le fichier « server ».
DEFAULT_DIST_URL=""
# Clé publique de signature des versions (une ligne, sans les lignes BEGIN/END).
# Une fois renseignée, toute version sans signature valide est refusée. Identique dans config_wg.sh.
WG_SIGNING_PUBKEY="MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEhG4JxuZitgJNS4MzuUcJD2wJ504N+t15g/Zf2I6+/o6DfoIrmHtGXn+R1C57YZYgBuq0vLjNbp2VprXVaInRTA=="
GITHUB_RAW_URL="https://raw.githubusercontent.com/tarekounet34/Wireguard-easy-script"
CONFIG_DIRS=("$HOME/.config/wireguard-easy-script" /etc/wireguard-easy-script)

# Première ligne du premier fichier lisible parmi les dossiers de config
read_config() {
    local d
    for d in "${CONFIG_DIRS[@]}"; do
        [[ -r "$d/$1" ]] && { head -n1 "$d/$1" | tr -d '\r\n '; return; }
    done
}
DIST_URL="${WG_DIST_URL:-$(read_config server)}"
DIST_URL="${DIST_URL:-$DEFAULT_DIST_URL}"; DIST_URL="${DIST_URL%/}"
RAW_BASE_URL="${DIST_URL:+$DIST_URL/raw}"
RAW_BASE_URL="${RAW_BASE_URL:-$GITHUB_RAW_URL}"
BRANCH="main"
APP_ENTRY="admin_menu.sh"
LIB_ADMIN_FILES=(utils.sh user_management.sh user.sh ssh.sh network.sh power.sh maintenance.sh docker.sh security.sh)
APP_MODULES=(lib/core.sh lib/ui.sh lib/utils.sh lib/docker.sh)
for _f in "${LIB_ADMIN_FILES[@]}"; do APP_MODULES+=("lib_admin/$_f"); done
# Tout le projet : l'admin installe aussi config_wg.sh pour les utilisateurs
APP_FILES=(admin_menu.sh config_wg.sh version.txt CHANGELOG.md WG_EASY_VERSION lib/menu.sh "${APP_MODULES[@]}")
unset _f

# Jeton d'accès : jeton client du serveur de distribution (le dépôt GitHub est public)
# (variable WG_GITHUB_TOKEN, sinon fichier « token » du compte, sinon système)
github_token() {
    if [[ -n "${WG_GITHUB_TOKEN:-}" ]]; then echo "$WG_GITHUB_TOKEN"; return; fi
    read_config token
}

# Le jeton ne circule en clair que sur un réseau privé (tests) : HTTPS partout ailleurs
url_is_safe() {
    case "$1" in ""|https://*) return 0 ;; http://*) ;; *) return 1 ;; esac
    local host="${1#http://}"; host="${host%%[:/]*}"
    [[ "$host" == localhost || "$host" =~ ^(127\.[0-9]+|10\.[0-9]+|192\.168|172\.(1[6-9]|2[0-9]|3[01]))\.[0-9]+\.[0-9]+$ ]]
}

# Télécharge une URL sur stdout. Code de retour = celui de curl (0 = succès).
fetch_url() {
    local token=""
    # Le jeton n'est envoyé qu'au serveur de distribution. Jamais à GitHub : le dépôt est public,
    # et un ancien jeton GitHub expiré y ferait refuser les téléchargements
    [[ -n "$DIST_URL" && "$1" == "$DIST_URL"/* ]] && url_is_safe "$DIST_URL" && token="$(github_token)"
    if command -v curl >/dev/null 2>&1; then
        # Le jeton passe par stdin (-K -) : il n'apparaît pas dans la liste des processus
        { [[ -n "$token" ]] && printf 'header = "Authorization: token %s"\n' "$token"; } \
            | curl -K - -fsSL --proto-redir =https --connect-timeout 5 --max-time 30 "$1" 2>/dev/null
    elif command -v wget >/dev/null 2>&1; then
        wget -qO- --timeout=10 --tries=1 ${token:+--header="Authorization: token $token"} "$1" 2>/dev/null
    else
        return 1
    fi
}

# Retourne 0 si $1 > $2 (X.Y.Z, préfixe 'v' toléré)
version_gt() {
    local a="${1#v}" b="${2#v}"
    [[ -n "$a" && "$a" != "$b" ]] || return 1
    [[ "$(printf '%s\n%s\n' "$a" "$b" | sort -V | tail -n1)" == "$a" ]]
}

# Vérifie la signature de $2/SHA256SUMS : un serveur compromis ne peut pas signer sans la clé privée
release_signature_ok() {
    [[ -n "$WG_SIGNING_PUBKEY" ]] || return 0
    local base="$1" tmp="$2"
    command -v openssl >/dev/null 2>&1 || return 1
    fetch_url "$base/SHA256SUMS.sig" | base64 -d > "$tmp/sig" 2>/dev/null
    [[ -s "$tmp/sig" ]] || return 1
    printf -- '-----BEGIN PUBLIC KEY-----\n%s\n-----END PUBLIC KEY-----\n' "$WG_SIGNING_PUBKEY" > "$tmp/pub.pem"
    openssl dgst -sha256 -verify "$tmp/pub.pem" -signature "$tmp/sig" "$tmp/SHA256SUMS" >/dev/null 2>&1
}

# Télécharge des fichiers depuis le tag v<version>, vérifie chaque SHA256 avec
# le SHA256SUMS du même tag, puis installe tout d'un coup (rien n'est modifié en cas d'échec).
secure_release_download() {
    local version="${1#v}"; shift
    local base="$RAW_BASE_URL/v$version" tmp f expected
    tmp="$(mktemp -d)" || return 1
    if ! fetch_url "$base/SHA256SUMS" > "$tmp/SHA256SUMS" || [[ ! -s "$tmp/SHA256SUMS" ]]; then
        echo "❌ SHA256SUMS introuvable pour v$version : téléchargement refusé" >&2
        rm -rf "$tmp"; return 1
    fi
    if ! release_signature_ok "$base" "$tmp"; then
        echo "❌ Signature absente ou invalide pour v$version : téléchargement refusé" >&2
        rm -rf "$tmp"; return 1
    fi
    for f in "$@"; do
        mkdir -p "$tmp/files/$(dirname "$f")"
        expected="$(awk -v p="$f" '{n = $2; sub(/^[*]/, "", n)} n == p {print $1}' "$tmp/SHA256SUMS")"
        if ! fetch_url "$base/$f" > "$tmp/files/$f" \
            || [[ -z "$expected" || "$expected" != "$(sha256sum "$tmp/files/$f" | cut -d' ' -f1)" ]]; then
            echo "❌ Téléchargement ou somme de contrôle invalide pour $f" >&2
            rm -rf "$tmp"; return 1
        fi
    done
    for f in "$@"; do
        mkdir -p "$(dirname "$f")"
        [[ "$f" == *.sh ]] && chmod +x "$tmp/files/$f"
        mv -f "$tmp/files/$f" "$f"
    done
    rm -rf "$tmp"
}

bootstrap() {
    local local_version remote_version f missing=()
    local_version="$(head -n1 version.txt 2>/dev/null | tr -d '\r\n ')"

    # 1. Mise à jour automatique (désactivable avec WG_SKIP_UPDATE=1)
    if [[ "${WG_SKIP_UPDATE:-0}" != "1" ]]; then
        echo "🔄 Vérification des mises à jour..."
        remote_version="$(fetch_url "$RAW_BASE_URL/$BRANCH/version.txt" | head -n1 | tr -d '\r\n ')"
        if [[ -z "$remote_version" ]]; then
            echo "⚠️  Vérification impossible (réseau ou curl absent) : version locale ${local_version:-inconnue}"
        elif version_gt "$remote_version" "$local_version"; then
            echo "🆕 Nouvelle version : $remote_version (actuelle : ${local_version:-inconnue})"
            if secure_release_download "$remote_version" "${APP_FILES[@]}"; then
                echo "✅ Mise à jour installée, redémarrage..."
                exec bash "$SCRIPT_DIR/$APP_ENTRY" "$@"
            fi
            echo "↩️  Poursuite avec la version locale"
        fi
    fi

    # 2. Modules manquants (ancienne installation, premier lancement)
    for f in "${APP_MODULES[@]}"; do
        [[ -f "$f" ]] || missing+=("$f")
    done
    if (( ${#missing[@]} )); then
        echo "📥 Modules manquants : ${missing[*]}"
        if [[ -z "$local_version" ]] || ! secure_release_download "$local_version" "${missing[@]}"; then
            echo "❌ Impossible de récupérer les modules manquants. Arrêt."
            exit 1
        fi
    fi

    for f in "${APP_MODULES[@]}"; do
        # shellcheck source=/dev/null
        source "$SCRIPT_DIR/$f"
    done
}

##############################
#   LANCEMENT                #
##############################

# Debian minimale : curl absent par défaut (nécessaire aux mises à jour)
if ! command -v curl >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1; then
    echo "📦 Installation de curl..."
    apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl ca-certificates >/dev/null
fi

# Premier lancement : WG_DIST_URL=... WG_GITHUB_TOKEN=... bash admin_menu.sh
# mémorise le serveur et le jeton
install -d -m 700 /etc/wireguard-easy-script
if [[ -n "${WG_GITHUB_TOKEN:-}" && ! -f /etc/wireguard-easy-script/token ]]; then
    (umask 077; printf '%s\n' "$WG_GITHUB_TOKEN" > /etc/wireguard-easy-script/token)
fi
if [[ -n "${WG_DIST_URL:-}" && ! -f /etc/wireguard-easy-script/server ]]; then
    printf '%s\n' "${WG_DIST_URL%/}" > /etc/wireguard-easy-script/server
fi

bootstrap "$@"

# Rapport quotidien (timer systemd) : pas d'interface
if [[ "${1:-}" == "--report" ]]; then
    fail2ban_wg_refresh
    send_report
    exit $?
fi

admin_init
admin_main_menu
