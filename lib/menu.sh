#!/bin/bash
# Menu principal de config_wg.sh (compte utilisateur)

WG_REMOTE_VERSION=""

wg_app_init() {
    ui_init
    wg_set_paths "$(real_user_home)"
    if ! has_cmd docker; then
        ui_error "Docker absent" "Docker n'est pas installé.\nDemandez à l'administrateur de lancer admin_menu.sh."
        exit 1
    fi
    if ! docker info >/dev/null 2>&1; then
        ui_error "Docker inaccessible" "Le démon Docker ne répond pas, ou le compte $(id -un) n'est pas dans le groupe docker.\n\nAdministrateur : usermod -aG docker $(id -un)\npuis reconnectez-vous."
        exit 1
    fi
    # Interrogé une seule fois par lancement (et non à chaque affichage du menu)
    WG_REMOTE_VERSION="$(wg_remote_version)"
}

wg_status_text() {
    local status uptime local_v text
    if ! wg_is_configured; then
        echo "Service non configuré.\nCommencez par la configuration initiale."
        return
    fi
    status="$(wg_status)"
    case "$status" in
        running)
            uptime="$(wg_uptime_seconds)" && uptime=" depuis $(format_duration "$uptime")"
            text="● ACTIF${uptime:-}" ;;
        exited)  text="■ ARRÊTÉ" ;;
        created) text="◌ CRÉÉ (non démarré)" ;;
        "")      text="○ Container absent" ;;
        *)       text="⚠ État : $status" ;;
    esac
    local_v="$(wg_local_version)"
    text+="\nwg-easy ${local_v:-?}"
    if [[ -n "$WG_REMOTE_VERSION" && -n "$local_v" ]] && version_gt "$WG_REMOTE_VERSION" "$local_v"; then
        text+="  →  $WG_REMOTE_VERSION disponible"
    fi
    text+="\nWeb : $(wg_web_url)   VPN : $(wg_udp_port)/udp"
    echo "$text"
}

main_menu() {
    local items choice running update_flag=""
    while true; do
        items=()
        if ! wg_is_configured; then
            items+=(init "🛠️  Configuration initiale")
        else
            running=0; [[ "$(wg_status)" == "running" ]] && running=1
            if (( running )); then
                items+=(stop "⏹️  Arrêter le service" restart "🔄 Redémarrer le service")
            else
                items+=(start "▶️  Démarrer le service")
            fi
            update_flag=""
            if [[ -n "$WG_REMOTE_VERSION" ]] && version_gt "$WG_REMOTE_VERSION" "$(wg_local_version)"; then
                update_flag="  ⚡ $WG_REMOTE_VERSION disponible"
            fi
            items+=(update "⬆️  Mettre à jour le container$update_flag"
                    test   "🌐 Tester l'accès / afficher l'adresse"
                    logs   "📜 Voir les journaux"
                    ports  "🔌 Changer les ports"
                    backup "💾 Sauvegarder les clients et réglages"
                    restore "♻️  Restaurer une sauvegarde")
        fi
        items+=(changelog "📋 Nouveautés du script" quit "🚪 Quitter")

        choice="$(ui_menu "WireGuard" "$(echo -e "$(wg_status_text)")" "${items[@]}")" || choice="quit"
        case "$choice" in
            init)      wg_init ;;
            start)     wg_start ;;
            stop)      wg_stop ;;
            restart)   wg_restart ;;
            update)    wg_update_container ;;
            test)      wg_test_access ;;
            logs)      wg_logs ;;
            ports)     wg_change_ports ;;
            backup)    wg_backup ;;
            restore)   wg_restore ;;
            changelog) show_changelog ;;
            quit)
                ui_yesno "Quitter" "Quitter le gestionnaire WireGuard ?" oui && { clear; exit 0; } ;;
        esac
    done
}

show_changelog() {
    if [[ -f "$SCRIPT_DIR/CHANGELOG.md" ]]; then
        ui_textfile "Changelog" "$SCRIPT_DIR/CHANGELOG.md"
    else
        ui_error "Changelog" "Fichier CHANGELOG.md introuvable."
    fi
}
