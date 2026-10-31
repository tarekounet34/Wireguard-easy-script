#!/bin/bash
# Serveur SSH : service, port, options de sécurité et clés autorisées

SSHD_CONFIG="/etc/ssh/sshd_config"

ssh_service_name() {
    if systemctl cat ssh.service >/dev/null 2>&1; then echo ssh; else echo sshd; fi
}
ssh_is_active() { systemctl is-active --quiet "$(ssh_service_name)"; }

# Valeur effective d'une option (sshd -T tient compte des valeurs par défaut et des Include)
get_sshd_option() {
    local key="${1,,}" value
    value="$(sshd -T 2>/dev/null | awk -v k="$key" '$1 == k {print $2; exit}')"
    echo "${value:-$2}"
}

ssh_ports() { sshd -T 2>/dev/null | awk '$1 == "port" {print $2}'; }

# Définit une option dans sshd_config (remplace la première ligne, même commentée,
# sinon l'ajoute), valide avec sshd -t et restaure la sauvegarde en cas d'erreur.
set_sshd_option() {
    local key="$1" value="$2" backup effective
    backup="$SSHD_CONFIG.backup-$(date +%Y%m%d-%H%M%S)"
    cp "$SSHD_CONFIG" "$backup" || return 1
    if grep -qE "^[[:space:]]*#?[[:space:]]*${key}[[:space:]]" "$SSHD_CONFIG"; then
        sed -i -E "0,/^[[:space:]]*#?[[:space:]]*${key}[[:space:]].*/s//$key $value/" "$SSHD_CONFIG"
    else
        echo "$key $value" >> "$SSHD_CONFIG"
    fi
    if ! sshd -t 2>/dev/null; then
        cp "$backup" "$SSHD_CONFIG"
        ui_error "SSH" "Configuration invalide après modification de $key : sauvegarde restaurée."
        return 1
    fi
    log_msg INFO "sshd : $key $value"
    effective="$(get_sshd_option "$key" "$value")"
    if [[ "${effective,,}" != "${value,,}" ]]; then
        ui_msg "SSH" "⚠️  $key reste à « $effective » : un fichier de /etc/ssh/sshd_config.d/ prend le dessus."
    fi
}

ssh_reload() {
    systemctl reload "$(ssh_service_name)" 2>/dev/null || systemctl restart "$(ssh_service_name)"
}

ssh_status_text() {
    local state="inactif"
    ssh_is_active && state="actif"
    printf 'Service : %s • Port(s) : %s\nConnexion root : %s • Mot de passe : %s' \
        "$state" "$(ssh_ports | paste -sd, -)" \
        "$(get_sshd_option PermitRootLogin '?')" "$(get_sshd_option PasswordAuthentication '?')"
}

ssh_menu() {
    local choice
    if ! has_cmd sshd; then
        ui_yesno "SSH" "Le serveur SSH n'est pas installé. L'installer ?" oui || return 0
        ui_run "Installation d'OpenSSH" apt_install openssh-server || return 1
    fi
    while true; do
        choice="$(ui_menu "SSH" "$(ssh_status_text)" \
            keys     "🗝️  Clés SSH autorisées" \
            port     "🔗 Changer le port" \
            root     "👤 Connexion root (PermitRootLogin)" \
            password "🔑 Authentification par mot de passe" \
            service  "⏯️  Activer / désactiver le service" \
            restart  "🔄 Redémarrer le service" \
            close    "🚪 Fermer cette session")" || return 0
        case "$choice" in
            keys)     ssh_keys_account_menu ;;
            port)     ssh_change_port ;;
            root)     ssh_toggle_root ;;
            password) ssh_toggle_password ;;
            service)  ssh_toggle_service ;;
            restart)  ui_run "Redémarrage SSH" systemctl restart "$(ssh_service_name)" ;;
            close)
                if in_ssh_session; then
                    ui_yesno "Session" "Fermer cette session SSH ?" && close_login_session
                else
                    ui_msg "Session" "Vous n'êtes pas connecté en SSH."
                fi ;;
        esac
    done
}

ssh_change_port() {
    local current new
    current="$(ssh_ports | head -n1)"
    while true; do
        new="$(ui_input "Port SSH" "Port actuel : $current\n\nNouveau port (1-65535) :" "${new:-$current}")" || return 0
        validate_port "$new" && break
        ui_error "Port SSH" "Port invalide : $new"
    done
    [[ "$new" == "$current" ]] && return 0
    if port_in_use "$new" tcp; then
        ui_error "Port SSH" "Le port $new est déjà utilisé."
        return 1
    fi
    ui_yesno "Port SSH" "Passer SSH du port $current au port $new ?\n\nLa session actuelle reste ouverte. Testez une nouvelle connexion\n(ssh -p $new ...) AVANT de fermer celle-ci." || return 0

    # Ouvrir le pare-feu avant de changer le port, sinon on se coupe l'accès
    if has_cmd ufw && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw allow "$new/tcp" comment "SSH" >/dev/null
    fi
    set_sshd_option Port "$new" || return 1
    if ssh_reload; then
        ui_ok "Port SSH" "SSH écoute maintenant sur le port $new."
    else
        ui_error "Port SSH" "Échec du rechargement du service SSH."
    fi
}

ssh_toggle_root() {
    local current choice
    current="$(get_sshd_option PermitRootLogin yes)"
    choice="$(ui_menu "Connexion root" "Valeur actuelle : $current" \
        prohibit-password "Par clé uniquement (recommandé)" \
        no                "Interdite" \
        yes               "Autorisée (clé et mot de passe)")" || return 0
    [[ "$choice" == "$current" ]] && return 0
    if [[ "$choice" != "yes" && "${SUDO_USER:-root}" == "root" ]] && in_ssh_session \
        && [[ ! -s /root/.ssh/authorized_keys ]]; then
        ui_yesno "Connexion root" "⚠️  Vous êtes connecté en root sans clé SSH.\nCe réglage peut vous empêcher de vous reconnecter.\n\nContinuer ?" || return 0
    fi
    set_sshd_option PermitRootLogin "$choice" && ssh_reload && ui_ok "Connexion root" "PermitRootLogin $choice"
}

# Nombre total de clés autorisées (root + comptes humains)
ssh_total_keys() {
    local u total=0
    while read -r u; do
        total=$(( total + $(ssh_keys_list "$u" | wc -l) ))
    done < <(list_login_accounts)
    echo "$total"
}

ssh_toggle_password() {
    local current
    current="$(get_sshd_option PasswordAuthentication yes)"
    if [[ "$current" == "yes" ]]; then
        if (( $(ssh_total_keys) == 0 )); then
            ui_error "Mot de passe SSH" "Aucune clé SSH n'est configurée sur ce serveur.\nAjoutez d'abord une clé (menu Clés SSH), sinon plus personne ne pourra se connecter."
            return 1
        fi
        ui_yesno "Mot de passe SSH" "Désactiver l'authentification par mot de passe ?\n\nSeules les clés SSH permettront de se connecter.\nVérifiez qu'une connexion par clé fonctionne avant." || return 0
        set_sshd_option PasswordAuthentication no && ssh_reload && ui_ok "Mot de passe SSH" "Connexion par mot de passe désactivée."
    else
        ui_yesno "Mot de passe SSH" "Réactiver l'authentification par mot de passe ?" oui || return 0
        set_sshd_option PasswordAuthentication yes && ssh_reload && ui_ok "Mot de passe SSH" "Connexion par mot de passe activée."
    fi
}

ssh_toggle_service() {
    local svc; svc="$(ssh_service_name)"
    if ssh_is_active; then
        if in_ssh_session; then
            local confirm
            confirm="$(ui_input "Désactiver SSH" "🚨 Vous êtes connecté en SSH : désactiver le service vous coupera l'accès.\nIl faudra un accès console pour le réactiver.\n\nTapez DESACTIVER pour confirmer :")" || return 0
            [[ "$confirm" == "DESACTIVER" ]] || { ui_msg "Désactiver SSH" "Opération annulée."; return 0; }
        else
            ui_yesno "Désactiver SSH" "Arrêter et désactiver le service SSH ?" || return 0
        fi
        log_msg WARN "désactivation du service SSH"
        systemctl disable --now "$svc"
    else
        ui_yesno "Activer SSH" "Activer et démarrer le service SSH ?" oui || return 0
        systemctl enable --now "$svc" && ui_ok "SSH" "Service SSH actif."
    fi
}

##############################
#   CLÉS AUTORISÉES          #
##############################

ssh_auth_file() { echo "$(user_home "$1")/.ssh/authorized_keys"; }

# Lignes de clés valides (hors commentaires et lignes vides)
ssh_keys_list() {
    local file; file="$(ssh_auth_file "$1")"
    [[ -f "$file" ]] && grep -vE '^[[:space:]]*(#|$)' "$file"
    return 0
}

ssh_key_label() {
    local fp
    fp="$(ssh-keygen -l -f /dev/stdin <<< "$1" 2>/dev/null)" || { echo "(clé illisible)"; return; }
    # « 256 SHA256:xxxx commentaire (ED25519) » → « ED25519 commentaire SHA256:xxxx… »
    awk '{t=$NF; gsub(/[()]/, "", t); c=""; for (i = 3; i < NF; i++) c = c $i " "; printf "%-8s %s%s…", t, c, substr($2, 1, 20)}' <<< "$fp"
}

ssh_keys_account_menu() {
    local items=() u choice
    while read -r u; do
        items+=("$u" "$(ssh_keys_list "$u" | wc -l) clé(s)")
    done < <(list_login_accounts)
    choice="$(ui_menu "Clés SSH" "Choisissez le compte :" "${items[@]}")" || return 0
    ssh_keys_menu "$choice"
}

ssh_keys_menu() {
    local u="$1" keys items i choice
    while true; do
        mapfile -t keys < <(ssh_keys_list "$u")
        items=()
        for i in "${!keys[@]}"; do
            items+=("$((i + 1))" "$(ssh_key_label "${keys[i]}")")
        done
        items+=("+" "➕ Ajouter une clé publique")
        choice="$(ui_menu "Clés SSH : $u" "${#keys[@]} clé(s) dans $(ssh_auth_file "$u").\nChoisissez une clé pour la supprimer :" "${items[@]}")" || return 0
        if [[ "$choice" == "+" ]]; then
            ssh_key_add "$u"
        else
            ssh_key_remove "$u" "${keys[choice - 1]}"
        fi
    done
}

ssh_key_add() {
    local u="$1" key file dir
    key="$(ui_input "Ajouter une clé : $u" "Collez la clé publique (contenu de ~/.ssh/id_ed25519.pub côté client) :")" || return 0
    key="$(echo "$key" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    if ! ssh-keygen -l -f /dev/stdin <<< "$key" >/dev/null 2>&1; then
        ui_error "Ajouter une clé" "Ce texte n'est pas une clé publique SSH valide.\nElle doit commencer par ssh-ed25519, ssh-rsa, ecdsa-..."
        return 1
    fi
    file="$(ssh_auth_file "$u")"; dir="$(dirname "$file")"
    if grep -qF "$(awk '{print $2}' <<< "$key")" "$file" 2>/dev/null; then
        ui_msg "Ajouter une clé" "Cette clé est déjà autorisée pour $u."
        return 0
    fi
    mkdir -p "$dir" && chmod 700 "$dir"
    echo "$key" >> "$file"
    chmod 600 "$file"
    chown -R "$u:" "$dir"
    log_msg INFO "clé SSH ajoutée pour $u : $(ssh_key_label "$key")"
    ui_ok "Ajouter une clé" "Clé ajoutée pour $u :\n$(ssh_key_label "$key")"
}

ssh_key_remove() {
    local u="$1" key="$2" file tmp
    file="$(ssh_auth_file "$u")"
    ui_yesno "Supprimer une clé" "Supprimer cette clé de $u ?\n\n$(ssh_key_label "$key")" || return 0
    if [[ "$u" == "${SUDO_USER:-root}" ]] && in_ssh_session && (( $(ssh_keys_list "$u" | wc -l) == 1 )) \
        && [[ "$(get_sshd_option PasswordAuthentication yes)" == "no" ]]; then
        ui_yesno "Supprimer une clé" "⚠️  C'est la dernière clé de votre compte et les mots de passe SSH sont désactivés.\nVous ne pourrez plus vous connecter. Continuer ?" || return 0
    fi
    tmp="$(mktemp)"
    grep -vxF "$key" "$file" > "$tmp"
    cat "$tmp" > "$file"   # conserve propriétaire et droits
    rm -f "$tmp"
    log_msg INFO "clé SSH supprimée pour $u"
}
