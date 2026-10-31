#!/bin/bash

##############################
#   VARIABLES GÉNÉRALES      #
##############################

GITHUB_USER="tarekounet"
GITHUB_REPO="Wireguard-easy-script"
BRANCH="main"
RAW_BASE_URL="https://raw.githubusercontent.com/$GITHUB_USER/$GITHUB_REPO"

# Toujours travailler depuis le dossier du script (chemins relatifs lib/, version.txt...)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR" || exit 1

VERSION_FILE="version.txt"
CHANGELOG_FILE="CHANGELOG.md"
MODULES=(utils docker menu)

# Détection du bon HOME utilisateur même en sudo/root
if [[ $EUID -eq 0 && -n "${SUDO_USER:-}" ]]; then
    USER_HOME="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
else
    USER_HOME="$HOME"
fi

# Chemins principaux (source unique de vérité pour tous les modules)
DOCKER_WG_DIR="$USER_HOME/docker-wireguard"
DOCKER_COMPOSE_FILE="$DOCKER_WG_DIR/docker-compose.yml"
WG_CONF_DIR="$DOCKER_WG_DIR/config"

export GITHUB_USER GITHUB_REPO BRANCH

# Version par défaut pour fallback
readonly DEFAULT_VERSION="0.31.1"

##############################
#   FONCTIONS UTILITAIRES    #
##############################

# Téléchargement d'une URL vers la sortie standard (curl, sinon wget)
fetch_url() {
    local url="$1"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --connect-timeout 5 --max-time 30 "$url" 2>/dev/null
    elif command -v wget >/dev/null 2>&1; then
        wget -qO- --timeout=10 --tries=1 "$url" 2>/dev/null
    else
        return 1
    fi
}

# Retourne 0 si $1 > $2 (format X.Y.Z, préfixe 'v' toléré)
version_gt() {
    local v1="${1#v}" v2="${2#v}"
    [[ "$v1" == "$v2" ]] && return 1
    [[ "$(printf '%s\n%s' "$v1" "$v2" | sort -V | tail -n1)" == "$v1" ]]
}

# Télécharge des fichiers depuis le tag v<version>, vérifie leur SHA256
# avec le fichier SHA256SUMS du même tag, puis les installe d'un seul coup.
# Rien n'est modifié localement si un téléchargement ou une vérification échoue.
secure_release_download() {
    local version="${1#v}"
    shift
    local base="$RAW_BASE_URL/v$version"
    local tmp
    tmp="$(mktemp -d)" || return 1

    if ! fetch_url "$base/SHA256SUMS" > "$tmp/SHA256SUMS" || [[ ! -s "$tmp/SHA256SUMS" ]]; then
        echo "❌ SHA256SUMS introuvable pour v$version - mise à jour refusée"
        rm -rf "$tmp"
        return 1
    fi

    local f expected actual
    for f in "$@"; do
        mkdir -p "$tmp/files/$(dirname "$f")"
        if ! fetch_url "$base/$f" > "$tmp/files/$f"; then
            echo "❌ Échec du téléchargement de $f"
            rm -rf "$tmp"
            return 1
        fi
        expected="$(awk -v p="$f" '{n = $2; sub(/^[*]/, "", n)} n == p {print $1}' "$tmp/SHA256SUMS")"
        actual="$(sha256sum "$tmp/files/$f" | cut -d' ' -f1)"
        if [[ -z "$expected" || "$expected" != "$actual" ]]; then
            echo "❌ Somme de contrôle invalide pour $f - mise à jour refusée"
            rm -rf "$tmp"
            return 1
        fi
    done

    for f in "$@"; do
        mkdir -p "$(dirname "$f")"
        [[ "$f" == *.sh ]] && chmod +x "$tmp/files/$f"
        mv -f "$tmp/files/$f" "$f"
    done
    rm -rf "$tmp"
    return 0
}

# Fonction pour récupérer ou créer le fichier version.txt
get_or_create_version() {
    local version=""
    [[ -f "$VERSION_FILE" ]] && version="$(head -n1 "$VERSION_FILE" 2>/dev/null | tr -d '\n\r ')"
    if [[ -z "$version" ]]; then
        version="$(fetch_url "$RAW_BASE_URL/$BRANCH/version.txt" | head -n1 | tr -d '\n\r ')"
        [[ -z "$version" ]] && version="$DEFAULT_VERSION"
        echo "$version" > "$VERSION_FILE"
    fi
    echo "$version"
}

SCRIPT_VERSION="$(get_or_create_version)"
echo "Version du script : $SCRIPT_VERSION"

##############################
#   MISE À JOUR AUTOMATIQUE  #
##############################

auto_update_on_startup() {
    echo "🔄 Vérification des mises à jour..."
    local latest
    latest="$(fetch_url "$RAW_BASE_URL/$BRANCH/version.txt" | head -n1 | tr -d '\n\r ')"

    if [[ -z "$latest" ]]; then
        echo "⚠️  Impossible de vérifier la version en ligne - poursuite avec la version locale : $SCRIPT_VERSION"
        return
    fi

    if ! version_gt "$latest" "$SCRIPT_VERSION"; then
        echo "✅ Script à jour (version $SCRIPT_VERSION)"
        return
    fi

    echo "🆕 Nouvelle version du script disponible : $latest (actuelle : $SCRIPT_VERSION)"
    cp "config_wg.sh" "config_wg.sh.backup.$(date +%Y%m%d_%H%M%S)" 2>/dev/null

    local files=(config_wg.sh "$CHANGELOG_FILE" "$VERSION_FILE")
    local mod
    for mod in "${MODULES[@]}"; do files+=("lib/$mod.sh"); done

    if secure_release_download "$latest" "${files[@]}"; then
        echo "✅ Script mis à jour vers la version $latest - redémarrage..."
        exec bash "$SCRIPT_DIR/config_wg.sh" "$@"
    else
        echo "📱 Poursuite avec la version locale : $SCRIPT_VERSION"
    fi
}

# Exécuter la mise à jour automatique seulement si le script est lancé directement
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    [[ "${WG_SKIP_UPDATE:-0}" == "1" ]] && echo "⏭️  Mise à jour automatique désactivée (WG_SKIP_UPDATE=1)" || auto_update_on_startup "$@"
fi

##############################
#   AUTO-BOOTSTRAP MODULES   #
##############################

mkdir -p lib
if [[ ! -w lib || ! -r lib ]]; then
    echo "Erreur : le dossier 'lib/' n'est pas accessible en lecture/écriture."
    exit 1
fi

# Télécharger les fichiers manquants depuis le tag de la version locale
missing=()
for mod in "${MODULES[@]}"; do
    [[ -f "lib/$mod.sh" ]] || missing+=("lib/$mod.sh")
done
[[ -f "$CHANGELOG_FILE" ]] || missing+=("$CHANGELOG_FILE")
if [[ ${#missing[@]} -gt 0 ]]; then
    echo "📥 Téléchargement des fichiers manquants : ${missing[*]}"
    if ! secure_release_download "$SCRIPT_VERSION" "${missing[@]}"; then
        for f in "${missing[@]}"; do
            if [[ "$f" == lib/* ]]; then
                echo "❌ Module manquant et impossible à télécharger - arrêt du script"
                exit 1
            fi
        done
    fi
fi

# Chargement des modules dans un ordre explicite (utils en premier)
for mod in "${MODULES[@]}"; do
    # shellcheck source=/dev/null
    source "lib/$mod.sh"
done

##############################
#   INITIALISATION DE LA CONF
##############################

# Détermination de la version WG-Easy
WG_EASY_VERSION_DEFAULT="15.1.0"
WG_EASY_VERSION=""

if [[ -f "$DOCKER_COMPOSE_FILE" ]]; then
    WG_EASY_VERSION="$(grep -o 'ghcr.io/wg-easy/wg-easy:[^[:space:]]*' "$DOCKER_COMPOSE_FILE" 2>/dev/null | cut -d: -f3 | head -n1)"
fi
if [[ -z "$WG_EASY_VERSION" && -f "WG_EASY_VERSION" ]]; then
    WG_EASY_VERSION="$(head -n1 "WG_EASY_VERSION" 2>/dev/null | tr -d '\n\r ')"
fi
WG_EASY_VERSION="${WG_EASY_VERSION:-$WG_EASY_VERSION_DEFAULT}"

# Information uniquement : la mise à jour du container se fait depuis le menu, avec confirmation
WG_EASY_LATEST="$(fetch_url "$RAW_BASE_URL/$BRANCH/WG_EASY_VERSION" | head -n1 | tr -d '\n\r ')"
if [[ -n "$WG_EASY_LATEST" ]] && version_gt "$WG_EASY_LATEST" "$WG_EASY_VERSION"; then
    echo "🆕 Nouvelle version WG-Easy disponible : $WG_EASY_LATEST (actuelle : $WG_EASY_VERSION)"
    echo "   → Utilisez « Mettre à jour le container » dans le menu."
else
    echo "✅ WG-Easy : $WG_EASY_VERSION"
fi

##############################
#   LANCEMENT DU SCRIPT      #
##############################

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main_menu
fi
