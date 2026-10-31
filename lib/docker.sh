#!/bin/bash
##############################
#      CONSTANTES            #
##############################

# Chemins définis par config_wg.sh ; valeurs de repli si le module est chargé seul
: "${DOCKER_WG_DIR:=$HOME/docker-wireguard}"
: "${DOCKER_COMPOSE_FILE:=$DOCKER_WG_DIR/docker-compose.yml}"

# Fonction pour vérifier et créer le dossier avec les bonnes permissions
ensure_docker_dir() {
    if [[ ! -d "$DOCKER_WG_DIR" ]]; then
        echo "📁 Création du répertoire docker-wireguard..."
        if ! mkdir -p "$DOCKER_WG_DIR" 2>/dev/null; then
            log_error "Impossible de créer le répertoire $DOCKER_WG_DIR" 2>/dev/null || echo "ERREUR: Impossible de créer $DOCKER_WG_DIR"
            echo "❌ Permissions insuffisantes pour créer le répertoire"
            echo "💡 Veuillez créer manuellement le répertoire et ajuster les permissions :"
            echo "   mkdir -p \"$DOCKER_WG_DIR\""
            echo "   chown -R $USER:$USER \"$DOCKER_WG_DIR\""
            echo "   chmod -R 755 \"$DOCKER_WG_DIR\""
            return 1
        fi
    fi
    
    # Vérifier les permissions d'écriture
    if [[ ! -w "$DOCKER_WG_DIR" ]]; then
        log_error "Pas de droits d'écriture sur $DOCKER_WG_DIR" 2>/dev/null || echo "ERREUR: Pas de droits d'écriture sur $DOCKER_WG_DIR"
        echo "❌ Permissions insuffisantes"
        echo "💡 Veuillez ajuster les permissions manuellement :"
        echo "   chown -R $USER:$USER \"$DOCKER_WG_DIR\""
        echo "   chmod -R 755 \"$DOCKER_WG_DIR\""
        return 1
    fi
        
    return 0
}

# Vérifier et créer le dossier
if ! ensure_docker_dir; then
    echo "❌ Impossible de configurer le répertoire docker-wireguard"
    echo "Vérifiez vos permissions ou contactez l'administrateur système"
    exit 1
fi

##############################
#   CONFIGURATION PRINCIPALE #
##############################
cancel_config() {
    trap - SIGINT
    echo -e "\n\e[1;31mConfiguration annulée par l'utilisateur.\e[0m"
    if [[ "$DOCKER_COMPOSE_CREATED" == "1" && -f "$DOCKER_COMPOSE_FILE" ]]; then
        read -p $'Voulez-vous supprimer le fichier docker-compose.yml créé ? (o/N) : ' CONFIRM_DEL
        if [[ "$CONFIRM_DEL" =~ ^[oO]$ ]]; then
            rm -rf "$DOCKER_COMPOSE_FILE" "${DOCKER_WG_DIR}/config"
            echo -e "\e[1;31mLe fichier docker-compose.yml créé a été supprimé.\e[0m"
        else
            echo -e "\e[1;33mLe fichier docker-compose.yml a été conservé.\e[0m"
        fi
    fi
    exit 1
}

configure_values() {
    # Fonction d'annulation (Ctrl+C) pendant la création
    trap cancel_config SIGINT

    # Vérifier les permissions avant de commencer
    if ! ensure_docker_dir; then
        msg_error "Impossible d'accéder au répertoire docker-wireguard"
        return 1
    fi

    # Sauvegarde de l'état initial
    if [[ -f "$DOCKER_COMPOSE_FILE" ]]; then
        if ! cp "$DOCKER_COMPOSE_FILE" "$DOCKER_COMPOSE_FILE.bak" 2>/dev/null; then
            msg_error "Impossible de créer une sauvegarde - permissions insuffisantes"
            return 1
        fi
    fi

    # Création du fichier si absent
    if [[ ! -f "$DOCKER_COMPOSE_FILE" ]]; then
        trap cancel_config SIGINT
        DOCKER_COMPOSE_CREATED=1
        echo "Création de la configuration de Wireguard..."
        
        # Vérifier qu'on peut écrire dans le répertoire
        if [[ ! -w "$DOCKER_WG_DIR" ]]; then
            msg_error "Pas de droits d'écriture dans $DOCKER_WG_DIR"
            return 1
        fi
        
        mkdir -p "${DOCKER_WG_DIR}/config"
        cat <<EOF > "$DOCKER_COMPOSE_FILE"
volumes:
  etc_wireguard:

services:
  wg-easy:
    environment:
      - PORT=51821
      - INSECURE=true

    image: ghcr.io/wg-easy/wg-easy:${WG_EASY_VERSION:-15.1.0}
    container_name: wg-easy
    networks:
      wg:
        ipv4_address: 10.42.42.42
        ipv6_address: fdcc:ad94:bacf:61a3::2a
    volumes:
      - etc_wireguard:/etc/wireguard
      - /lib/modules:/lib/modules:ro
    ports:
      - "51820:51820/udp"
      - "51821:51821/tcp"
    restart: unless-stopped
    cap_add:
      - NET_ADMIN
      - SYS_MODULE
      # - NET_RAW # ⚠️ Uncomment if using Podman
    sysctls:
      - net.ipv4.ip_forward=1
      - net.ipv4.conf.all.src_valid_mark=1
      - net.ipv6.conf.all.disable_ipv6=0
      - net.ipv6.conf.all.forwarding=1
      - net.ipv6.conf.default.forwarding=1

networks:
  wg:
    driver: bridge
    enable_ipv6: true
    ipam:
      driver: default
      config:
        - subnet: 10.42.42.0/24
        - subnet: fdcc:ad94:bacf:61a3::/64

EOF
        echo "Fichier docker-compose.yml créé avec succès."
        trap - SIGINT
    else
        DOCKER_COMPOSE_CREATED=0
    fi

    CURRENT_PORT=$(grep -oP 'PORT=\K[0-9]+' "$DOCKER_COMPOSE_FILE" | head -n1)
    msg_info "Port configuré pour l'interface web : $CURRENT_PORT"

    # wg-easy v15 refuse les connexions HTTP quand INSECURE=false :
    # ce mode n'a de sens que derrière un reverse proxy HTTPS.
    echo ""
    msg_info "L'interface web sera-t-elle servie derrière un reverse proxy HTTPS (Caddy, Nginx, Traefik...) ?"
    read -p $'Reverse proxy HTTPS en place ? (o/N) : ' HAS_HTTPS
    local scheme="http"
    if [[ "${HAS_HTTPS,,}" == "o" ]]; then
        sed -i "s#INSECURE=.*#INSECURE=false#" "$DOCKER_COMPOSE_FILE"
        msg_success "INSECURE=false : l'interface web n'acceptera que HTTPS (via votre reverse proxy)."
        scheme="https"
    else
        sed -i "s#INSECURE=.*#INSECURE=true#" "$DOCKER_COMPOSE_FILE"
        msg_warn "INSECURE=true : interface web en HTTP non chiffré."
        msg_warn "N'exposez pas le port $CURRENT_PORT sur Internet ; limitez-le au réseau local."
    fi

    echo ""
    read -p $'Voulez-vous démarrer le service Wireguard maintenant ? (o/N) : ' START_SERVICE
    if [[ "${START_SERVICE,,}" == "o" ]]; then
        echo -e "\e[34m🚀 Démarrage du service Wireguard...\e[0m"
        if compose up -d; then
            msg_success "Service Wireguard démarré avec succès !"
            LOCAL_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
            echo -e "\e[36m🌐 Interface web : $scheme://${LOCAL_IP:-localhost}:$CURRENT_PORT\e[0m"
        else
            msg_error "Erreur lors du démarrage du service"
        fi
    else
        msg_info "Service non démarré. Vous pouvez le lancer plus tard depuis le menu principal."
    fi
}

update_wireguard_container() {
    local local_version distant_version
    local_version="$(get_wg_easy_local_version)"
    distant_version="$(get_wg_easy_github_version)"

    if [[ -z "$distant_version" ]]; then
        msg_error "Impossible de récupérer la dernière version de WG-Easy (réseau ?)."
        return 1
    fi
    if [[ -n "$local_version" ]] && ! version_gt "$distant_version" "$local_version"; then
        msg_success "Le container est déjà à jour ($local_version)."
        return 0
    fi

    echo -e "\e[35mNouvelle version de WG-Easy disponible : $distant_version (actuelle : ${local_version:-inconnue})\e[0m"
    read -p $'Mettre à jour maintenant ? (o/N) : ' CONFIRM_UPDATE
    [[ "${CONFIRM_UPDATE,,}" == "o" ]] || { msg_info "Mise à jour annulée."; return 0; }

    # Sauvegarde avant toute modification
    local backup_dir="${USER_HOME:-$HOME}/wg-easy-backup-$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$backup_dir"
    cp -r "$DOCKER_WG_DIR" "$backup_dir/" 2>/dev/null
    msg_success "Sauvegarde du dossier docker-wireguard réalisée dans $backup_dir"

    sed -i "s|image: ghcr.io/wg-easy/wg-easy:.*|image: ghcr.io/wg-easy/wg-easy:$distant_version|" "$DOCKER_COMPOSE_FILE"
    echo -e "\e[34mTéléchargement de la nouvelle image et redémarrage...\e[0m"
    if compose pull && compose down && compose up -d; then
        echo "$distant_version" > "$WG_EASY_VERSION_FILE"
        WG_EASY_UPDATE_AVAILABLE=0
        msg_success "Service Wireguard relancé avec la version $distant_version !"
    else
        msg_error "Échec de la mise à jour. Restauration du docker-compose.yml..."
        cp "$backup_dir/$(basename "$DOCKER_WG_DIR")/docker-compose.yml" "$DOCKER_COMPOSE_FILE"
        compose up -d
        return 1
    fi
}
