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
            token    "🔑 Jeton GitHub (dépôt privé) : $(token_status)" \
            log     "📜 Journal du script")" || return 0
        case "$choice" in
            update)   full_system_update ;;
            clean)    system_cleanup ;;
            hostname) change_hostname ;;
            token)    token_menu ;;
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

##############################
#   JETON GITHUB             #
##############################

SYSTEM_TOKEN_FILE="/etc/wireguard-easy-script/token"
USER_TOKEN_REL=".config/wireguard-easy-script/token"

token_status() { [[ -s "$SYSTEM_TOKEN_FILE" ]] && echo "configuré" || echo "absent"; }

# Vrai si le jeton donne accès au dépôt
token_test() {
    WG_GITHUB_TOKEN="$1" fetch_url "$RAW_BASE_URL/$BRANCH/version.txt" | grep -qE '^[0-9]+\.[0-9]+'
}

# Copie le jeton système chez chaque compte qui a le gestionnaire WireGuard
token_sync_users() {
    local u home n=0
    while read -r u; do
        home="$(user_home "$u")"
        [[ -d "$home/$USER_SCRIPT_DIRNAME" ]] || continue
        if [[ -s "$SYSTEM_TOKEN_FILE" ]]; then
            install -d -m 700 -o "$u" -g "$(id -gn "$u")" "$home/.config" "$home/.config/wireguard-easy-script"
            install -m 600 -o "$u" -g "$(id -gn "$u")" "$SYSTEM_TOKEN_FILE" "$home/$USER_TOKEN_REL"
        else
            rm -f "$home/$USER_TOKEN_REL"
        fi
        n=$((n + 1))
    done < <(list_human_users)
    echo "$n"
}

token_menu() {
    local choice token n
    choice="$(ui_menu "Jeton GitHub" "Le dépôt étant privé, les mises à jour du script et la vérification
de la version wg-easy utilisent un jeton GitHub en lecture seule.

Jeton : $(token_status)" \
        set    "Enregistrer / remplacer le jeton" \
        test   "Tester l'accès au dépôt" \
        remove "Supprimer le jeton")" || return 0
    case "$choice" in
        set)
            token="$(ui_password "Jeton GitHub" "Collez le jeton (fine-grained, dépôt Wireguard-easy-script, droit Contents : Read-only) :")" || return 0
            token="$(tr -d '\r\n ' <<< "$token")"
            [[ -n "$token" ]] || return 0
            if ! token_test "$token"; then
                ui_error "Jeton GitHub" "Ce jeton ne donne pas accès au dépôt.\n\n$(WG_GITHUB_TOKEN="$token" fetch_error_reason "$RAW_BASE_URL/$BRANCH/version.txt")"
                return 1
            fi
            install -d -m 700 "$(dirname "$SYSTEM_TOKEN_FILE")"
            (umask 077; printf '%s\n' "$token" > "$SYSTEM_TOKEN_FILE")
            n="$(token_sync_users)"
            log_msg INFO "jeton GitHub enregistré (copié chez $n compte(s))"
            ui_ok "Jeton GitHub" "Jeton valide et enregistré.\nCopié chez $n compte(s) ayant le gestionnaire WireGuard."
            ;;
        test)
            if [[ ! -s "$SYSTEM_TOKEN_FILE" ]]; then
                ui_msg "Jeton GitHub" "Aucun jeton enregistré."
            elif token_test "$(cat "$SYSTEM_TOKEN_FILE")"; then
                ui_ok "Jeton GitHub" "Accès au dépôt : OK."
            else
                ui_error "Jeton GitHub" "$(fetch_error_reason "$RAW_BASE_URL/$BRANCH/version.txt")"
            fi
            ;;
        remove)
            ui_yesno "Jeton GitHub" "Supprimer le jeton ?\nLes mises à jour automatiques ne fonctionneront plus." || return 0
            rm -f "$SYSTEM_TOKEN_FILE"
            n="$(token_sync_users)"
            log_msg INFO "jeton GitHub supprimé"
            ui_ok "Jeton GitHub" "Jeton supprimé (et chez $n compte(s))."
            ;;
    esac
}
