#!/bin/bash
# Réseau (ifupdown / /etc/network/interfaces) et nom de la machine

INTERFACES_FILE="/etc/network/interfaces"

# Interface physique principale (celle de la route par défaut, hors interfaces virtuelles)
get_physical_interface() {
    local virtual='^(lo|docker|br-|veth|wg|tun|tap|virbr)' iface
    iface="$(ip route show default 2>/dev/null | awk '{print $5; exit}')"
    if [[ -n "$iface" && ! "$iface" =~ $virtual ]]; then
        echo "$iface"; return
    fi
    ip -o link show | awk -F': ' '{print $2}' | sed 's/@.*//' | grep -vE "$virtual" | head -n1
}

is_dhcp_enabled() {
    local iface="$1"
    grep -qE "^[[:space:]]*iface[[:space:]]+${iface}[[:space:]]+inet[[:space:]]+dhcp" "$INTERFACES_FILE" 2>/dev/null && return 0
    has_cmd nmcli && nmcli -g IP4.DHCP4.OPTION device show "$iface" 2>/dev/null | grep -q . && return 0
    ip -4 addr show "$iface" 2>/dev/null | grep -q "dynamic"
}

network_info_text() {
    local iface ip cidr gw mode="statique"
    iface="$(get_physical_interface)"
    [[ -n "$iface" ]] || { echo "Aucune interface physique détectée."; return; }
    read -r ip cidr < <(ip -4 -o addr show "$iface" | awk '{split($4, a, "/"); print a[1], a[2]; exit}')
    gw="$(ip route show default dev "$iface" 2>/dev/null | awk '{print $3; exit}')"
    is_dhcp_enabled "$iface" && mode="DHCP"
    printf 'Interface %s (%s) • %s\nIP %s/%s • passerelle %s\nDNS %s' \
        "$iface" "$(cat "/sys/class/net/$iface/operstate" 2>/dev/null)" "$mode" \
        "${ip:-—}" "${cidr:-—}" "${gw:-—}" \
        "$(awk '/^nameserver/ {printf "%s ", $2}' /etc/resolv.conf 2>/dev/null)"
}

network_menu() {
    local choice
    while true; do
        choice="$(ui_menu "Réseau" "$(network_info_text)" \
            static   "📌 Configurer une IP fixe" \
            dhcp     "🔁 Passer en DHCP" \
            restart  "🔄 Redémarrer le réseau" \
            hostname "🏷️  Changer le nom de la machine")" || return 0
        case "$choice" in
            static)   network_configure_static ;;
            dhcp)     network_configure_dhcp ;;
            restart)  network_restart ;;
            hostname) change_hostname ;;
        esac
    done
}

_network_check_backend() {
    if [[ ! -f "$INTERFACES_FILE" ]] || { has_cmd nmcli && systemctl is-active --quiet NetworkManager; }; then
        ui_error "Réseau" "Ce réglage ne gère que ifupdown ($INTERFACES_FILE).\nCe système utilise un autre gestionnaire (NetworkManager, netplan...) : configurez-le directement."
        return 1
    fi
}

# Remplace le bloc « iface IF inet ... » par les lignes fournies sur stdin.
# Les autres blocs (dont inet6) et commentaires sont conservés.
_network_write_stanza() {
    local iface="$1" stanza tmp backup
    stanza="$(cat)"
    backup="$INTERFACES_FILE.backup-$(date +%Y%m%d-%H%M%S)"
    cp "$INTERFACES_FILE" "$backup" || return 1
    tmp="$(mktemp)"
    awk -v ifc="$iface" '
        /^[[:space:]]*iface[[:space:]]/ { skip = ($2 == ifc && $3 == "inet"); if (skip) next }
        /^[^[:space:]#]/ && !/^[[:space:]]*iface[[:space:]]/ { skip = 0 }
        skip && /^[[:space:]]+[^[:space:]]/ { next }
        { print }
    ' "$INTERFACES_FILE" > "$tmp"
    grep -qE "^(auto|allow-hotplug)[[:space:]].*\b$iface\b" "$tmp" || echo "auto $iface" >> "$tmp"
    printf '\n%s\n' "$stanza" >> "$tmp"
    cat -s "$tmp" > "$INTERFACES_FILE"; rm -f "$tmp"   # cat -s : pas de lignes vides en série
    log_msg INFO "interfaces modifié ($iface), sauvegarde $backup"
    NETWORK_BACKUP="$backup"
}

network_configure_static() {
    local title="IP fixe" iface ip cidr gw dns cur_ip cur_cidr cur_gw
    _network_check_backend || return 1
    iface="$(get_physical_interface)"
    read -r cur_ip cur_cidr < <(ip -4 -o addr show "$iface" | awk '{split($4, a, "/"); print a[1], a[2]; exit}')
    cur_gw="$(ip route show default dev "$iface" 2>/dev/null | awk '{print $3; exit}')"

    while true; do ip="$(ui_input "$title" "Interface $iface\n\nAdresse IP :" "${ip:-$cur_ip}")" || return 0
        validate_ip "$ip" && break; ui_error "$title" "Adresse invalide : $ip"; done
    while true; do cidr="$(ui_input "$title" "Masque en notation CIDR (24 = 255.255.255.0) :" "${cidr:-${cur_cidr:-24}}")" || return 0
        validate_cidr "$cidr" && break; ui_error "$title" "Masque invalide : $cidr"; done
    while true; do gw="$(ui_input "$title" "Passerelle (votre box) :" "${gw:-$cur_gw}")" || return 0
        validate_ip "$gw" && break; ui_error "$title" "Passerelle invalide : $gw"; done
    while true; do dns="$(ui_input "$title" "Serveurs DNS (séparés par des espaces) :" "${dns:-$gw 1.1.1.1}")" || return 0
        local d ok=1; for d in $dns; do validate_ip "$d" || ok=0; done
        (( ok )) && [[ -n "$dns" ]] && break; ui_error "$title" "DNS invalide : $dns"; done

    ui_yesno "$title" "Interface : $iface\nIP : $ip/$cidr ($(cidr_to_netmask "$cidr"))\nPasserelle : $gw\nDNS : $dns\n\n⚠️  Si vous êtes connecté par l'ancienne IP, la connexion sera coupée après le redémarrage du réseau.\n\nAppliquer ?" || return 0

    _network_write_stanza "$iface" <<EOF || { ui_error "$title" "Échec de l'écriture de $INTERFACES_FILE"; return 1; }
iface $iface inet static
    address $ip/$cidr
    gateway $gw
    dns-nameservers $dns
EOF
    # dns-nameservers n'est appliqué que si le paquet resolvconf est présent
    if ! has_cmd resolvconf && [[ ! -L /etc/resolv.conf ]]; then
        cp /etc/resolv.conf "/etc/resolv.conf.backup-$(date +%Y%m%d-%H%M%S)" 2>/dev/null
        printf 'nameserver %s
' $dns > /etc/resolv.conf
    fi
    _network_after_change "$ip"
}

network_configure_dhcp() {
    local iface
    _network_check_backend || return 1
    iface="$(get_physical_interface)"
    ui_yesno "DHCP" "Passer l'interface $iface en DHCP ?\n\nL'adresse IP changera probablement : il faudra la retrouver sur votre box." || return 0
    printf 'iface %s inet dhcp\n' "$iface" | _network_write_stanza "$iface" || { ui_error "DHCP" "Échec de l'écriture."; return 1; }
    _network_after_change ""
}

_network_after_change() {
    local new_ip="$1" msg="Configuration enregistrée (sauvegarde : $NETWORK_BACKUP)."
    if ui_yesno "Réseau" "$msg\n\nRedémarrer le réseau maintenant ?${new_ip:+\nReconnectez-vous ensuite sur $new_ip.}" oui; then
        network_restart
    else
        ui_msg "Réseau" "$msg\nElle s'appliquera au prochain redémarrage du réseau ou de la machine."
    fi
}

network_restart() {
    if in_ssh_session; then
        ui_yesno "Réseau" "Vous êtes connecté en SSH : la session peut être coupée.\nContinuer ?" || return 0
    fi
    log_msg INFO "redémarrage du réseau"
    # Le redémarrage est exécuté par systemd : il va au bout même si la session SSH tombe
    ui_run "Redémarrage du réseau" systemctl restart networking
}

change_hostname() {
    local current new
    current="$(hostname)"
    while true; do
        new="$(ui_input "Nom de la machine" "Nom actuel : $current\n\nNouveau nom (lettres, chiffres, tirets ; 63 caractères max) :" "${new:-$current}")" || return 0
        [[ "$new" == "$current" ]] && return 0
        validate_hostname "$new" && break
        ui_error "Nom de la machine" "Nom invalide : $new"
    done
    ui_yesno "Nom de la machine" "Renommer « $current » en « $new » ?" oui || return 0
    if ! hostnamectl set-hostname "$new"; then
        ui_error "Nom de la machine" "Échec de hostnamectl."
        return 1
    fi
    # Sans cette ligne, sudo affiche « unable to resolve host »
    if grep -q '^127\.0\.1\.1[[:space:]]' /etc/hosts; then
        sed -i "s/^127\.0\.1\.1[[:space:]].*/127.0.1.1\t$new/" /etc/hosts
    else
        printf '127.0.1.1\t%s\n' "$new" >> /etc/hosts
    fi
    log_msg INFO "hostname : $current -> $new"
    ui_ok "Nom de la machine" "La machine s'appelle maintenant $new."
}
