#!/bin/bash
# Initialisation et menu principal de admin_menu.sh

admin_init() {
    # whiptail est fourni par Debian (priorité « important ») mais peut manquer
    has_cmd whiptail || apt_install whiptail >/dev/null 2>&1
    ui_init
    log_msg INFO "ouverture du menu d'administration"
    check_and_install_docker
    if [[ -n "$DIST_URL" ]]; then
        [[ -f "/etc/systemd/system/$REPORT_UNIT.timer" ]] || report_timer_install
        send_report >/dev/null 2>&1   # rapide (10 s max) : l'état affiché est à jour
    fi
}

system_summary() {
    local os uptime_s
    os="$(. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME")"
    uptime_s="$(cut -d. -f1 /proc/uptime 2>/dev/null)"
    printf '%s • %s\nIP %s • actif depuis %s\n%s' \
        "$(hostname)" "${os:-GNU/Linux}" "$(primary_ip)" "$(format_duration "${uptime_s:-0}")" \
        "$(console_status_text)"
}

admin_main_menu() {
    local choice
    while true; do
        choice="$(ui_menu "Administration" "$(system_summary)" \
            users    "👥 Utilisateurs" \
            wireguard "🐳 Docker et WireGuard" \
            system   "🔄 Système (mises à jour, nom de la machine, journal)" \
            network  "🌐 Réseau" \
            ssh      "🔐 SSH et clés" \
            security "🛡️  Pare-feu et sécurité" \
            power    "⚡ Alimentation" \
            quit     "🚪 Quitter")" || choice="quit"
        case "$choice" in
            users)     user_management_menu ;;
            wireguard) docker_admin_menu ;;
            system)    maintenance_menu ;;
            network)   network_menu ;;
            ssh)       ssh_menu ;;
            security)  security_menu ;;
            power)     power_menu ;;
            quit)      admin_exit_menu ;;
        esac
    done
}

admin_exit_menu() {
    local session_label="Fermer la session locale" choice
    in_ssh_session && session_label="Fermer la session SSH"
    choice="$(ui_menu "Quitter" "Que voulez-vous faire ?" \
        script  "Quitter le script" \
        session "$session_label")" || return 0
    clear
    case "$choice" in
        script) exit 0 ;;
        session) close_login_session ;;
    esac
}

# Termine la session de connexion entière (et pas seulement le processus parent,
# qui peut être sudo, tmux ou un autre script)
close_login_session() {
    log_msg INFO "fermeture de session"
    if [[ -n "${XDG_SESSION_ID:-}" ]] && loginctl terminate-session "$XDG_SESSION_ID" 2>/dev/null; then
        exit 0
    fi
    kill -HUP "$(ps -o sid= -p $$ | tr -d ' ')" 2>/dev/null
    exit 0
}
