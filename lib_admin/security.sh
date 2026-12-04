#!/bin/bash
# Sécurité : pare-feu UFW, Fail2ban, mises à jour de sécurité automatiques

AUTO_UPGRADES_FILE="/etc/apt/apt.conf.d/20auto-upgrades"
FAIL2BAN_JAIL="/etc/fail2ban/jail.d/wireguard-easy-script.local"

pkg_installed() { dpkg -s "$1" >/dev/null 2>&1; }

ufw_active()        { has_cmd ufw && ufw status 2>/dev/null | grep -q "Status: active"; }
fail2ban_active()   { systemctl is-active --quiet fail2ban 2>/dev/null; }
autoupdate_active() { pkg_installed unattended-upgrades && grep -qs 'Unattended-Upgrade "1"' "$AUTO_UPGRADES_FILE"; }

_on_off() { "$@" && echo "activé" || echo "désactivé"; }

security_status_text() {
    printf 'Pare-feu UFW : %s\nFail2ban (SSH) : %s\nFail2ban (interface web wg-easy) : %s\nMises à jour de sécurité auto : %s' \
        "$(_on_off ufw_active)" "$(_on_off fail2ban_active)" "$(_on_off fail2ban_wg_active)" "$(_on_off autoupdate_active)"
}

security_menu() {
    local choice
    while true; do
        choice="$(ui_menu "Pare-feu et sécurité" "$(security_status_text)" \
            ufw      "🧱 Pare-feu UFW : configurer / activer" \
            ufw_off  "🚫 Pare-feu UFW : désactiver" \
            ufw_show "📋 Règles du pare-feu" \
            f2b      "👮 Fail2ban (SSH) : activer / désactiver" \
            f2b_wg   "🌐 Fail2ban : protéger l'interface web wg-easy" \
            f2b_show "📋 Adresses bannies" \
            auto     "🔁 Mises à jour de sécurité automatiques")" || return 0
        case "$choice" in
            ufw)      ufw_configure ;;
            ufw_off)  ufw_disable ;;
            ufw_show) has_cmd ufw && ui_text "Règles UFW" "$(ufw status verbose 2>&1)" || ui_msg "UFW" "UFW n'est pas installé." ;;
            f2b)      fail2ban_toggle ;;
            f2b_wg)   fail2ban_wg_toggle ;;
            f2b_show) fail2ban_show ;;
            auto)     autoupdate_toggle ;;
        esac
    done
}

##############################
#   UFW                      #
##############################

# Ports UDP WireGuard de tous les comptes (docker-compose.yml)
wg_all_udp_ports() {
    local u f
    while read -r u; do
        f="$(user_home "$u")/docker-wireguard/docker-compose.yml"
        [[ -f "$f" ]] && wg_udp_port "$f"
    done < <(list_login_accounts) | sort -u
}

ufw_configure() {
    local title="Pare-feu UFW" ssh_ports wg_ports current p
    mapfile -t ssh_ports < <(ssh_ports 2>/dev/null)
    (( ${#ssh_ports[@]} )) || ssh_ports=(22)
    # Port de la session SSH actuelle (au cas où sshd -T ne le donnerait pas)
    current="$(awk '{print $4}' <<< "${SSH_CONNECTION:-}")"
    [[ -n "$current" && ! " ${ssh_ports[*]} " =~ " $current " ]] && ssh_ports+=("$current")
    mapfile -t wg_ports < <(wg_all_udp_ports)

    ui_yesno "$title" "Le pare-feu va :
  • bloquer toutes les connexions entrantes par défaut
  • autoriser SSH : ${ssh_ports[*]}/tcp
  • autoriser WireGuard : ${wg_ports[*]:-aucun port détecté}/udp

💡 Les ports publiés par Docker (interface web wg-easy comprise) passent
avant UFW : leur exposition dépend de votre box, pas de ce pare-feu.

Les règles existantes sont conservées. Continuer ?" oui || return 0

    ui_run "$title" _ufw_apply "${ssh_ports[*]}" "${wg_ports[*]}"
}

_ufw_apply() {
    local p
    apt_install ufw || return 1
    ufw default deny incoming && ufw default allow outgoing || return 1
    for p in $1; do ufw allow "$p/tcp" comment "SSH"; done
    for p in $2; do ufw allow "$p/udp" comment "WireGuard"; done
    ufw --force enable && ufw status verbose
}

ufw_disable() {
    ufw_active || { ui_msg "UFW" "Le pare-feu n'est pas actif."; return 0; }
    ui_yesno "UFW" "Désactiver le pare-feu ?\n(Les règles sont conservées pour une réactivation.)" || return 0
    ufw disable >/dev/null && log_msg WARN "UFW désactivé" && ui_ok "UFW" "Pare-feu désactivé."
}

##############################
#   FAIL2BAN                 #
##############################

_fail2ban_install() {
    apt_install fail2ban || return 1
    mkdir -p "$(dirname "$FAIL2BAN_JAIL")"
    # backend systemd : Debian 12+ n'a plus de /var/log/auth.log par défaut
    cat > "$FAIL2BAN_JAIL" <<EOF
# Géré par Wireguard Easy Script
[sshd]
enabled  = true
backend  = systemd
port     = $(ssh_ports | paste -sd, -)
maxretry = 5
findtime = 10m
bantime  = 1h
EOF
    systemctl enable fail2ban && systemctl restart fail2ban && sleep 2 && fail2ban-client status sshd
}

fail2ban_toggle() {
    if fail2ban_active; then
        ui_yesno "Fail2ban" "Désactiver Fail2ban ?" || return 0
        systemctl disable --now fail2ban && log_msg WARN "Fail2ban désactivé" && ui_ok "Fail2ban" "Fail2ban désactivé."
    else
        ui_yesno "Fail2ban" "Activer Fail2ban ?\n\nUne adresse qui échoue 5 connexions SSH en 10 minutes sera bloquée 1 heure." oui || return 0
        ui_run "Installation de Fail2ban" _fail2ban_install && log_msg INFO "Fail2ban activé"
    fi
}

##############################
#   FAIL2BAN : INTERFACE WEB #
##############################
# wg-easy 15 écrit chaque échec de connexion dans son journal :
#   Security failure: type=password username="admin" ip=203.0.113.5
# Docker le range en JSON dans /var/lib/docker/containers/<id>/<id>-json.log (le nom change à
# chaque recréation du container, d'où le joker). Le bannissement porte sur la chaîne DOCKER-USER
# (ports publiés par Docker, qui passent avant INPUT) et sur INPUT (reverse proxy installé sur la machine).

FAIL2BAN_WG_FILTER="/etc/fail2ban/filter.d/wireguard-easy-web.conf"
FAIL2BAN_WG_JAIL="/etc/fail2ban/jail.d/wireguard-easy-web.local"

fail2ban_wg_active() { [[ -f "$FAIL2BAN_WG_JAIL" ]] && fail2ban_active; }

# Fail2ban ne développe le joker du logpath qu'au démarrage de la prison : après la recréation
# du container (mise à jour de wg-easy), son nouveau journal n'est pas surveillé. On recharge la
# prison si besoin (rapport toutes les 15 min, ouverture du menu, mise à jour par la console).
fail2ban_wg_refresh() {
    local log
    fail2ban_wg_active || return 0
    log="$(docker inspect -f '{{.LogPath}}' "$WG_CONTAINER" 2>/dev/null)"
    [[ -n "$log" ]] || return 0
    fail2ban-client get wireguard-easy-web logpath 2>/dev/null | grep -qF "$log" && return 0
    fail2ban-client reload wireguard-easy-web >/dev/null 2>&1 \
        && log_msg INFO "Fail2ban : journal du nouveau container wg-easy surveillé"
}

_fail2ban_wg_install() {
    apt_install fail2ban || return 1
    mkdir -p "$(dirname "$FAIL2BAN_WG_FILTER")" "$(dirname "$FAIL2BAN_WG_JAIL")"
    # « .* » gourmand : le nom d'utilisateur, saisi par l'attaquant, précède toujours la vraie adresse
    cat > "$FAIL2BAN_WG_FILTER" <<'EOF'
# Géré par Wireguard Easy Script : échecs de connexion à l'interface web de wg-easy (v15)
[Definition]
failregex = ^\{"log":"Security failure: type=(?:password|2fa)\b.* ip=<HOST>\\n"
ignoreregex =
datepattern = "time":"%%Y-%%m-%%dT%%H:%%M:%%S
EOF
    cat > "$FAIL2BAN_WG_JAIL" <<'EOF'
# Géré par Wireguard Easy Script
[wireguard-easy-web]
enabled     = true
filter      = wireguard-easy-web
backend     = auto
logpath     = /var/lib/docker/containers/*/*-json.log
logtimezone = UTC
maxretry    = 5
findtime    = 10m
bantime     = 1h
action      = iptables-allports[name=wg-easy-docker, chain=DOCKER-USER]
              iptables-allports[name=wg-easy-input, chain=INPUT]
EOF
    systemctl enable fail2ban && systemctl restart fail2ban && sleep 2 && fail2ban-client status wireguard-easy-web
}

fail2ban_wg_toggle() {
    local title="Fail2ban : interface web wg-easy"
    if fail2ban_wg_active; then
        ui_yesno "$title" "Ne plus bloquer les adresses qui échouent à se connecter à l'interface web de wg-easy ?" || return 0
        rm -f "$FAIL2BAN_WG_JAIL" "$FAIL2BAN_WG_FILTER"
        systemctl restart fail2ban
        log_msg WARN "Fail2ban : interface web wg-easy non protégée"
        ui_ok "$title" "Protection retirée."
        return 0
    fi
    ui_yesno "$title" "Bloquer pendant 1 heure une adresse qui échoue 5 connexions en 10 minutes à l'interface web de wg-easy (mot de passe ou code de double authentification) ?

• Demande wg-easy 15 ou plus récent : les versions précédentes ne journalisent pas ces échecs.
• Derrière un reverse proxy sur cette machine : réglez TRUSTED_PROXIES dans le docker-compose.yml
  (adresse du proxy), sinon wg-easy journalise l'adresse du proxy, qui serait bloquée.
• Un reverse proxy sur une autre machine doit être protégé là-bas." oui || return 0
    ui_run "Fail2ban : interface web wg-easy" _fail2ban_wg_install && log_msg INFO "Fail2ban : interface web wg-easy protégée"
}

fail2ban_show() {
    if ! fail2ban_active; then
        ui_msg "Fail2ban" "Fail2ban n'est pas actif."
        return 0
    fi
    local ip
    local status
    status="$(fail2ban-client status sshd 2>&1)"
    fail2ban_wg_active && status+="

$(fail2ban-client status wireguard-easy-web 2>&1)"
    ui_text "Fail2ban : adresses bannies" "$status"
    ip="$(ui_input "Fail2ban" "Débloquer une adresse IP (laisser vide pour aucune) :")" || return 0
    [[ -z "$ip" ]] && return 0
    # « unban » retire l'adresse de toutes les prisons (SSH et interface web)
    if validate_ip "$ip" && fail2ban-client unban "$ip" >/dev/null 2>&1; then
        ui_ok "Fail2ban" "$ip débloquée."
    else
        ui_error "Fail2ban" "Impossible de débloquer $ip."
    fi
}

##############################
#   MISES À JOUR AUTO        #
##############################

_autoupdate_enable() {
    apt_install unattended-upgrades apt-listchanges || return 1
    cat > "$AUTO_UPGRADES_FILE" <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
    systemctl enable --now unattended-upgrades && unattended-upgrade --dry-run 2>&1 | tail -n 5
}

autoupdate_toggle() {
    if autoupdate_active; then
        ui_yesno "Mises à jour auto" "Désactiver l'installation automatique des mises à jour de sécurité ?" || return 0
        sed -i 's/Unattended-Upgrade "1"/Unattended-Upgrade "0"/' "$AUTO_UPGRADES_FILE"
        log_msg WARN "mises à jour auto désactivées"
        ui_ok "Mises à jour auto" "Mises à jour automatiques désactivées."
    else
        ui_yesno "Mises à jour auto" "Installer automatiquement chaque jour les mises à jour de sécurité Debian ?\n\n(Docker et wg-easy restent mis à jour depuis les menus.)" oui || return 0
        ui_run "Mises à jour de sécurité automatiques" _autoupdate_enable && log_msg INFO "mises à jour auto activées"
    fi
}
