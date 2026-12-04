#!/bin/bash
# Maintenance du système

maintenance_menu() {
    local choice upgradable
    while true; do
        upgradable="$(apt list --upgradable 2>/dev/null | grep -c upgradable)"
        choice="$(ui_menu "Système" "Paquets à mettre à jour (dernier apt update) : $upgradable$( [[ -f /var/run/reboot-required ]] && echo '\n❗ Redémarrage requis')" \
            update   "🔼 Mettre à jour le système" \
            clean    "🧹 Nettoyer (paquets et images Docker inutilisés)" \
            hostname "📛 Changer le nom de la machine" \
            token    "🔑 Accès aux mises à jour ($(token_status))" \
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
#   ACCÈS AUX MISES À JOUR   #
##############################
# Serveur de distribution (jeton client) ou GitHub direct (dépôt public, sans jeton).

SYSTEM_CONFIG_DIR="/etc/wireguard-easy-script"
SYSTEM_TOKEN_FILE="$SYSTEM_CONFIG_DIR/token"
SYSTEM_SERVER_FILE="$SYSTEM_CONFIG_DIR/server"
USER_CONFIG_REL=".config/wireguard-easy-script"
USER_TOKEN_REL="$USER_CONFIG_REL/token"
REPORT_UNIT="wireguard-easy-report"

token_status() {
    local where="GitHub"
    [[ -s "$SYSTEM_SERVER_FILE" ]] && where="serveur"
    [[ -s "$SYSTEM_TOKEN_FILE" ]] && echo "$where, jeton configuré" || echo "$where, sans jeton"
}

# Recalcule les URLs après un changement de serveur (même logique que l'amorçage)
access_reload() {
    DIST_URL="$(read_config server)"; DIST_URL="${DIST_URL:-$DEFAULT_DIST_URL}"; DIST_URL="${DIST_URL%/}"
    RAW_BASE_URL="${DIST_URL:+$DIST_URL/raw}"; RAW_BASE_URL="${RAW_BASE_URL:-$GITHUB_RAW_URL}"
}

# Vrai si le jeton donne accès aux fichiers
token_test() {
    WG_GITHUB_TOKEN="$1" fetch_url "$RAW_BASE_URL/$BRANCH/version.txt" | grep -qE '^[0-9]+\.[0-9]+'
}

# Copie serveur et jeton chez chaque compte ayant le gestionnaire WireGuard
access_sync_user() {
    local u="$1" home grp f
    home="$(user_home "$u")"; grp="$(id -gn "$u")"
    install -d -m 700 -o "$u" -g "$grp" "$home/.config" "$home/$USER_CONFIG_REL"
    for f in token server; do
        if [[ -s "$SYSTEM_CONFIG_DIR/$f" ]]; then
            install -m 600 -o "$u" -g "$grp" "$SYSTEM_CONFIG_DIR/$f" "$home/$USER_CONFIG_REL/$f"
        else
            rm -f "$home/$USER_CONFIG_REL/$f"
        fi
    done
}

token_sync_users() {
    local u n=0
    while read -r u; do
        [[ -d "$(user_home "$u")/$USER_SCRIPT_DIRNAME" ]] || continue
        access_sync_user "$u"; n=$((n + 1))
    done < <(list_human_users)
    echo "$n"
}

token_menu() {
    local choice token server n
    while true; do
        choice="$(ui_menu "Accès aux mises à jour" "$(console_status_text)
Source : ${DIST_URL:-GitHub (direct)}
Jeton : $([[ -s "$SYSTEM_TOKEN_FILE" ]] && echo configuré || echo absent)
Rapport toutes les 15 min : $(systemctl is-enabled "$REPORT_UNIT.timer" 2>/dev/null || echo inactif)" \
            server "🌐 Serveur de distribution" \
            set    "🔑 Enregistrer / remplacer le jeton" \
            test   "🧪 Tester l'accès" \
            report "📤 Envoyer le rapport maintenant" \
            remove "❌ Supprimer le jeton")" || return 0
        case "$choice" in
            server)
                server="$(ui_input "Serveur de distribution" "Adresse du serveur (ex. https://wg.mondomaine.fr).\nLaisser vide pour télécharger directement depuis GitHub." "$DIST_URL")" || continue
                server="${server%/}"
                if [[ -n "$server" && ! "$server" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]+)?$ ]]; then
                    ui_error "Serveur" "Adresse invalide (ex. https://wg.mondomaine.fr)."
                    continue
                fi
                if ! url_is_safe "$server"; then
                    ui_error "Serveur" "Adresse refusée : le jeton circulerait en clair sur Internet.\nUtilisez une adresse en https://. Le HTTP n'est accepté que sur un réseau privé (tests)."
                    continue
                fi
                if [[ "$server" == http://* ]] && ! ui_yesno "Serveur" "❗ Adresse en HTTP non chiffré : le jeton circulera en clair.
À réserver aux tests sur votre réseau local.

Continuer ?"; then
                    continue
                fi
                if [[ -n "$server" ]]; then printf '%s\n' "$server" > "$SYSTEM_SERVER_FILE"; else rm -f "$SYSTEM_SERVER_FILE"; fi
                access_reload
                n="$(token_sync_users)"
                log_msg INFO "serveur de distribution : ${server:-GitHub}"
                ui_ok "Serveur" "Source des mises à jour : ${DIST_URL:-GitHub}.\nPensez à enregistrer le jeton correspondant."
                ;;
            set)
                if [[ -z "$DIST_URL" ]]; then
                    ui_msg "Jeton" "Sans console, aucun jeton n'est nécessaire : le dépôt GitHub est public.\n\nRenseignez d'abord le serveur de distribution fourni par votre prestataire."
                    continue
                fi
                token="$(ui_password "Jeton" "Collez le jeton client fourni par votre prestataire (wges_...) :")" || continue
                token="$(tr -d '\r\n ' <<< "$token")"
                [[ -n "$token" ]] || continue
                if ! token_test "$token"; then
                    ui_error "Jeton" "Ce jeton ne donne pas accès aux mises à jour.\n\n$(WG_GITHUB_TOKEN="$token" fetch_error_reason "$RAW_BASE_URL/$BRANCH/version.txt")"
                    continue
                fi
                install -d -m 700 "$SYSTEM_CONFIG_DIR"
                (umask 077; printf '%s\n' "$token" > "$SYSTEM_TOKEN_FILE")
                n="$(token_sync_users)"
                log_msg INFO "jeton enregistré (copié chez $n compte(s))"
                report_timer_install
                send_report >/dev/null 2>&1
                ui_ok "Jeton" "Jeton valide et enregistré.\nCopié chez $n compte(s) ayant le gestionnaire WireGuard."
                ;;
            test)
                if token_test "$(read_config token)"; then
                    ui_ok "Accès" "Accès aux mises à jour : OK (${DIST_URL:-GitHub})."
                else
                    ui_error "Accès" "$(fetch_error_reason "$RAW_BASE_URL/$BRANCH/version.txt")"
                fi
                ;;
            report)
                if [[ -z "$DIST_URL" ]]; then
                    ui_msg "Rapport" "Le rapport n'est envoyé qu'à un serveur de distribution."
                elif send_report; then
                    ui_ok "Rapport" "$(console_status_text)\n\n$(report_summary)"
                else
                    ui_error "Rapport" "$(console_status_text)"
                fi
                ;;
            remove)
                ui_yesno "Jeton" "Supprimer le jeton ?\nLes mises à jour automatiques ne fonctionneront plus." || continue
                rm -f "$SYSTEM_TOKEN_FILE"
                n="$(token_sync_users)"
                log_msg INFO "jeton supprimé"
                ui_ok "Jeton" "Jeton supprimé (et chez $n compte(s))."
                ;;
        esac
    done
}

##############################
#   RAPPORT D'INSTALLATION   #
##############################
# Envoyé au serveur de distribution : aucune donnée personnelle, seulement des
# compteurs (comptes WireGuard, clients VPN) et les versions installées.

# Identifiant anonyme et stable de la machine
report_machine_id() {
    sha256sum /etc/machine-id 2>/dev/null | cut -c1-32
}

# Comptes ayant le gestionnaire WireGuard installé
report_accounts() {
    local u n=0
    while read -r u; do
        [[ -f "$(user_home "$u")/$USER_SCRIPT_DIRNAME/config_wg.sh" ]] && n=$((n + 1))
    done < <(list_human_users)
    echo "$n"
}

# Statistiques WireGuard : « configurés connectés octets_reçus octets_envoyés ».
# Un client est connecté si sa dernière poignée de main date de moins de 3 minutes.
report_wg_stats() {
    docker exec wg-easy wg show all dump 2>/dev/null | awk -v now="$(date +%s)" '
        NF == 9 { peers++; if ($6 > 0 && now - $6 < 180) up++; rx += $7; tx += $8 }
        END { printf "%d %d %.0f %.0f\n", peers, up, rx, tx }'
}
report_vpn_clients() { read -r n _ < <(report_wg_stats); echo "${n:-0}"; }

# report_json [0] : avec 0, la console ne doit envoyer aucune consigne (commandes,
# mise à jour, sauvegarde) car le script ne les exécutera pas
report_json() {
    local actions="${1:-1}" wg peers up rx tx disk running wg_running=-1 reboot=0 reboot_since=0 os_id os_version
    # Redémarrage en attente (mise à jour du noyau...) et depuis quand : la console alerte s'il traîne
    if [[ -f /var/run/reboot-required ]]; then
        reboot=1; reboot_since="$(stat -c %Y /var/run/reboot-required 2>/dev/null || echo 0)"
    fi
    # Système, pour signaler une fin de support (ex. debian 11)
    os_id="$(. /etc/os-release 2>/dev/null && printf '%s' "${ID:-}" | tr -cd 'a-z0-9.')"
    os_version="$(. /etc/os-release 2>/dev/null && printf '%s' "${VERSION_ID:-}" | tr -cd 'a-z0-9.')"
    wg="$(docker inspect -f '{{.Config.Image}}' wg-easy 2>/dev/null)"; wg="${wg##*:}"
    read -r peers up rx tx < <(report_wg_stats)
    disk="$(df --output=pcent / 2>/dev/null | tail -n1 | tr -cd '0-9')"
    # -1 : inconnu (wg-easy n'est pas installé sur cette machine)
    if [[ -n "$wg" ]]; then
        running="$(docker inspect -f '{{.State.Running}}' wg-easy 2>/dev/null)"
        if [[ "$running" == "true" ]]; then wg_running=1; else wg_running=0; fi
    fi
    printf '{"machine_id":"%s","hostname":"%s","script_version":"%s","wg_easy_version":"%s","accounts":%d,"vpn_clients":%d,"vpn_connected":%d,"rx_bytes":%s,"tx_bytes":%s,"wg_update_result":"%s","disk_percent":%d,"wg_running":%d,"reboot_required":%d,"reboot_since":%d,"os_id":"%s","os_version":"%s","actions":%d}' \
        "$(report_machine_id)" "$(hostname | tr -cd 'A-Za-z0-9.-')" "$(app_version)" "$wg" \
        "$(report_accounts)" "${peers:-0}" "${up:-0}" "${rx:-0}" "${tx:-0}" \
        "$(tr -cd 'A-Za-z0-9 .:>_-' <<< "${WG_UPDATE_RESULT:-}")" "${disk:--1}" "$wg_running" "$reboot" "${reboot_since:-0}" "$os_id" "$os_version" "$actions"
}

report_summary() {
    local peers up _r _t
    read -r peers up _r _t < <(report_wg_stats)
    printf 'Machine : %s\nComptes WireGuard : %s\nClients VPN connectés : %s / %s' \
        "$(hostname)" "$(report_accounts)" "${up:-0}" "${peers:-0}"
}

# Dernier résultat du rapport : « ok|horodatage|client » ou « err|horodatage|raison »
REPORT_STATUS_FILE="$SYSTEM_CONFIG_DIR/console-status"

send_report() {
    local token response rc client actions=1
    [[ "${1:-}" == "--no-actions" ]] && actions=0
    [[ -n "$DIST_URL" ]] || return 0
    if ! url_is_safe "$DIST_URL"; then
        _report_status err "adresse non chiffrée refusée : utilisez https://"; return 1
    fi
    token="$(read_config token)"
    if [[ -z "$token" ]]; then
        _report_status err "aucun jeton configuré"; return 1
    fi
    if [[ ! -s /etc/machine-id ]]; then
        _report_status err "/etc/machine-id absent"; return 1
    fi
    # Jeton via stdin : invisible dans la liste des processus
    response="$(printf 'header = "Authorization: token %s"\n' "$token" \
        | curl -K - -fsS -m 10 -H 'Content-Type: application/json' -d "$(report_json "$actions")" \
            "$DIST_URL/api/report" 2>/dev/null)"
    rc=$?
    client="$(sed -n 's/.*"client"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' <<< "$response")"
    if (( rc == 0 )) && [[ -n "$client" ]]; then
        _report_status ok "$client"
        (( actions )) && report_apply_actions "$response"
        return 0
    fi
    local reason; reason="$(fetch_error_reason "$DIST_URL/api/report")"
    _report_status err "${reason%%\\n*}"   # première phrase seulement (avant le premier « \n »)
    return 1
}

# Applique les consignes renvoyées par la console
report_apply_actions() {
    report_run_commands "$1"
    report_wg_update "$1"
    # Sauvegarde quotidienne demandée par la console : envoyée, sans copie gardée sur la machine
    if grep -q '"wg_backup"[[:space:]]*:[[:space:]]*"due"' <<< "$1"; then
        remote_backup_wg --upload-only >/dev/null 2>&1 || log_msg WARN "sauvegarde quotidienne vers la console impossible"
    fi
}

# Attend (60 s au plus) que WireGuard réponde dans le container : démarré ne veut pas dire prêt
wg_wait_online() {
    local i
    for i in {1..30}; do
        docker exec wg-easy wg show >/dev/null 2>&1 && return 0
        sleep 2
    done
    return 1
}

# Mise à jour de wg-easy demandée par la console, puis nouveau rapport
# pour qu'elle voie le résultat tout de suite
report_wg_update() {
    local target u home
    target="$(sed -n 's/.*"wg_easy_update"[[:space:]]*:[[:space:]]*"\([0-9.]*\)".*/\1/p' <<< "$1")"
    [[ -n "$target" ]] || return 0
    # La console affiche « mise à jour en cours » dès ce rapport
    WG_UPDATE_RESULT="en_cours:$target"
    send_report --no-actions
    WG_UPDATE_RESULT=""
    while read -r u; do
        home="$(user_home "$u")"
        [[ -f "$home/docker-wireguard/docker-compose.yml" ]] || continue
        wg_set_paths "$home"
        WG_UPDATE_RESULT="$(wg_apply_version "$target" 2>/dev/null | tail -n1)"
        log_msg INFO "consigne console wg-easy $target ($u) : $WG_UPDATE_RESULT"
    done < <(list_login_accounts)
    wg_wait_online
    fail2ban_wg_refresh   # nouveau container : nouveau journal à surveiller
    [[ -n "$WG_UPDATE_RESULT" ]] && send_report --no-actions
    WG_UPDATE_RESULT=""
}

##############################
#   COMMANDES À DISTANCE     #
##############################
# La console dépose des commandes ; elles arrivent dans la réponse au rapport
# sous la forme « id:commande,id:commande ». Seules les commandes ci-dessous
# existent : la console ne peut pas faire exécuter autre chose.

report_run_commands() {
    local list item id cmd output rc
    local -a items
    list="$(sed -n 's/.*"commands"[[:space:]]*:[[:space:]]*"\([0-9a-z_:,]*\)".*/\1/p' <<< "$1")"
    [[ -n "$list" ]] || return 0
    IFS=',' read -ra items <<< "$list"
    for item in "${items[@]}"; do
        id="${item%%:*}"; cmd="${item#*:}"
        [[ "$id" =~ ^[0-9]+$ ]] || continue
        case "$cmd" in
            restart_wg) output="$(remote_restart_wg 2>&1)"; rc=$? ;;
            diagnostic) output="$(remote_diagnostic 2>&1)"; rc=0 ;;
            backup_wg) output="$(remote_backup_wg 2>&1)"; rc=$? ;;
            storage) output="$(remote_storage 2>&1)"; rc=0 ;;
            update_system) output="$(remote_update_system 2>&1)"; rc=$? ;;
            reboot) output="$(remote_reboot 2>&1)"; rc=$? ;;
            speedtest) output="$(remote_speedtest 2>&1)"; rc=$? ;;
            restore_wg) output="$(remote_restore_wg "$id" 2>&1)"; rc=$? ;;
            *) output="Commande inconnue du script $(app_version) : $cmd (mettez le script à jour)"; rc=1 ;;
        esac
        log_msg INFO "commande console $id ($cmd) : code $rc"
        report_command_result "$id" "$rc" "$output"
    done
}

# Texte → chaîne JSON (sans les guillemets) : contrôles retirés, \ " tabulations et sauts de ligne échappés
json_escape() {
    local s
    s="$(printf '%s' "$1" | tr -d '\000-\010\013\014\016-\037' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\t/\\t/g' -e 's/\r//g')"
    printf '%s' "${s//$'\n'/\\n}"
}

report_command_result() {
    local id="$1" rc="$2" output="$3" token ok=false
    # Coupe en caractères, pas en octets : sous systemd (locale C), une lettre accentuée coupée
    # donnait un JSON invalide, refusé par la console
    local LC_ALL=C.UTF-8
    (( rc == 0 )) && ok=true
    token="$(read_config token)"
    # Jeton par un descripteur (invisible dans la liste des processus), résultat sur stdin
    printf '{"ok":%s,"script_version":"%s","output":"%s"}' "$ok" "$(json_escape "$(app_version)")" "$(json_escape "${output:0:60000}")" \
        | curl -K <(printf 'header = "Authorization: token %s"\n' "$token") -fsS -m 20 \
            -H 'Content-Type: application/json' --data-binary @- \
            "$DIST_URL/api/commands/$id/result" >/dev/null 2>&1 \
        || log_msg WARN "commande console $id : résultat non transmis"
}

# Redémarre wg-easy pour chaque compte qui l'héberge
remote_restart_wg() {
    local u home found=0 rc=0
    while read -r u; do
        home="$(user_home "$u")"
        [[ -f "$home/docker-wireguard/docker-compose.yml" ]] || continue
        found=1
        wg_set_paths "$home"
        echo "== $u : redémarrage de wg-easy"
        compose restart || rc=1
    done < <(list_login_accounts)
    if (( ! found )); then
        echo "wg-easy n'est configuré pour aucun compte."
        return 1
    fi
    sleep 5
    echo "État : $(wg_status || echo absent)"
    return "$rc"
}

# curl vers la console avec le jeton du client, passé par un descripteur (invisible dans la liste des processus)
console_curl() {
    curl -K <(printf 'header = "Authorization: token %s"\n' "$(read_config token)") -fsS "$@"
}

# Envoie une archive à la console, qui la garde chiffrée (restaurable sur une autre machine du client)
wg_backup_upload() {
    local file="$1" account="$2"
    [[ -n "$DIST_URL" ]] && url_is_safe "$DIST_URL" || return 1
    console_curl -m 120 -o /dev/null -H 'Content-Type: application/octet-stream' --data-binary "@$file" \
        "$DIST_URL/api/wg-backups?machine_id=$(report_machine_id)&account=$account"
}

# Sauvegarde du volume de wg-easy pour chaque compte qui l'héberge (mêmes fichiers
# que la sauvegarde faite avant une mise à jour), puis copie vers la console.
# --upload-only : sauvegarde quotidienne, aucune archive gardée sur la machine.
remote_backup_wg() {
    local u home file owner found=0 rc=0 upload_only=0 sent
    [[ "${1:-}" == "--upload-only" ]] && upload_only=1
    while read -r u; do
        home="$(user_home "$u")"
        [[ -f "$home/docker-wireguard/docker-compose.yml" ]] || continue
        wg_set_paths "$home"
        docker volume inspect "$(wg_volume)" >/dev/null 2>&1 || continue
        found=1
        if (( upload_only )); then
            file="$(mktemp --suffix=.tar.gz)" || return 1
            if wg_volume_backup "$(wg_volume)" "$(wg_image)" "$file" && wg_backup_upload "$file" "$u"; then
                echo "$u : sauvegarde envoyée à la console"
            else
                echo "$u : sauvegarde ou envoi impossible"; rc=1
            fi
            rm -f "$file"
            continue
        fi
        owner="$(stat -c %U "$DOCKER_WG_DIR" 2>/dev/null || echo root)"
        mkdir -p "$WG_BACKUP_DIR" && chmod 700 "$WG_BACKUP_DIR"
        file="$WG_BACKUP_DIR/wg-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
        if wg_volume_backup "$(wg_volume)" "$(wg_image)" "$file"; then
            chmod 600 "$file"; cp "$DOCKER_COMPOSE_FILE" "${file%.tar.gz}.compose.yml"
            chown -R "$owner:" "$WG_BACKUP_DIR"
            sent="copie envoyée à la console"
            wg_backup_upload "$file" "$u" || { sent="❗ copie vers la console impossible"; rc=1; }
            echo "$u : sauvegarde créée, $(basename "$file") ($(du -h "$file" | cut -f1)), $sent"
        else
            echo "$u : sauvegarde impossible"
            rc=1
        fi
    done < <(list_login_accounts)
    if (( ! found )); then
        echo "Aucun volume wg-easy à sauvegarder sur cette machine."
        return 1
    fi
    return "$rc"
}

# Mise à jour des paquets, sans changer de version majeure ni redémarrer.
# Garde les fichiers de configuration locaux : aucune question, aucun réglage écrasé.
remote_update_system() {
    if ! command -v apt-get >/dev/null 2>&1; then
        echo "apt-get absent : mise à jour non prise en charge sur ce système."
        return 1
    fi
    local log rc
    log="$(mktemp)" || return 1
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >"$log" 2>&1 \
        && apt-get upgrade -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold >>"$log" 2>&1
    rc=$?
    tail -n 40 "$log"
    rm -f "$log"
    if [[ -f /var/run/reboot-required ]]; then
        echo; echo "❗ Redémarrage nécessaire pour terminer la mise à jour."
    fi
    return "$rc"
}

# Redémarrage différé d'une minute : le résultat a le temps de partir vers la console
remote_reboot() {
    if shutdown -r +1 "Redémarrage demandé depuis la console" 2>&1; then
        echo "Redémarrage programmé dans une minute."
        return 0
    fi
    echo "Redémarrage impossible."
    return 1
}

# Restaure une sauvegarde wg-easy choisie dans la console (de cette machine ou d'une autre du même client).
# L'état actuel est sauvegardé avant ; le compte d'origine est repris s'il existe ici, sinon le premier compte wg-easy.
remote_restore_wg() {
    local id="$1" tmp headers account sha u home target="" first=""
    tmp="$(mktemp -d)" || return 1
    if ! console_curl -m 120 -D "$tmp/headers" -o "$tmp/backup.tar.gz" "$DIST_URL/api/commands/$id/payload"; then
        echo "Sauvegarde introuvable sur la console."; rm -rf "$tmp"; return 1
    fi
    headers="$(tr -d '\r' < "$tmp/headers")"
    account="$(sed -n 's/^[Xx]-[Aa]ccount:[[:space:]]*\([a-z0-9_-]*\).*/\1/p' <<< "$headers" | tail -n1)"
    sha="$(sed -n 's/^[Xx]-[Ss]ha256:[[:space:]]*\([0-9a-f]*\).*/\1/p' <<< "$headers" | tail -n1)"
    if [[ -z "$sha" || "$sha" != "$(sha256sum "$tmp/backup.tar.gz" | cut -d' ' -f1)" ]] \
        || ! tar tzf "$tmp/backup.tar.gz" >/dev/null 2>&1; then
        echo "Archive reçue incomplète ou altérée : rien n'a été modifié."; rm -rf "$tmp"; return 1
    fi
    while read -r u; do
        [[ -f "$(user_home "$u")/docker-wireguard/docker-compose.yml" ]] || continue
        [[ -z "$first" ]] && first="$u"
        [[ "$u" == "$account" ]] && target="$u"
    done < <(list_login_accounts)
    target="${target:-$first}"
    if [[ -z "$target" ]]; then
        echo "wg-easy n'est configuré pour aucun compte : lancez d'abord la configuration initiale"
        echo "(gestionnaire WireGuard du compte → Configuration initiale), puis relancez la restauration."
        rm -rf "$tmp"; return 1
    fi
    home="$(user_home "$target")"
    wg_set_paths "$home"
    echo "== $target : sauvegarde de l'état actuel"
    REMOTE_LAST_BACKUP=""
    if ! docker volume inspect "$(wg_volume)" >/dev/null 2>&1; then
        echo "(rien à sauvegarder : volume absent)"
    elif ! remote_backup_wg_one; then
        # Sans copie de l'état actuel, un échec de restauration perdrait les clients : on s'arrête
        echo "Sauvegarde de l'état actuel impossible (disque plein ?) : rien n'a été modifié."
        rm -rf "$tmp"; return 1
    fi
    echo "== $target : restauration (sauvegarde du compte « ${account:-?} »)"
    if _wg_do_restore "$(wg_volume)" "$(wg_image)" "$tmp/backup.tar.gz" >/dev/null 2>&1; then
        rm -rf "$tmp"
        wg_wait_online || { echo "Restaurée, mais WireGuard ne répond pas encore dans le container."; return 1; }
        log_msg INFO "sauvegarde wg-easy restaurée depuis la console ($target)"
        echo "Sauvegarde restaurée, wg-easy relancé : $(wg_status)."
        echo "Sur une nouvelle machine, vérifiez dans l'interface wg-easy l'adresse publique (Host) et le port :"
        echo "ce sont ceux de l'ancienne machine tant que vous ne les changez pas."
        return 0
    fi
    rm -rf "$tmp"
    if [[ -n "$REMOTE_LAST_BACKUP" ]] && _wg_do_restore "$(wg_volume)" "$(wg_image)" "$REMOTE_LAST_BACKUP" >/dev/null 2>&1; then
        log_msg ERROR "restauration depuis la console échouée ($target), état précédent remis"
        echo "La restauration a échoué : l'état précédent a été remis en place."
    else
        compose up -d >/dev/null 2>&1
        echo "La restauration a échoué. L'état précédent est sauvegardé dans $WG_BACKUP_DIR."
    fi
    return 1
}

# Sauvegarde locale du volume d'un compte (chemins déjà réglés par wg_set_paths).
# Le chemin de l'archive est gardé dans REMOTE_LAST_BACKUP.
remote_backup_wg_one() {
    local owner file
    docker volume inspect "$(wg_volume)" >/dev/null 2>&1 || return 1
    owner="$(stat -c %U "$DOCKER_WG_DIR" 2>/dev/null || echo root)"
    mkdir -p "$WG_BACKUP_DIR" && chmod 700 "$WG_BACKUP_DIR"
    file="$WG_BACKUP_DIR/wg-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
    wg_volume_backup "$(wg_volume)" "$(wg_image)" "$file" || return 1
    chmod 600 "$file"; cp "$DOCKER_COMPOSE_FILE" "${file%.tar.gz}.compose.yml"
    chown -R "$owner:" "$WG_BACKUP_DIR"
    REMOTE_LAST_BACKUP="$file"
    echo "$(basename "$file") ($(du -h "$file" | cut -f1))"
}

# Débit et latence entre la machine et la console. La dernière ligne est lue par la console.
remote_speedtest() {
    local tmp down down_bytes up up_rate connect ping_ms ping_line
    tmp="$(mktemp)" || return 1
    read -r down_bytes down connect < <(console_curl -m 120 -o /dev/null \
        -w '%{size_download} %{speed_download} %{time_connect}\n' "$DIST_URL/api/speedtest" 2>/dev/null)
    if [[ -z "$down_bytes" || "${down_bytes%.*}" == "0" ]]; then
        echo "Téléchargement depuis la console impossible."; rm -f "$tmp"; return 1
    fi
    head -c "${down_bytes%.*}" /dev/urandom > "$tmp"
    up_rate="$(console_curl -m 120 -o /dev/null -w '%{speed_upload}\n' \
        -H 'Content-Type: application/octet-stream' --data-binary "@$tmp" "$DIST_URL/api/speedtest" 2>/dev/null)"
    rm -f "$tmp"
    down="$(awk -v b="$down" 'BEGIN { printf "%d", b * 8 / 1000 }')"
    up="$(awk -v b="${up_rate:-0}" 'BEGIN { printf "%d", b * 8 / 1000 }')"
    # Point décimal imposé : en locale française, awk écrirait « 12,3 » et la console ignorerait la mesure
    ping_ms="$(LC_NUMERIC=C awk -v s="${connect:-0}" 'BEGIN { printf "%.1f", s * 1000 }')"
    echo "Réception depuis la console : $((down / 1000)) Mbit/s ($(( ${down_bytes%.*} / 1048576 )) Mo)"
    echo "Envoi vers la console : $((up / 1000)) Mbit/s"
    echo "Connexion à la console : $ping_ms ms"
    if has_cmd ping; then
        ping_line="$(ping -c 4 -q 1.1.1.1 2>/dev/null | tail -n1)"
        [[ -n "$ping_line" ]] && echo "Ping vers 1.1.1.1 : ${ping_line#*= }"
    fi
    echo "SPEEDTEST down_kbps=$down up_kbps=$up ping_ms=$ping_ms"
}

# Occupation du disque, pour comprendre une alerte de disque plein
remote_storage() {
    echo "== Systèmes de fichiers"
    df -h -x tmpfs -x devtmpfs 2>/dev/null
    echo
    echo "== Docker"
    docker system df 2>/dev/null || echo "Docker injoignable"
    echo
    echo "== Dossiers les plus volumineux de /var"
    du -xh --max-depth=2 /var 2>/dev/null | sort -rh | head -n 15
}

# État de la machine pour le support. Pas de clés WireGuard ni d'adresses des clients VPN.
remote_diagnostic() {
    local peers up rx tx
    echo "== Machine"
    echo "Date : $(date '+%F %T %Z')"
    echo "Hôte : $(hostname)"
    echo "Système : $(. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME") · noyau $(uname -r)"
    echo "Allumée depuis : $(uptime -p 2>/dev/null)"
    echo "Charge : $(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null)"
    echo "Script : $(app_version)"
    echo "$(console_status_text)"
    echo
    echo "== Mémoire et disque"
    free -h 2>/dev/null
    df -h / /var/lib/docker 2>/dev/null | awk '!seen[$0]++'
    echo
    echo "== Réseau"
    ip -br address 2>/dev/null | grep -v '^lo '
    echo "Route par défaut : $(ip route show default 2>/dev/null | head -n1)"
    echo "Ports UDP en écoute :"
    ss -ulnp 2>/dev/null | awk 'NR > 1 { print "  " $5 }' | sort -u
    echo
    echo "== Docker"
    docker version --format 'Docker {{.Server.Version}}' 2>/dev/null || echo "Docker injoignable"
    docker ps -a --filter "name=$WG_CONTAINER" --format '{{.Names}} · {{.Image}} · {{.Status}}' 2>/dev/null
    read -r peers up rx tx < <(report_wg_stats)
    echo "Clients VPN : ${up:-0} connectés sur ${peers:-0} · reçu ${rx:-0} o · envoyé ${tx:-0} o"
    echo
    echo "== Journal de wg-easy (50 dernières lignes)"
    docker logs --tail 50 "$WG_CONTAINER" 2>&1 | tail -n 50
    echo
    echo "== Journal du script (30 dernières lignes)"
    tail -n 30 "$LOG_FILE" 2>/dev/null
}

_report_status() {
    install -d -m 700 "$SYSTEM_CONFIG_DIR" 2>/dev/null
    printf '%s|%s|%s\n' "$1" "$(date +%s)" "$2" > "$REPORT_STATUS_FILE" 2>/dev/null
}

# Ligne d'état pour les en-têtes de menu
console_status_text() {
    local state ts info age
    if [[ -z "$DIST_URL" ]]; then
        echo "Mises à jour : GitHub (pas de console)"
        return
    fi
    if [[ ! -s "$REPORT_STATUS_FILE" ]]; then
        echo "Console : ⏳ jamais contactée ($DIST_URL)"
        return
    fi
    IFS='|' read -r state ts info < "$REPORT_STATUS_FILE"
    age=$(( $(date +%s) - ${ts:-0} ))
    if (( age < 3600 )); then age="il y a $(( age / 60 )) min"
    elif (( age < 86400 )); then age="il y a $(( age / 3600 )) h"
    else age="il y a $(( age / 86400 )) j"; fi
    if [[ "$state" == "ok" ]]; then
        echo "Console : ✅ connectée • client « $info » • $age"
    else
        echo "Console : ❌ non connectée ($age) : $info"
    fi
}

# Timer systemd : rapport, consignes et mise à jour du script toutes les 15 minutes.
# Réécrit les unités seulement si elles ont changé (mise à niveau du timer quotidien).
report_timer_install() {
    [[ -n "$DIST_URL" ]] || return 0
    local before after
    before="$(cat "/etc/systemd/system/$REPORT_UNIT".{service,timer} 2>/dev/null | sha256sum)"
    cat > "/etc/systemd/system/$REPORT_UNIT.service" <<EOF
[Unit]
Description=Wireguard Easy Script : rapport à la console de distribution
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/bash $SCRIPT_DIR/admin_menu.sh --report
EOF
    cat > "/etc/systemd/system/$REPORT_UNIT.timer" <<EOF
[Unit]
Description=Wireguard Easy Script : rapport toutes les 15 minutes

[Timer]
OnBootSec=2min
OnCalendar=*:0/15
RandomizedDelaySec=60
Persistent=true

[Install]
WantedBy=timers.target
EOF
    after="$(cat "/etc/systemd/system/$REPORT_UNIT".{service,timer} 2>/dev/null | sha256sum)"
    [[ "$before" == "$after" ]] && systemctl is-enabled --quiet "$REPORT_UNIT.timer" && return 0
    systemctl daemon-reload && systemctl enable --now "$REPORT_UNIT.timer" >/dev/null 2>&1 \
        && systemctl restart "$REPORT_UNIT.timer" >/dev/null 2>&1
}
