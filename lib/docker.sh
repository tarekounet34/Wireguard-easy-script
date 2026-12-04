#!/bin/bash
# Gestion du service wg-easy : configuration, cycle de vie, mise à jour,
# ports, journaux, sauvegarde et restauration du volume.
# Aucun effet de bord au chargement : admin_menu.sh réutilise aussi ce module.

WG_CONTAINER="wg-easy"
WG_IMAGE_REPO="ghcr.io/wg-easy/wg-easy"
WG_DEFAULT_VERSION="15.2.2"
WG_DEFAULT_WEB_PORT=51821
WG_DEFAULT_UDP_PORT=51820
WG_BACKUP_KEEP=10

# Chemins pour un dossier personnel donné (compatibles avec les versions précédentes)
wg_set_paths() {
    local home="${1:-$(real_user_home)}"
    DOCKER_WG_DIR="$home/docker-wireguard"
    DOCKER_COMPOSE_FILE="$DOCKER_WG_DIR/docker-compose.yml"
    WG_BACKUP_DIR="$DOCKER_WG_DIR/backups"
}

compose() { compose_file "$DOCKER_COMPOSE_FILE" "$@"; }

##############################
#   LECTURE DE L'ÉTAT        #
##############################

wg_is_configured() { [[ -f "$DOCKER_COMPOSE_FILE" ]]; }

# running | exited | created | restarting | ... ou vide si absent
wg_status() { docker inspect -f '{{.State.Status}}' "$WG_CONTAINER" 2>/dev/null; }

wg_uptime_seconds() {
    local started
    started="$(docker inspect -f '{{.State.StartedAt}}' "$WG_CONTAINER" 2>/dev/null)" || return 1
    started="$(date -d "$started" +%s 2>/dev/null)" || return 1
    echo $(( $(date +%s) - started ))
}

wg_compose_value() {
    # $1 = expression sed qui extrait la valeur dans \1
    [[ -f "${2:-$DOCKER_COMPOSE_FILE}" ]] || return 1
    sed -n "$1" "${2:-$DOCKER_COMPOSE_FILE}" | head -n1
}
wg_web_port()  { wg_compose_value 's/^[[:space:]]*-[[:space:]]*PORT=\([0-9]*\).*/\1/p' "$@"; }
wg_udp_port()  { wg_compose_value 's/.*"\([0-9]*\):[0-9]*\/udp".*/\1/p' "$@"; }
wg_insecure()  { wg_compose_value 's/^[[:space:]]*-[[:space:]]*INSECURE=\([a-z]*\).*/\1/p' "$@"; }
wg_image()     { wg_compose_value 's/^[[:space:]]*image:[[:space:]]*\([^[:space:]]*wg-easy[^[:space:]]*\).*/\1/p' "$@"; }

# Version installée : image du container, sinon celle du docker-compose.yml
wg_local_version() {
    local image
    image="$(docker inspect -f '{{.Config.Image}}' "$WG_CONTAINER" 2>/dev/null)"
    [[ -n "$image" ]] || image="$(wg_image)"
    [[ "$image" == *:* ]] && echo "${image##*:}"
}

# Dernière version validée par le projet (fichier WG_EASY_VERSION du dépôt)
wg_remote_version() {
    fetch_url "$RAW_BASE_URL/$BRANCH/WG_EASY_VERSION" | head -n1 | tr -d '\r\n '
}

# Nom du volume monté sur /etc/wireguard
wg_volume() {
    local vol
    vol="$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/etc/wireguard"}}{{.Name}}{{end}}{{end}}' "$WG_CONTAINER" 2>/dev/null)"
    echo "${vol:-$(basename "$DOCKER_WG_DIR")_etc_wireguard}"
}

wg_web_url() {
    local scheme="http" ip
    [[ "$(wg_insecure)" == "false" ]] && scheme="https"
    ip="$(primary_ip)"
    echo "$scheme://${ip:-localhost}:$(wg_web_port)"
}

##############################
#   GÉNÉRATION DU COMPOSE    #
##############################

# wg_write_compose FICHIER VERSION PORT_WEB PORT_UDP INSECURE(true|false)
wg_write_compose() {
    local file="$1" version="$2" web="$3" udp="$4" insecure="$5"
    cat > "$file" <<EOF
volumes:
  etc_wireguard:

services:
  wg-easy:
    environment:
      - PORT=$web
      - INSECURE=$insecure

    image: $WG_IMAGE_REPO:$version
    container_name: $WG_CONTAINER
    networks:
      wg:
        ipv4_address: 10.42.42.42
        ipv6_address: fdcc:ad94:bacf:61a3::2a
    volumes:
      - etc_wireguard:/etc/wireguard
      - /lib/modules:/lib/modules:ro
    ports:
      - "$udp:$udp/udp"
      - "$web:$web/tcp"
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
}

# Demande un port valide et libre ; écrit le port sur stdout
_wg_ask_port() {
    local title="$1" text="$2" default="$3" proto="$4" current="${5:-}" port
    while true; do
        port="$(ui_input "$title" "$text" "$default")" || return 1
        if ! validate_port "$port"; then
            ui_error "$title" "Port invalide : « $port » (1-65535)."
        elif [[ "$port" != "$current" ]] && port_in_use "$port" "$proto"; then
            ui_error "$title" "Le port $port/$proto est déjà utilisé sur cette machine."
        else
            echo "$port"; return 0
        fi
        default="$port"
    done
}

##############################
#   CONFIGURATION INITIALE   #
##############################

wg_init() {
    local title="Configuration initiale"
    if ! mkdir -p "$DOCKER_WG_DIR" 2>/dev/null || [[ ! -w "$DOCKER_WG_DIR" ]]; then
        ui_error "$title" "Impossible d'écrire dans $DOCKER_WG_DIR.\n\nDemandez à l'administrateur :\n  chown -R $(id -un): \"$DOCKER_WG_DIR\""
        return 1
    fi

    local version web udp insecure="true" scheme="http"
    version="$(wg_remote_version)"; version="${version:-$WG_DEFAULT_VERSION}"
    web="$(_wg_ask_port "$title" "Port de l'interface web (TCP) :" "$WG_DEFAULT_WEB_PORT" tcp)" || return 0
    udp="$(_wg_ask_port "$title" "Port WireGuard (UDP), à rediriger sur votre box :" "$WG_DEFAULT_UDP_PORT" udp)" || return 0
    if [[ "$web" == "$udp" ]]; then
        ui_error "$title" "Les deux ports doivent être différents."
        return 1
    fi

    if ui_yesno "$title" "L'interface web sera-t-elle servie derrière un reverse proxy HTTPS (Caddy, Nginx, Traefik...) ?\n\nwg-easy v15 refuse les connexions HTTP quand INSECURE=false : répondez Non si vous accédez à l'interface directement par son IP."; then
        insecure="false"; scheme="https"
    fi

    local summary="Image : $WG_IMAGE_REPO:$version
Interface web : $scheme://$(primary_ip):$web
WireGuard : port $udp/udp
Dossier : $DOCKER_WG_DIR"
    [[ "$insecure" == "true" ]] && summary+="\n\n❗ Interface web en HTTP non chiffré : n'exposez pas le port $web sur Internet."
    ui_yesno "$title" "$summary\n\nCréer la configuration ?" oui || return 0

    if ! wg_write_compose "$DOCKER_COMPOSE_FILE" "$version" "$web" "$udp" "$insecure"; then
        rm -f "$DOCKER_COMPOSE_FILE"
        ui_error "$title" "Écriture de $DOCKER_COMPOSE_FILE impossible."
        return 1
    fi
    log_msg INFO "compose créé : $version web=$web udp=$udp insecure=$insecure"

    if ui_yesno "$title" "Configuration créée.\n\nDémarrer le service maintenant ?" oui; then
        wg_start
    fi
}

##############################
#   CYCLE DE VIE             #
##############################

wg_start() {
    if ui_run "Démarrage de WireGuard" compose up -d; then
        ui_ok "Service démarré" "Interface web : $(wg_web_url)"
    fi
}
wg_stop()    { ui_yesno "Arrêt" "Arrêter le service WireGuard ?\n\nLes clients VPN connectés seront déconnectés." && ui_run "Arrêt de WireGuard" compose down; }
wg_restart() { ui_run "Redémarrage de WireGuard" compose restart; }

wg_logs() {
    local tmp
    tmp="$(mktemp)" || return 1
    if docker logs --tail 300 --timestamps "$WG_CONTAINER" > "$tmp" 2>&1; then
        ui_textfile "Journaux wg-easy (300 dernières lignes)" "$tmp"
    else
        ui_error "Journaux" "Container $WG_CONTAINER introuvable."
    fi
    rm -f "$tmp"
}

wg_test_access() {
    local port code result
    port="$(wg_web_port)"
    code="$(curl -s -o /dev/null -m 5 -w '%{http_code}' "http://127.0.0.1:$port" 2>/dev/null)"
    if [[ "$code" =~ ^[23] ]]; then
        result="✅ L'interface web répond (HTTP $code)."
    elif [[ "$(wg_insecure)" == "false" && "$code" =~ ^[4] ]]; then
        result="✅ L'interface répond (HTTP $code) : normal en mode HTTPS via reverse proxy."
    else
        result="❌ Pas de réponse sur le port $port (code : ${code:-aucun}).\nVérifiez que le service est démarré."
    fi
    ui_msg "Test d'accès" "$result

Adresse locale : $(wg_web_url)
Port WireGuard : $(wg_udp_port)/udp (à rediriger sur votre box vers $(primary_ip))"
}

##############################
#   MISE À JOUR              #
##############################

_wg_pull_and_up() { compose pull && compose up -d; }

wg_update_container() {
    local title="Mise à jour du container" local_v remote_v
    local_v="$(wg_local_version)"
    remote_v="$(wg_remote_version)"
    if [[ -z "$remote_v" ]]; then
        ui_error "$title" "Impossible de récupérer la dernière version de wg-easy.

$(fetch_error_reason "$RAW_BASE_URL/$BRANCH/WG_EASY_VERSION")"
        return 1
    fi
    if [[ -n "$local_v" ]] && ! version_gt "$remote_v" "$local_v"; then
        ui_ok "$title" "Le container est déjà à jour ($local_v)."
        return 0
    fi
    ui_yesno "$title" "Nouvelle version : $remote_v (actuelle : ${local_v:-inconnue}).\n\nUne sauvegarde du volume sera faite avant la mise à jour.\n\nMettre à jour maintenant ?" oui || return 0

    if docker volume inspect "$(wg_volume)" >/dev/null 2>&1 && ! wg_backup auto; then
        ui_yesno "$title" "La sauvegarde a échoué. Continuer quand même ?" || return 1
    fi

    cp "$DOCKER_COMPOSE_FILE" "$DOCKER_COMPOSE_FILE.bak"
    sed -i "s|image: $WG_IMAGE_REPO:.*|image: $WG_IMAGE_REPO:$remote_v|" "$DOCKER_COMPOSE_FILE"
    if ui_run "Mise à jour vers $remote_v" _wg_pull_and_up; then
        log_msg INFO "wg-easy mis à jour : ${local_v:-?} -> $remote_v"
        ui_ok "$title" "wg-easy $remote_v est en service."
    else
        mv -f "$DOCKER_COMPOSE_FILE.bak" "$DOCKER_COMPOSE_FILE"
        compose up -d >/dev/null 2>&1
        ui_error "$title" "Échec : le docker-compose.yml précédent a été restauré."
        return 1
    fi
}

# Mise à jour sans interface (consigne de la console), en root.
# Écrit une ligne de résultat « ok: ... » ou « echec: ... » sur stdout.
wg_apply_version() {
    local target="$1" current owner file
    [[ "$target" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "echec: version invalide"; return 1; }
    current="$(wg_local_version)"
    if [[ -n "$current" ]] && ! version_gt "$target" "$current"; then
        echo "ok: deja $current"; return 0
    fi
    owner="$(stat -c %U "$DOCKER_WG_DIR" 2>/dev/null || echo root)"
    if docker volume inspect "$(wg_volume)" >/dev/null 2>&1; then
        mkdir -p "$WG_BACKUP_DIR" && chmod 700 "$WG_BACKUP_DIR"
        file="$WG_BACKUP_DIR/wg-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
        if ! wg_volume_backup "$(wg_volume)" "$(wg_image)" "$file"; then
            echo "echec: sauvegarde impossible, rien n'a ete modifie"; return 1
        fi
        chmod 600 "$file"; cp "$DOCKER_COMPOSE_FILE" "${file%.tar.gz}.compose.yml"
        chown -R "$owner:" "$WG_BACKUP_DIR"
    fi
    cp "$DOCKER_COMPOSE_FILE" "$DOCKER_COMPOSE_FILE.bak"
    sed -i "s|image: $WG_IMAGE_REPO:.*|image: $WG_IMAGE_REPO:$target|" "$DOCKER_COMPOSE_FILE"
    chown "$owner:" "$DOCKER_COMPOSE_FILE" "$DOCKER_COMPOSE_FILE.bak"
    if compose pull -q && compose up -d; then
        log_msg INFO "wg-easy ${current:-?} -> $target (console)"
        echo "ok: ${current:-?} -> $target"
    else
        mv -f "$DOCKER_COMPOSE_FILE.bak" "$DOCKER_COMPOSE_FILE"
        compose up -d >/dev/null 2>&1
        log_msg ERROR "wg-easy -> $target echoue, retour a ${current:-?}"
        echo "echec: mise a jour impossible, retour a ${current:-?}"; return 1
    fi
}

##############################
#   PORTS                    #
##############################

wg_change_ports() {
    local title="Ports" choice web udp new
    web="$(wg_web_port)"; udp="$(wg_udp_port)"
    choice="$(ui_menu "$title" "Port web : $web/tcp\nPort WireGuard : $udp/udp" \
        1 "Changer le port de l'interface web" \
        2 "Changer le port WireGuard")" || return 0

    case "$choice" in
        1)
            new="$(_wg_ask_port "$title" "Nouveau port web (TCP) :" "$web" tcp "$web")" || return 0
            [[ "$new" == "$web" ]] && return 0
            cp "$DOCKER_COMPOSE_FILE" "$DOCKER_COMPOSE_FILE.bak"
            sed -i -e "s/^\([[:space:]]*-[[:space:]]*PORT=\)$web/\1$new/" \
                   -e "s/\"$web:$web\/tcp\"/\"$new:$new\/tcp\"/" "$DOCKER_COMPOSE_FILE"
            ;;
        2)
            new="$(_wg_ask_port "$title" "Nouveau port WireGuard (UDP) :" "$udp" udp "$udp")" || return 0
            [[ "$new" == "$udp" ]] && return 0
            cp "$DOCKER_COMPOSE_FILE" "$DOCKER_COMPOSE_FILE.bak"
            sed -i "s/\"$udp:$udp\/udp\"/\"$new:$new\/udp\"/" "$DOCKER_COMPOSE_FILE"
            ui_msg "$title" "❗ Modifiez aussi le port dans l'interface web wg-easy\n(Administration → Interface → Port), puis la redirection sur votre box.\n\nLes configurations clients devront être réimportées."
            ;;
    esac
    log_msg INFO "ports modifiés (web=$(wg_web_port) udp=$(wg_udp_port))"
    if [[ -n "$(wg_status)" ]] && ui_yesno "$title" "Appliquer maintenant (recréation du container) ?" oui; then
        ui_run "Application des ports" compose up -d
    fi
}

##############################
#   SAUVEGARDE / RESTAURATION
##############################

# wg_volume_backup VOLUME IMAGE FICHIER : archive le contenu du volume.
# Le flux passe par stdout : le fichier appartient à l'utilisateur, pas à root.
wg_volume_backup() {
    local volume="$1" image="$2" file="$3"
    docker image inspect "$image" >/dev/null 2>&1 || docker pull -q "$image" >/dev/null || return 1
    docker run --rm --entrypoint tar -v "$volume:/data:ro" "$image" czf - -C /data . > "$file" \
        && [[ -s "$file" ]] || { rm -f "$file"; return 1; }
}

# wg_volume_restore VOLUME IMAGE FICHIER : remplace le contenu du volume
wg_volume_restore() {
    local volume="$1" image="$2" file="$3"
    docker run --rm -i --entrypoint sh -v "$volume:/data" "$image" \
        -c 'find /data -mindepth 1 -delete && tar xzf - -C /data' < "$file"
}

wg_list_backups() {
    ls -1t "$WG_BACKUP_DIR"/wg-backup-*.tar.gz 2>/dev/null
}

# wg_backup [auto] : en mode auto, pas de message de succès
wg_backup() {
    local mode="${1:-}" image volume file
    image="$(wg_image)"; volume="$(wg_volume)"
    if ! docker volume inspect "$volume" >/dev/null 2>&1; then
        [[ "$mode" == "auto" ]] || ui_error "Sauvegarde" "Volume $volume introuvable : rien à sauvegarder."
        return 1
    fi
    mkdir -p "$WG_BACKUP_DIR" && chmod 700 "$WG_BACKUP_DIR"
    file="$WG_BACKUP_DIR/wg-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
    if ! wg_volume_backup "$volume" "$image" "$file"; then
        [[ "$mode" == "auto" ]] || ui_error "Sauvegarde" "Échec de la sauvegarde du volume $volume."
        return 1
    fi
    chmod 600 "$file"
    cp "$DOCKER_COMPOSE_FILE" "${file%.tar.gz}.compose.yml"

    # Rotation : on garde les WG_BACKUP_KEEP plus récentes
    local old
    wg_list_backups | tail -n +$(( WG_BACKUP_KEEP + 1 )) | while read -r old; do
        rm -f "$old" "${old%.tar.gz}.compose.yml"
    done
    log_msg INFO "sauvegarde : $file"
    [[ "$mode" == "auto" ]] || ui_ok "Sauvegarde" "Sauvegarde créée :\n$file ($(du -h "$file" | cut -f1))\n\nElle contient les clients, clés et réglages wg-easy.\nLes $WG_BACKUP_KEEP plus récentes sont conservées."
}

_wg_do_restore() {
    compose stop 2>/dev/null
    compose up --no-start || return 1   # recrée le volume s'il a été supprimé
    wg_volume_restore "$1" "$2" "$3" || return 1
    compose up -d
}

wg_restore() {
    local title="Restauration" backups=() items=() f i choice file image volume
    mapfile -t backups < <(wg_list_backups)
    if (( ${#backups[@]} == 0 )); then
        ui_msg "$title" "Aucune sauvegarde dans $WG_BACKUP_DIR."
        return 0
    fi
    for i in "${!backups[@]}"; do
        f="$(basename "${backups[i]}" .tar.gz)"; f="${f#wg-backup-}"
        items+=("$((i + 1))" "${f:6:2}/${f:4:2}/${f:0:4} ${f:9:2}:${f:11:2}:${f:13:2}  ($(du -h "${backups[i]}" | cut -f1))")
    done
    choice="$(ui_menu "$title" "Choisissez la sauvegarde à restaurer :" "${items[@]}")" || return 0
    file="${backups[choice - 1]}"

    ui_yesno "$title" "❗ Les clients et réglages actuels seront REMPLACÉS par ceux de la sauvegarde :\n$(basename "$file")\n\nUne sauvegarde de l'état actuel est faite avant.\n\nContinuer ?" || return 0

    # Copie de travail : la rotation de la sauvegarde préalable peut supprimer la plus ancienne
    local work safety=""
    work="$(mktemp)" || return 1
    cp "$file" "$work"
    image="$(wg_image)"; volume="$(wg_volume)"
    if docker volume inspect "$volume" >/dev/null 2>&1; then
        if wg_backup auto; then
            safety="$(wg_list_backups | head -n1)"
        elif ! ui_yesno "$title" "❗ La sauvegarde de l'état actuel a échoué.\n\nEn continuant, les clients actuels seront perdus si la restauration échoue.\n\nContinuer quand même ?"; then
            rm -f "$work"; return 1
        fi
    fi
    if ui_run "Restauration" _wg_do_restore "$volume" "$image" "$work"; then
        log_msg INFO "restauration : $file"
        ui_ok "$title" "Sauvegarde restaurée et service relancé."
    elif [[ -n "$safety" ]] && _wg_do_restore "$volume" "$image" "$safety" >/dev/null 2>&1; then
        log_msg ERROR "restauration de $file échouée, état précédent remis"
        ui_error "$title" "La restauration a échoué : l'état précédent a été remis en place."
    else
        ui_error "$title" "La restauration a échoué. Une sauvegarde de l'état précédent se trouve dans $WG_BACKUP_DIR."
    fi
    rm -f "$work"
}
