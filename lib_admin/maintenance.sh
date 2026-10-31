#!/bin/bash
# Maintenance du système

maintenance_menu() {
    local choice upgradable
    while true; do
        upgradable="$(apt list --upgradable 2>/dev/null | grep -c upgradable)"
        choice="$(ui_menu "Système" "Paquets à mettre à jour (dernier apt update) : $upgradable$( [[ -f /var/run/reboot-required ]] && echo '\n⚠️  Redémarrage requis')" \
            update   "⬆️  Mettre à jour le système" \
            clean    "🧹 Nettoyer (paquets et images Docker inutilisés)" \
            hostname "🏷️  Changer le nom de la machine" \
            log      "📜 Journal du script")" || return 0
        case "$choice" in
            update)   full_system_update ;;
            clean)    system_cleanup ;;
            hostname) change_hostname ;;
            log)      [[ -f "$LOG_FILE" ]] && ui_textfile "Journal ($LOG_FILE)" <(tail -n 300 "$LOG_FILE") \
                          || ui_msg "Journal" "Journal vide." ;;
        esac
    done
}

_system_upgrade() {
    export DEBIAN_FRONTEND=noninteractive
    apt-get update && apt-get -y -o Dpkg::Options::=--force-confold full-upgrade && apt-get -y autoremove
}

full_system_update() {
    ui_yesno "Mise à jour" "Mettre à jour tous les paquets du système ?" oui || return 0
    ui_run "Mise à jour du système" _system_upgrade || return 1
    if [[ -f /var/run/reboot-required ]] \
        && ui_yesno "Mise à jour" "Un redémarrage est nécessaire pour terminer la mise à jour.\nRedémarrer maintenant ?"; then
        log_msg INFO "redémarrage après mise à jour"
        systemctl reboot
    fi
}

_system_cleanup() {
    apt-get -y autoremove && apt-get -y autoclean
    if has_cmd docker; then
        echo; echo "Images Docker inutilisées :"
        docker image prune -af
    fi
}

system_cleanup() {
    ui_yesno "Nettoyage" "Supprimer les paquets devenus inutiles et les images Docker non utilisées par un container ?\n\n(Les volumes et donc les clients WireGuard ne sont pas touchés.)" oui || return 0
    ui_run "Nettoyage" _system_cleanup
}
