#!/bin/bash
##############################
#      GESTION DES ERREURS   #
##############################

# Fonction de log pour les erreurs (affichage console uniquement)
log_error() {
    local message="$1"
    echo -e "\e[1;31m[ERREUR]\e[0m $message" >&2
}

##############################
#         LOGO ASCII         #
##############################

show_logo_ascii() {
    local ascii_art="
============================================================
        .__                                             .___
__  _  _|__|______   ____   ____  __ _______ _______  __| _/
\ \/ \/ /  \_  __ \_/ __ \ / ___\|  |  \__  \_  __  \/ __ |
 \     /|  ||  | \/\  ___// /_/  >  |  // __ \|  | \/ /_/ |
  \/\_/ |__||__|    \___  >___  /|____/(____  /__|  \____ |
                        \/_____/            \/           \/

=================== Easy Script Manager ====================

"
    clear
    local line_num=0
    local colors=(31 91 91 31 91 31 91 31 91 31 91 31)
    local color_index=0
    local color_count=${#colors[@]}
    while IFS= read -r line; do
        if [[ $line_num -eq 0 || $line =~ ^=+$ ]]; then
            printf "\033[90m%s\033[0m\n" "$line"
        elif [[ $line =~ "Easy Script Manager" ]]; then
            printf "\033[90m%s\033[0m\n" "$line"
        else
            printf "\033[%sm%s\033[0m\n" "${colors[color_index]}" "$line"
            color_index=$(( (color_index + 1) % color_count ))
        fi
        line_num=$((line_num + 1))
    done <<< "$ascii_art"
}
##############################
#      AFFICHAGE COULEUR     #
##############################

msg_info()    { echo -e "\e[1;36m$1\e[0m"; }
msg_success() { echo -e "\e[1;32m$1\e[0m"; }
msg_warn()    { echo -e "\e[1;33m$1\e[0m"; }
msg_error()   { echo -e "\e[1;31m$1\e[0m"; }

##############################
#      VALIDATION ENTRÉES    #
##############################

validate_port() {
    local port="$1"
    [[ "$port" =~ ^[0-9]+$ ]] && (( port >= 1 && port <= 65535 ))
}
validate_yesno() {
    local choice="${1,,}"
    [[ "$choice" == "o" || "$choice" == "n" || -z "$choice" ]]
}
validate_ip() {
    local ip="$1"
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && 
    awk -F. '{for(i=1;i<=4;i++) if($i>255) exit 1}' <<< "$ip"
}

#########################
#    DOCKER_fonction    #
#########################

# Docker Compose v2 (plugin) ou v1 (docker-compose), sur le fichier du projet
compose() {
    if docker compose version &>/dev/null; then
        docker compose -f "$DOCKER_COMPOSE_FILE" "$@"
    elif command -v docker-compose &>/dev/null; then
        docker-compose -f "$DOCKER_COMPOSE_FILE" "$@"
    else
        msg_error "Docker Compose non disponible"
        return 1
    fi
}

start_wireguard () {
    if ! compose up -d; then
        msg_error "Échec du démarrage de Wireguard."
        return 1
    fi
    msg_success "Wireguard démarré avec succès."
}
stop_wireguard () {
    if ! compose down; then
        msg_error "Échec de l'arrêt de Wireguard."
        return 1
    fi
    msg_success "Wireguard arrêté avec succès."
}
restart_wireguard () {
    if ! compose restart; then
        msg_error "Échec du redémarrage de Wireguard."
        return 1
    fi
    msg_success "Wireguard redémarré avec succès."
}
