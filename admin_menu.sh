#!/bin/bash
# Advanced Technical Administration Menu for Wireguard Environment
# Author: Tarek.E
# Project: Wireguard Easy Script
# Repository: https://github.com/tarekounet/Wireguard-easy-script

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR" || exit 1

RAW_BASE_URL="https://raw.githubusercontent.com/tarekounet/Wireguard-easy-script"
LIB_ADMIN_FILES=(utils.sh ssh.sh user_management.sh power.sh user.sh network.sh maintenance.sh docker.sh)

# Retourne 0 si $1 > $2 (format X.Y.Z)
version_gt() {
    [[ "$1" == "$2" ]] && return 1
    [[ "$(printf '%s\n%s' "$1" "$2" | sort -V | tail -n1)" == "$1" ]]
}

# Télécharge les fichiers depuis le tag v<version>, vérifie leur SHA256 avec
# SHA256SUMS du même tag, puis les installe tous ensemble (rien n'est modifié en cas d'échec).
secure_release_download() {
    local version="$1"
    shift
    local base="$RAW_BASE_URL/v$version"
    local tmp f expected
    tmp="$(mktemp -d)" || return 1

    if ! curl -fsSL --connect-timeout 5 --max-time 30 "$base/SHA256SUMS" -o "$tmp/SHA256SUMS"; then
        echo -e "\e[1;31mSHA256SUMS introuvable pour v$version : mise à jour refusée.\e[0m"
        rm -rf "$tmp"; return 1
    fi
    for f in "$@"; do
        mkdir -p "$tmp/files/$(dirname "$f")"
        expected="$(awk -v p="$f" '{n = $2; sub(/^[*]/, "", n)} n == p {print $1}' "$tmp/SHA256SUMS")"
        if ! curl -fsSL --connect-timeout 5 --max-time 30 "$base/$f" -o "$tmp/files/$f" \
            || [[ -z "$expected" || "$expected" != "$(sha256sum "$tmp/files/$f" | cut -d' ' -f1)" ]]; then
            echo -e "\e[1;31mTéléchargement ou somme de contrôle invalide pour $f : mise à jour refusée.\e[0m"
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

auto_update_if_needed() {
    local local_version github_version f
    # Debian minimale : curl absent par défaut
    if ! command -v curl >/dev/null 2>&1; then
        if [[ $EUID -eq 0 ]] && command -v apt-get >/dev/null 2>&1; then
            echo -e "\e[1;33mInstallation de curl...\e[0m"
            apt-get update -qq && apt-get install -y -qq curl ca-certificates >/dev/null
        fi
        if ! command -v curl >/dev/null 2>&1; then
            echo -e "\e[1;33mcurl absent : étape de mise à jour ignorée.\e[0m"
            return
        fi
    fi
    local_version="$(head -n1 version.txt 2>/dev/null | tr -d '\n\r ')"
    github_version="$(curl -fsSL --connect-timeout 5 --max-time 10 "$RAW_BASE_URL/main/version.txt" 2>/dev/null | head -n1 | tr -d '\n\r ')"

    if [[ -z "$github_version" ]]; then
        echo -e "\e[1;33mConnexion Internet indisponible : étape de mise à jour ignorée.\e[0m"
        return
    fi
    version_gt "$github_version" "$local_version" || return 0

    echo -e "\e[1;33mMise à jour disponible : $local_version → $github_version\e[0m"
    local files=(admin_menu.sh version.txt)
    for f in "${LIB_ADMIN_FILES[@]}"; do files+=("lib_admin/$f"); done
    if secure_release_download "$github_version" "${files[@]}"; then
        echo -e "\e[1;32mMise à jour effectuée. Redémarrage du script...\e[0m"
        exec bash "$SCRIPT_DIR/admin_menu.sh" "$@"
    fi
}

[[ "${WG_SKIP_UPDATE:-0}" == "1" ]] || auto_update_if_needed "$@"

# Chargement des modules (utils en premier : couleurs et fonctions communes)
for f in "${LIB_ADMIN_FILES[@]}"; do
    # shellcheck source=/dev/null
    source "$SCRIPT_DIR/lib_admin/$f"
done

set -euo pipefail

# ═══════════════════════════════════════════════════════════════
echo -e "\e[1;33mVérification des prérequis système...\e[0m"
if ! check_and_install_docker; then
    echo -e "\n\e[1;31mErreur : Docker requis mais non disponible. Arrêt du script.\e[0m"
    exit 1
fi
sleep 2
technical_admin_menu() {
    while true; do
        clear
        echo -e "\e[48;5;236m\e[97m                                                    \e[0m"
        echo -e "\e[48;5;236m\e[97m           🔧 ADMINISTRATION TECHNIQUE              \e[0m"
        echo -e "\e[48;5;236m\e[97m                                                    \e[0m"
        echo -e "\n\e[48;5;237m\e[97m            📊 INFORMATIONS SYSTÈME              \e[0m"
    echo -e "\n    \e[90m🖥️  Système :\e[0m \e[1;36mDebian $(cat /etc/debian_version 2>/dev/null || echo 'GNU/Linux')\e[0m"
    # Traduction uptime en français
    RAW_UPTIME=$(uptime -p 2>/dev/null || echo 'Non disponible')
    FR_UPTIME="$RAW_UPTIME"
    FR_UPTIME=${FR_UPTIME//hours/heure}
    FR_UPTIME=${FR_UPTIME//hour/heure}
    FR_UPTIME=${FR_UPTIME//minutes/minute}
    FR_UPTIME=${FR_UPTIME//minute/minute}
    FR_UPTIME=${FR_UPTIME//,/, }
    echo -e "    \e[90m⏱️ Actif depuis :\e[0m \e[1;32m$FR_UPTIME\e[0m"
    echo -e "    \e[90m🌐 IP actuelle :\e[0m \e[1;36m$(hostname -I | awk '{print $1}')\e[0m"
        echo -e "\n\e[48;5;24m\e[97m  👥 GESTION DES UTILISATEURS  \e[0m"
        echo -e "\e[90m    ┌─────────────────────────────────────────────────┐\e[0m"
        echo -e "\e[90m    ├─ \e[0m\e[1;36m 1\e[0m \e[97mGestion des utilisateurs\e[0m"
        echo -e "\e[90m    └─────────────────────────────────────────────────┘\e[0m"
        echo -e "\n\e[48;5;94m\e[97m  🐳 GESTION DOCKER  \e[0m"
        echo -e "\e[90m    ┌─────────────────────────────────────────────────┐\e[0m"
        echo -e "\e[90m    ├─ \e[0m\e[1;36m 2\e[0m \e[97mRAZ Docker-WireGuard\e[0m"
        echo -e "\e[90m    └─────────────────────────────────────────────────┘\e[0m"
        echo -e "\n\e[48;5;22m\e[97m  🔄 MAINTENANCE SYSTÈME  \e[0m"
        echo -e "\e[90m    ┌─────────────────────────────────────────────────┐\e[0m"
    echo -e "\e[90m    ├─ \e[0m\e[1;36m 3\e[0m \e[97mMettre à jour le système\e[0m"
    echo -e "\e[90m    ├─ \e[0m\e[1;36m 4\e[0m \e[97mConfiguration réseau et SSH\e[0m"
    echo -e "\e[90m    ├─ \e[0m\e[1;36m 5\e[0m \e[97mChanger le nom de la machine\e[0m"
        echo -e "\e[90m    └─────────────────────────────────────────────────┘\e[0m"
        echo -e "\n\e[48;5;52m\e[97m  ⚡ GESTION ALIMENTATION  \e[0m"
        echo -e "\e[90m    ┌─────────────────────────────────────────────────┐\e[0m"
    echo -e "\e[90m    ├─ \e[0m\e[1;36m 6\e[0m \e[97mRedémarrer le système\e[0m"
    echo -e "\e[90m    ├─ \e[0m\e[1;36m 7\e[0m \e[97mArrêter le système\e[0m"
    echo -e "\e[90m    ├─ \e[0m\e[1;36m 8\e[0m \e[97mProgrammer un redémarrage/arrêt\e[0m"
        echo -e "\e[90m    └─────────────────────────────────────────────────┘\e[0m"
        echo -e "\n\e[90m    ┌─────────────────────────────────────────────────┐\e[0m"
        echo -e "\e[90m    ├─ \e[0m\e[1;31m 0\e[0m \e[97mOptions de sortie\e[0m \e[1;31m🚪\e[0m"
    echo -e "\e[90m    └─────────────────────────────────────────────────\e[0m"
    VERSION_DISPLAY=$(head -n1 version.txt 2>/dev/null | tr -d '\n\r ')
    echo -e "\n\e[90m    Tarek.E • v$VERSION_DISPLAY\e[0m"
        echo -ne "\n\e[1;33mEntrez votre choix : \e[0m"
        read -r CHOICE
            case $CHOICE in
                1) user_management_menu ;;
                2) reset_user_docker_wireguard ;;
                3) full_system_update ;;
                4) network_ssh_config_menu ;;
                5) change_hostname ;;
                6) immediate_reboot ;;
                7) immediate_shutdown ;;
                8) power_scheduling_menu ;;
                0)
                clear
                echo -e "${COLORS[YELLOW]}═══════════════════════════════════════════════════════════${COLORS[NC]}"
                echo -e "${COLORS[CYAN]}                🚪 OPTIONS DE SORTIE${COLORS[NC]}"
                echo -e "${COLORS[YELLOW]}═══════════════════════════════════════════════════════════${COLORS[NC]}"
                echo -e "${COLORS[WHITE]}  [1]${COLORS[NC]} Quitter le script"
                if [[ -n "${SSH_CLIENT:-}" || -n "${SSH_TTY:-}" || -n "${SSH_CONNECTION:-}" ]]; then
                    echo -e "${COLORS[WHITE]}  [2]${COLORS[NC]} Fermer la session SSH en cours"
                else
                    echo -e "${COLORS[WHITE]}  [2]${COLORS[NC]} Fermer la session locale"
                fi
                echo -e "${COLORS[WHITE]}  [0]${COLORS[NC]} Retour au menu principal"
                echo -ne "\n${COLORS[YELLOW]}Votre choix : ${COLORS[NC]}"
                read -r EXIT_CHOICE
                case $EXIT_CHOICE in
                    1)
                        echo -e "\e[1;32mAu revoir !\e[0m"
                        exit 0
                        ;;
                    2)
                        # Termine proprement la session de connexion (et non le seul processus parent,
                        # qui peut être sudo, tmux ou un autre script)
                        echo -e "\e[1;32mFermeture de la session...\e[0m"
                        if ! { [[ -n "${XDG_SESSION_ID:-}" ]] && loginctl terminate-session "$XDG_SESSION_ID" 2>/dev/null; }; then
                            kill -HUP "$(ps -o sid= -p $$ | tr -d ' ')"
                        fi
                        exit 0
                        ;;
                    0)
                        echo -e "\e[1;32mRetour au menu principal...\e[0m"
                        break
                        ;;
                    *)
                        echo -e "\e[1;31mChoix invalide. Retour au menu principal.\e[0m"
                        ;;
                esac
                ;;
            *) echo -e "\e[1;31mChoix invalide. Veuillez saisir un numéro entre 0 et 8.\e[0m" ;;
        esac

    done
}

while true; do
    technical_admin_menu
done
