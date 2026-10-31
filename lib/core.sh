#!/bin/bash
# Fonctions communes à admin_menu.sh et config_wg.sh.
# fetch_url, version_gt et secure_release_download sont définis par le script
# d'entrée (bloc d'amorçage), car ils servent avant le chargement des modules.

: "${SCRIPT_DIR:=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
: "${RAW_BASE_URL:=https://raw.githubusercontent.com/tarekounet34/Wireguard-easy-script}"
: "${BRANCH:=main}"
readonly APP_AUTHOR="Tarek.E"

##############################
#   ENVIRONNEMENT            #
##############################

is_root() { [[ $EUID -eq 0 ]]; }
has_cmd() { command -v "$1" >/dev/null 2>&1; }

# Première ligne d'un fichier, sans espaces ni fins de ligne
read_first_line() { head -n1 "$1" 2>/dev/null | tr -d '\r\n '; }
app_version() { read_first_line "$SCRIPT_DIR/version.txt"; }

in_ssh_session() {
    [[ -n "${SSH_CLIENT:-}${SSH_TTY:-}${SSH_CONNECTION:-}" ]]
}

primary_ip() { hostname -I 2>/dev/null | awk '{print $1}'; }

# Dossier personnel de l'utilisateur réel, même lancé via sudo
real_user_home() {
    if is_root && [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]]; then
        getent passwd "$SUDO_USER" | cut -d: -f6
    else
        echo "$HOME"
    fi
}

##############################
#   JOURNAL                  #
##############################

if is_root; then
    LOG_FILE="/var/log/wireguard-easy-script.log"
else
    LOG_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/wireguard-easy-script.log"
fi

log_msg() {
    local level="$1"; shift
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null
    printf '%s [%s] %s: %s\n' "$(date '+%F %T')" "$level" "$(id -un)" "$*" >> "$LOG_FILE" 2>/dev/null || true
}

##############################
#   PAQUETS                  #
##############################

# Installe des paquets Debian (root uniquement), avec apt-get update si nécessaire
apt_install() {
    is_root || return 1
    local missing=() p
    for p in "$@"; do
        dpkg -s "$p" >/dev/null 2>&1 || missing+=("$p")
    done
    (( ${#missing[@]} )) || return 0
    log_msg INFO "apt install ${missing[*]}"
    export DEBIAN_FRONTEND=noninteractive
    apt-get install -y "${missing[@]}" 2>/dev/null \
        || { apt-get update && apt-get install -y "${missing[@]}"; }
}

##############################
#   DOCKER COMPOSE           #
##############################

# compose_file FICHIER ARGS... : Compose v2 (plugin) ou v1, sur un fichier donné.
# Le nom de projet reste celui du dossier (docker-wireguard), comme avant.
compose_file() {
    local file="$1"; shift
    if docker compose version >/dev/null 2>&1; then
        docker compose -f "$file" "$@"
    elif has_cmd docker-compose; then
        docker-compose -f "$file" "$@"
    else
        echo "Docker Compose non disponible" >&2
        return 1
    fi
}

##############################
#   DIAGNOSTIC RÉSEAU        #
##############################

# Explique pourquoi une URL n'a pas pu être téléchargée (message en clair)
fetch_error_reason() {
    local url="$1" host rc
    host="${url#*://}"; host="${host%%/*}"
    if ! has_cmd curl && ! has_cmd wget; then
        echo "Ni curl ni wget n'est installé.\nAdministrateur : apt install -y curl"
        return
    fi
    if ! has_cmd curl; then
        getent hosts "$host" >/dev/null \
            && echo "Téléchargement impossible depuis $host (wget)." \
            || echo "Le nom $host n'est pas résolu (DNS).\nVérifiez /etc/resolv.conf."
        return
    fi
    fetch_url "$url" >/dev/null
    rc=$?
    case "$rc" in
        0)  echo "La connexion fonctionne à nouveau (coupure passagère) : réessayez." ;;
        6)  echo "Le nom $host n'est pas résolu (DNS).\nVérifiez les serveurs DNS dans /etc/resolv.conf." ;;
        7)  echo "Connexion à $host impossible : pas d'accès Internet\n(passerelle, box ou pare-feu)." ;;
        28) echo "Délai dépassé vers $host : réseau très lent ou flux bloqué." ;;
        22) if [[ -n "${DIST_URL:-}" && "$url" == "$DIST_URL"/* ]]; then
                if [[ -z "$(github_token)" ]]; then
                    echo "Accès refusé par la console : aucun jeton configuré.
Administrateur : Système → Accès aux mises à jour."
                else
                    echo "Accès refusé par la console : jeton inconnu, révoqué ou expiré.
Demandez un nouveau jeton à votre prestataire."
                fi
            elif [[ -z "$(github_token)" ]]; then
                echo "Accès refusé par GitHub : le dépôt est privé et aucun jeton n'est configuré.
Administrateur : Système → Accès aux mises à jour."
            else
                echo "Accès refusé par GitHub : le jeton est invalide, expiré,
ou n'a pas accès au dépôt (droit Contents : lecture)."
            fi ;;
        35|51|60|77)
            echo "Connexion sécurisée refusée (certificat).\nVérifiez la date de la machine : $(date '+%d/%m/%Y %H:%M')\nAdministrateur : apt install -y ca-certificates" ;;
        *)  echo "Erreur de téléchargement (curl, code $rc)." ;;
    esac
}
