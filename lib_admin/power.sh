#!/bin/bash
# Redémarrage, arrêt et programmation (timers systemd)

POWER_UNIT_PREFIX="wgeasy-power"

power_timers() {
    systemctl list-units --all --plain --no-legend "$POWER_UNIT_PREFIX-*.timer" 2>/dev/null | awk '{print $1}'
}

power_scheduled_text() {
    local lines="" t action next
    for t in $(power_timers); do
        action="${t#"$POWER_UNIT_PREFIX"-}"; action="${action%%-*}"
        next="$(systemctl show -p NextElapseUSecRealtime --value "$t" 2>/dev/null)"
        lines+="  • $(power_label "$action") : ${next:-?}
"
    done
    if [[ -f /run/systemd/shutdown/scheduled ]]; then
        local usec mode
        usec="$(sed -n 's/^USEC=//p' /run/systemd/shutdown/scheduled)"
        mode="$(sed -n 's/^MODE=//p' /run/systemd/shutdown/scheduled)"
        lines+="  • $mode (shutdown) : $(date -d "@$(( usec / 1000000 ))" '+%d/%m/%Y %H:%M')
"
    fi
    echo "Programmations en cours :
${lines:-  aucune}"
}

power_menu() {
    local choice
    while true; do
        choice="$(ui_menu "Alimentation" "$(echo -e "$(power_scheduled_text)")" \
            reboot        "🔄 Redémarrer maintenant" \
            shutdown      "⏻  Arrêter maintenant" \
            sched_reboot  "⏰ Programmer un redémarrage" \
            sched_halt    "⏰ Programmer un arrêt" \
            cancel        "✖️  Annuler les programmations")" || return 0
        case "$choice" in
            reboot)       power_now reboot ;;
            shutdown)     power_now poweroff ;;
            sched_reboot) power_schedule reboot ;;
            sched_halt)   power_schedule poweroff ;;
            cancel)       power_cancel ;;
        esac
    done
}

power_label() { [[ "$1" == "reboot" ]] && echo "redémarrage" || echo "arrêt"; }

power_now() {
    local action="$1"
    ui_yesno "Alimentation" "Confirmer le $(power_label "$action") immédiat de la machine ?" || return 0
    log_msg WARN "$(power_label "$action") immédiat"
    clear
    systemctl "$action"
}

# Accepte « 30 » (minutes), « 22:30 » (prochaine occurrence) ou « 25/12/2026 03:00 »
power_parse_when() {
    local when="$1" d m y hm
    if [[ "$when" =~ ^[0-9]+$ ]]; then
        date -d "+$when minutes" '+%F %T'
    elif [[ "$when" =~ ^([01]?[0-9]|2[0-3]):[0-5][0-9]$ ]]; then
        local t; t="$(date -d "today $when" +%s)"
        (( t <= $(date +%s) )) && t="$(date -d "tomorrow $when" +%s)"
        date -d "@$t" '+%F %T'
    elif [[ "$when" =~ ^([0-9]{2})/([0-9]{2})/([0-9]{4})\ ([0-9]{2}:[0-9]{2})$ ]]; then
        d="${BASH_REMATCH[1]}"; m="${BASH_REMATCH[2]}"; y="${BASH_REMATCH[3]}"; hm="${BASH_REMATCH[4]}"
        date -d "$y-$m-$d $hm" '+%F %T' 2>/dev/null
    else
        return 1
    fi
}

power_schedule() {
    local action="$1" label when at
    label="$(power_label "$action")"
    while true; do
        when="$(ui_input "Programmer un $label" "Quand ?\n\n  30                → dans 30 minutes\n  22:30             → à 22h30 (aujourd'hui ou demain)\n  25/12/2026 03:00  → à une date précise")" || return 0
        at="$(power_parse_when "$when")" && (( $(date -d "$at" +%s) > $(date +%s) )) && break
        ui_error "Programmer un $label" "Format invalide ou date passée : « $when »"
    done
    ui_yesno "Programmer un $label" "Programmer le $label le $(date -d "$at" '+%d/%m/%Y à %H:%M') ?" oui || return 0
    if systemd-run --quiet --unit="$POWER_UNIT_PREFIX-$action-$(date +%s)" \
        --on-calendar="$at" --timer-property=AccuracySec=1s systemctl "$action"; then
        log_msg INFO "$label programmé : $at"
        ui_ok "Programmer un $label" "$label programmé le $(date -d "$at" '+%d/%m/%Y à %H:%M')."
    else
        ui_error "Programmer un $label" "Échec de la programmation (systemd-run)."
    fi
}

power_cancel() {
    local timers t
    mapfile -t timers < <(power_timers)
    shutdown -c 2>/dev/null
    for t in "${timers[@]}"; do
        systemctl stop "$t" 2>/dev/null
    done
    log_msg INFO "programmations annulées"
    ui_ok "Alimentation" "Programmations annulées."
}
