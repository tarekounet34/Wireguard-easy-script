#!/bin/bash
# Docker : installation, état, et réinitialisation de WireGuard

WG_RESET_VOLUME="docker-wireguard_etc_wireguard"

_docker_install_debian() {
    local codename arch
    codename="$(. /etc/os-release && echo "${VERSION_CODENAME:-}")"
    arch="$(dpkg --print-architecture)"
    [[ -n "$codename" ]] || { echo "Version de Debian non détectée"; return 1; }
    export DEBIAN_FRONTEND=noninteractive
    apt-get update \
        && apt-get install -y ca-certificates curl sudo \
        && install -m 0755 -d /etc/apt/keyrings \
        && curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc \
        && chmod a+r /etc/apt/keyrings/docker.asc \
        && echo "deb [arch=$arch signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian $codename stable" \
            > /etc/apt/sources.list.d/docker.list \
        && apt-get update \
        && apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin \
        && systemctl enable --now docker \
        && docker --version && docker compose version
}

install_docker() {
    if ! has_cmd apt-get; then
        ui_error "Docker" "Installation automatique disponible uniquement sur Debian."
        return 1
    fi
    ui_run "Installation de Docker (dépôt officiel)" _docker_install_debian
}

# Au démarrage : propose d'installer Docker, ou de démarrer le service
check_and_install_docker() {
    if ! has_cmd docker; then
        ui_yesno "Docker" "Docker n'est pas installé : il est nécessaire pour WireGuard.\n\nL'installer maintenant depuis le dépôt officiel Docker ?" oui \
            && install_docker
        return
    fi
    if ! docker info >/dev/null 2>&1; then
        ui_yesno "Docker" "Docker est installé mais le service ne répond pas.\n\nLe démarrer ?" oui \
            && ui_run "Démarrage de Docker" systemctl enable --now docker
    fi
}

docker_status_text() {
    if ! has_cmd docker; then echo "Docker : non installé"; return; fi
    local wg
    wg="$(docker inspect -f '{{.State.Status}} • {{.Config.Image}}' wg-easy 2>/dev/null)"
    printf 'Docker %s • service %s\nwg-easy : %s' \
        "$(docker version --format '{{.Server.Version}}' 2>/dev/null || echo '?')" \
        "$(systemctl is-active docker 2>/dev/null)" "${wg:-absent}"
}

docker_admin_menu() {
    local choice
    while true; do
        choice="$(ui_menu "Docker et WireGuard" "$(docker_status_text)" \
            install "📦 Installer / réparer Docker" \
            reset   "♻️  Réinitialiser WireGuard (RAZ)" \
            ps      "📋 Containers en cours")" || return 0
        case "$choice" in
            install) install_docker ;;
            reset)   reset_user_docker_wireguard ;;
            ps)      ui_text "Containers" "$(docker ps -a --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}' 2>&1)" ;;
        esac
    done
}

# Supprime les stacks docker-wireguard de tous les comptes et le volume partagé
_wg_reset() {
    local dir cid
    for dir in "$@"; do
        echo "▶ $dir"
        compose_file "$dir/docker-compose.yml" down 2>&1 | sed 's/^/   /'
        rm -f "$dir/docker-compose.yml" "$dir/docker-compose.yml.bak"
    done
    for cid in $(docker ps -aq); do
        if docker inspect -f '{{range .Mounts}}{{.Name}} {{end}}' "$cid" 2>/dev/null | grep -qw "$WG_RESET_VOLUME"; then
            docker rm -f "$cid"
        fi
    done
    if docker volume inspect "$WG_RESET_VOLUME" >/dev/null 2>&1; then
        docker volume rm "$WG_RESET_VOLUME"
    fi
}

reset_user_docker_wireguard() {
    local title="Réinitialisation WireGuard" u home dirs=() confirm
    while read -r u; do
        home="$(user_home "$u")"
        [[ -f "$home/docker-wireguard/docker-compose.yml" ]] && dirs+=("$home/docker-wireguard")
    done < <(list_login_accounts)
    if (( ${#dirs[@]} == 0 )) && ! docker volume inspect "$WG_RESET_VOLUME" >/dev/null 2>&1; then
        ui_msg "$title" "Aucune configuration WireGuard trouvée."
        return 0
    fi

    if docker volume inspect "$WG_RESET_VOLUME" >/dev/null 2>&1 \
        && ui_yesno "$title" "Sauvegarder les clients WireGuard avant la réinitialisation ?\n(archive dans /root)" oui; then
        local file="/root/wg-easy-backup-$(date +%Y%m%d-%H%M%S).tar.gz" image
        image="$(docker inspect -f '{{.Config.Image}}' wg-easy 2>/dev/null)"
        if wg_volume_backup "$WG_RESET_VOLUME" "${image:-$WG_IMAGE_REPO:$WG_DEFAULT_VERSION}" "$file"; then
            chmod 600 "$file"
            ui_ok "$title" "Sauvegarde : $file\n\nPour la restaurer : copiez-la dans ~/docker-wireguard/backups/ de l'utilisateur, sous un nom wg-backup-AAAAMMJJ-HHMMSS.tar.gz, puis utilisez « Restaurer » dans son menu."
        else
            ui_yesno "$title" "La sauvegarde a échoué. Continuer quand même ?" || return 1
        fi
    fi

    confirm="$(ui_input "$title" "⚠️  Seront supprimés définitivement :\n  • les containers wg-easy et le volume $WG_RESET_VOLUME (clients, clés)\n  • les docker-compose.yml de : ${dirs[*]:-aucun}\n\nTapez RAZ WIREGUARD pour confirmer :")" || return 0
    if [[ "$confirm" != "RAZ WIREGUARD" ]]; then
        ui_msg "$title" "Confirmation incorrecte : opération annulée."
        return 0
    fi
    log_msg WARN "RAZ WireGuard : ${dirs[*]}"
    ui_run "$title" _wg_reset "${dirs[@]}"
}
