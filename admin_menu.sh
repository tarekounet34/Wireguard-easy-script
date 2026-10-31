#!/bin/bash
# Wireguard Easy Script - menu d'administration technique (root)
# Author: Tarek.E
# Repository: https://github.com/tarekounet34/Wireguard-easy-script

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR" || exit 1

if [[ $EUID -ne 0 ]]; then
    if command -v sudo >/dev/null 2>&1; then
        exec sudo WG_SKIP_UPDATE="${WG_SKIP_UPDATE:-0}" bash "$SCRIPT_DIR/admin_menu.sh" "$@"
    fi
    echo "❌ Ce script doit être lancé en root."
    exit 1
fi

##############################
#   AMORÇAGE (BOOTSTRAP)     #
##############################
# Bloc autonome, identique à celui de config_wg.sh (seules les listes changent).

RAW_BASE_URL="https://raw.githubusercontent.com/tarekounet34/Wireguard-easy-script"
BRANCH="main"
APP_ENTRY="admin_menu.sh"
LIB_ADMIN_FILES=(utils.sh user_management.sh user.sh ssh.sh network.sh power.sh maintenance.sh docker.sh security.sh)
APP_MODULES=(lib/core.sh lib/ui.sh lib/utils.sh lib/docker.sh)
for _f in "${LIB_ADMIN_FILES[@]}"; do APP_MODULES+=("lib_admin/$_f"); done
# Tout le projet : l'admin installe aussi config_wg.sh pour les utilisateurs
APP_FILES=(admin_menu.sh config_wg.sh version.txt CHANGELOG.md WG_EASY_VERSION lib/menu.sh "${APP_MODULES[@]}")
unset _f

# Jeton GitHub (dépôt privé) : variable WG_GITHUB_TOKEN, sinon fichier du compte,
# sinon fichier système (root)
TOKEN_FILES=("$HOME/.config/wireguard-easy-script/token" /etc/wireguard-easy-script/token)
github_token() {
    local f
    if [[ -n "${WG_GITHUB_TOKEN:-}" ]]; then echo "$WG_GITHUB_TOKEN"; return; fi
    for f in "${TOKEN_FILES[@]}"; do
        [[ -r "$f" ]] && { tr -d '
 ' < "$f"; return; }
    done
}

# Télécharge une URL sur stdout. Code de retour = celui de curl (0 = succès).
fetch_url() {
    local token=""
    [[ "$1" == https://raw.githubusercontent.com/* ]] && token="$(github_token)"
    if command -v curl >/dev/null 2>&1; then
        # Le jeton passe par stdin (-K -) : il n'apparaît pas dans la liste des processus
        { [[ -n "$token" ]] && printf 'header = "Authorization: token %s"
' "$token"; }             | curl -K - -fsSL --connect-timeout 5 --max-time 30 "$1" 2>/dev/null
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

# Premier lancement : WG_GITHUB_TOKEN=... bash admin_menu.sh mémorise le jeton
if [[ -n "${WG_GITHUB_TOKEN:-}" && ! -f /etc/wireguard-easy-script/token ]]; then
    install -d -m 700 /etc/wireguard-easy-script
    (umask 077; printf '%s
' "$WG_GITHUB_TOKEN" > /etc/wireguard-easy-script/token)
fi

bootstrap "$@"
admin_init
admin_main_menu
