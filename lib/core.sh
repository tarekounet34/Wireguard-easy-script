#!/bin/bash
# Fonctions communes à admin_menu.sh et config_wg.sh.
# fetch_url, version_gt et secure_release_download sont définis par le script
# d'entrée (bloc d'amorçage), car ils servent avant le chargement des modules.

: "${SCRIPT_DIR:=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
: "${RAW_BASE_URL:=https://raw.githubusercontent.com/tarekounet/Wireguard-easy-script}"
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
