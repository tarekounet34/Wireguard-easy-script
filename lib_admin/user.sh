#!/bin/bash
# Gestion des comptes utilisateurs

MIN_PASSWORD_LENGTH=8
USER_SCRIPT_DIRNAME="wireguard-script-manager"
AUTOSTART_MARKER="# Auto-start Wireguard management script"
AUTOSTART_LINE='[[ $- == *i* ]] && cd ~/wireguard-script-manager && exec bash ./config_wg.sh'

user_management_menu() {
    local users items u choice
    while true; do
        mapfile -t users < <(list_human_users)
        items=()
        for u in "${users[@]}"; do
            items+=("$u" "$(user_summary "$u")")
        done
        items+=("+" "➕ Ajouter un utilisateur")
        choice="$(ui_menu "Utilisateurs" "${#users[@]} compte(s). Choisissez un compte pour le gérer :" "${items[@]}")" || return 0
        if [[ "$choice" == "+" ]]; then
            user_create
        else
            user_actions_menu "$choice"
        fi
    done
}

user_summary() {
    local u="$1" flags=()
    passwd -S "$u" 2>/dev/null | awk '{exit $2 != "L"}' && flags+=("🔒 verrouillé")
    id -nG "$u" 2>/dev/null | grep -qw sudo && flags+=("sudo")
    id -nG "$u" 2>/dev/null | grep -qw docker && flags+=("docker")
    [[ -f "$(user_home "$u")/docker-wireguard/docker-compose.yml" ]] && flags+=("WireGuard")
    user_autostart_enabled "$u" && flags+=("lancement auto")
    local IFS=","
    echo "${flags[*]:-—}" | sed 's/,/, /g'
}

user_actions_menu() {
    local u="$1" choice lock_label
    while is_human_user "$u"; do
        lock_label="🔒 Verrouiller le compte"
        passwd -S "$u" 2>/dev/null | awk '{exit $2 != "L"}' && lock_label="🔓 Déverrouiller le compte"
        local auto_label="▶️  Activer le lancement auto du gestionnaire WireGuard"
        user_autostart_enabled "$u" && auto_label="⏹️  Désactiver le lancement auto du gestionnaire WireGuard"
        choice="$(ui_menu "Compte $u" "$(user_summary "$u")" \
            info     "ℹ️  Informations" \
            password "🔑 Changer le mot de passe" \
            groups   "👥 Groupes" \
            lock     "$lock_label" \
            expiry   "⏳ Expiration du mot de passe" \
            sshkeys  "🗝️  Clés SSH" \
            install  "📦 Installer / réinstaller le gestionnaire WireGuard" \
            autostart "$auto_label" \
            delete   "🗑️  Supprimer le compte")" || return 0
        case "$choice" in
            info)      user_info "$u" ;;
            password)  user_set_password "$u" ;;
            groups)    user_groups "$u" ;;
            lock)      user_toggle_lock "$u" ;;
            expiry)    user_expiry "$u" ;;
            sshkeys)   ssh_keys_menu "$u" ;;
            install)   user_provision "$u" ;;
            autostart) user_toggle_autostart "$u" ;;
            delete)    user_delete "$u" && return 0 ;;
        esac
    done
}

# Demande un mot de passe (saisi ou généré) et le place dans ASKED_PASSWORD ;
# USER_PASS_GENERATED=1 s'il a été généré. Retourne 1 si annulé.
ask_password() {
    local who="$1" choice p1 p2
    USER_PASS_GENERATED=0
    choice="$(ui_menu "Mot de passe de $who" "Comment définir le mot de passe ?" \
        manual "Le saisir" \
        auto   "En générer un (16 caractères)")" || return 1
    if [[ "$choice" == "auto" ]]; then
        USER_PASS_GENERATED=1
        ASKED_PASSWORD="$(generate_password 16)"
        return 0
    fi
    while true; do
        p1="$(ui_password "Mot de passe de $who" "Mot de passe (minimum $MIN_PASSWORD_LENGTH caractères) :")" || return 1
        if (( ${#p1} < MIN_PASSWORD_LENGTH )); then
            ui_error "Mot de passe" "Trop court (minimum $MIN_PASSWORD_LENGTH caractères)."
            continue
        fi
        p2="$(ui_password "Mot de passe de $who" "Confirmez le mot de passe :")" || return 1
        [[ "$p1" == "$p2" ]] && { ASKED_PASSWORD="$p1"; return 0; }
        ui_error "Mot de passe" "Les mots de passe ne correspondent pas."
    done
}

user_create() {
    local title="Nouvel utilisateur" name pass
    while true; do
        name="$(ui_input "$title" "Nom d'utilisateur (minuscules, chiffres, - et _ ; 2 à 32 caractères) :" "${name:-}")" || return 0
        if ! validate_username "$name"; then
            ui_error "$title" "Nom invalide ou réservé : « $name »."
        elif id "$name" >/dev/null 2>&1; then
            ui_error "$title" "Le compte « $name » existe déjà."
        else
            break
        fi
    done
    ask_password "$name" || return 0
    pass="$ASKED_PASSWORD"; ASKED_PASSWORD=""

    ui_yesno "$title" "Créer le compte suivant ?\n\nUtilisateur : $name\nShell : /bin/bash\nGroupes : docker\nDossier : /home/$name" oui || return 0

    getent group docker >/dev/null || groupadd docker
    if ! useradd -m -s /bin/bash -G docker "$name"; then
        ui_error "$title" "Échec de la création du compte $name."
        return 1
    fi
    if ! printf '%s:%s\n' "$name" "$pass" | chpasswd; then
        userdel -r "$name" 2>/dev/null
        ui_error "$title" "Échec de la définition du mot de passe : compte annulé."
        return 1
    fi
    log_msg INFO "compte créé : $name"
    if (( USER_PASS_GENERATED )); then
        ui_msg "$title" "Compte $name créé.\n\nMot de passe généré (affiché une seule fois, notez-le) :\n\n    $pass"
    else
        ui_ok "$title" "Compte $name créé."
    fi
    if ui_yesno "$title" "Installer le gestionnaire WireGuard pour $name ?\n(il sera lancé automatiquement à la connexion)" oui; then
        user_provision "$name" auto
    fi
}

user_set_password() {
    local u="$1" pass
    ask_password "$u" || return 0
    pass="$ASKED_PASSWORD"; ASKED_PASSWORD=""
    if printf '%s:%s\n' "$u" "$pass" | chpasswd; then
        log_msg INFO "mot de passe changé : $u"
        if (( USER_PASS_GENERATED )); then
            ui_msg "Mot de passe" "Nouveau mot de passe de $u (affiché une seule fois) :\n\n    $pass"
        else
            ui_ok "Mot de passe" "Mot de passe de $u modifié."
        fi
    else
        ui_error "Mot de passe" "Échec du changement de mot de passe."
    fi
}

user_groups() {
    local u="$1" g state items=() selected
    local groups=(docker sudo adm users plugdev netdev systemd-journal)
    for g in "${groups[@]}"; do
        getent group "$g" >/dev/null || continue
        state=OFF; id -nG "$u" | grep -qw "$g" && state=ON
        items+=("$g" "" "$state")
    done
    selected="$(ui_checklist "Groupes de $u" "Cochez les groupes (Espace pour cocher/décocher) :" "${items[@]}")" || return 0
    for (( i = 0; i < ${#items[@]}; i += 3 )); do
        g="${items[i]}"
        if grep -qx "$g" <<< "$selected"; then
            [[ "${items[i+2]}" == OFF ]] && usermod -aG "$g" "$u" && log_msg INFO "$u ajouté à $g"
        else
            [[ "${items[i+2]}" == ON ]] && gpasswd -d "$u" "$g" >/dev/null && log_msg INFO "$u retiré de $g"
        fi
    done
    ui_ok "Groupes de $u" "Groupes actuels : $(id -nG "$u")\n\nLes changements s'appliquent à la prochaine connexion."
}

user_toggle_lock() {
    local u="$1"
    if passwd -S "$u" 2>/dev/null | awk '{exit $2 != "L"}'; then
        ui_yesno "Compte $u" "Déverrouiller le compte $u ?" oui && usermod -U "$u" && log_msg INFO "déverrouillé : $u"
    else
        ui_yesno "Compte $u" "Verrouiller le compte $u ?\n\nIl ne pourra plus se connecter par mot de passe." && usermod -L "$u" && log_msg INFO "verrouillé : $u"
    fi
}

user_expiry() {
    local u="$1" choice date
    choice="$(ui_menu "Expiration : $u" "$(chage -l "$u" 2>/dev/null | head -n4)" \
        force  "Forcer le changement à la prochaine connexion" \
        date   "Faire expirer le compte à une date" \
        never  "Supprimer toute expiration")" || return 0
    case "$choice" in
        force) chage -d 0 "$u" && ui_ok "Expiration" "$u devra changer son mot de passe à la prochaine connexion." ;;
        date)
            date="$(ui_input "Expiration : $u" "Date d'expiration du compte (AAAA-MM-JJ) :")" || return 0
            if [[ "$date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] && date -d "$date" >/dev/null 2>&1; then
                chage -E "$date" "$u" && ui_ok "Expiration" "Le compte $u expirera le $date."
            else
                ui_error "Expiration" "Date invalide : $date"
            fi ;;
        never) chage -E -1 -M -1 "$u" && ui_ok "Expiration" "Plus d'expiration pour $u." ;;
    esac
}

user_info() {
    local u="$1" home
    home="$(user_home "$u")"
    ui_text "Informations : $u" "$(
        echo "== Identité =="; id "$u"
        echo; echo "== Compte =="; getent passwd "$u"
        echo; echo "== Mot de passe =="; chage -l "$u" 2>/dev/null
        echo; echo "== Dernières connexions =="; last -n 5 "$u" 2>/dev/null | head -n 5
        echo; echo "== Processus actifs : $(ps -u "$u" --no-headers 2>/dev/null | wc -l)"
        echo; echo "== Espace disque : $(du -sh "$home" 2>/dev/null | cut -f1)"
        echo; echo "== Clés SSH : $(grep -cE '^(ssh|ecdsa|sk-)' "$home/.ssh/authorized_keys" 2>/dev/null || echo 0)"
    )"
}

user_delete() {
    local u="$1" confirm home
    home="$(user_home "$u")"
    confirm="$(ui_input "Supprimer $u" "⚠️  Le compte $u et TOUT son dossier ($home) seront supprimés définitivement.\n\nTapez le nom du compte pour confirmer :")" || return 1
    if [[ "$confirm" != "$u" ]]; then
        ui_msg "Supprimer $u" "Confirmation incorrecte : opération annulée."
        return 1
    fi
    if [[ -f "$home/docker-wireguard/docker-compose.yml" ]] \
        && ui_yesno "Supprimer $u" "Ce compte a une configuration WireGuard.\nArrêter et supprimer son container wg-easy ?" oui; then
        compose_file "$home/docker-wireguard/docker-compose.yml" down
    fi
    pkill -KILL -u "$u" 2>/dev/null
    if userdel -r "$u" 2>/dev/null || ! id "$u" >/dev/null 2>&1; then
        log_msg INFO "compte supprimé : $u"
        ui_ok "Supprimer $u" "Compte $u supprimé."
        return 0
    fi
    ui_error "Supprimer $u" "Échec de la suppression de $u."
    return 1
}

##############################
#   GESTIONNAIRE WIREGUARD   #
##############################

# Copie config_wg.sh et ses modules (fichiers vérifiés de cette installation)
# dans ~/wireguard-script-manager. Avec « auto », active aussi le lancement auto.
user_provision() {
    local u="$1" mode="${2:-}" home dest f
    home="$(user_home "$u")"; dest="$home/$USER_SCRIPT_DIRNAME"
    mkdir -p "$dest/lib"
    for f in config_wg.sh version.txt CHANGELOG.md WG_EASY_VERSION lib/core.sh lib/ui.sh lib/utils.sh lib/docker.sh lib/menu.sh; do
        if [[ -f "$SCRIPT_DIR/$f" ]]; then
            cp "$SCRIPT_DIR/$f" "$dest/$f"
        else
            ui_error "Installation" "Fichier manquant dans $SCRIPT_DIR : $f"
            return 1
        fi
    done
    chmod +x "$dest/config_wg.sh"
    chown -R "$u:" "$dest"
    # Jeton GitHub (dépôt privé) : nécessaire aux mises à jour du compte
    if [[ -s "$SYSTEM_TOKEN_FILE" ]]; then
        install -d -m 700 -o "$u" -g "$(id -gn "$u")" "$home/.config" "$home/.config/wireguard-easy-script"
        install -m 600 -o "$u" -g "$(id -gn "$u")" "$SYSTEM_TOKEN_FILE" "$home/$USER_TOKEN_REL"
    fi
    getent group docker >/dev/null && ! id -nG "$u" | grep -qw docker && usermod -aG docker "$u"
    log_msg INFO "gestionnaire installé pour $u"

    if [[ "$mode" == "auto" ]] || ui_yesno "Installation" "Gestionnaire installé dans $dest.\n\nLe lancer automatiquement à la connexion de $u ?" oui; then
        user_autostart_enable "$u"
    fi
    ui_ok "Installation" "Gestionnaire WireGuard installé pour $u.\nCommande : cd ~/$USER_SCRIPT_DIRNAME && ./config_wg.sh"
}

user_autostart_enabled() {
    grep -qF "$AUTOSTART_LINE" "$(user_home "$1")/.bash_profile" 2>/dev/null
}

user_autostart_enable() {
    local u="$1" profile
    profile="$(user_home "$u")/.bash_profile"
    user_autostart_enabled "$u" && return 0
    if [[ ! -f "$profile" ]]; then
        # Sans cette ligne, créer .bash_profile empêcherait bash de lire ~/.profile
        echo '[ -f ~/.profile ] && . ~/.profile' > "$profile"
    fi
    printf '%s\n%s\n' "$AUTOSTART_MARKER" "$AUTOSTART_LINE" >> "$profile"
    chown "$u:" "$profile"; chmod 644 "$profile"
    log_msg INFO "lancement auto activé : $u"
}

user_toggle_autostart() {
    local u="$1" profile
    profile="$(user_home "$u")/.bash_profile"
    if user_autostart_enabled "$u"; then
        ui_yesno "Lancement auto" "Désactiver le lancement automatique pour $u ?" oui || return 0
        sed -i -e "\|^$AUTOSTART_MARKER\$|d" -e "\|cd ~/$USER_SCRIPT_DIRNAME && exec bash ./config_wg.sh|d" "$profile"
        log_msg INFO "lancement auto désactivé : $u"
    else
        if [[ ! -f "$(user_home "$u")/$USER_SCRIPT_DIRNAME/config_wg.sh" ]]; then
            user_provision "$u" auto
            return
        fi
        user_autostart_enable "$u"
    fi
}
