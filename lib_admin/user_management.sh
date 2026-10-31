#!/bin/bash
# Détection des comptes humains

# Compte humain : UID >= 1000 (hors nobody) avec un shell de connexion réel
is_human_user() {
    local uid shell
    IFS=: read -r _ _ uid _ _ _ shell < <(getent passwd "$1") || return 1
    [[ "$uid" =~ ^[0-9]+$ ]] && (( uid >= 1000 && uid != 65534 )) || return 1
    [[ -n "$shell" && "$shell" != */nologin && "$shell" != */false ]]
}

# Liste les comptes humains, un par ligne
list_human_users() {
    local name uid shell
    while IFS=: read -r name _ uid _ _ _ shell; do
        [[ "$uid" =~ ^[0-9]+$ ]] && (( uid >= 1000 && uid != 65534 )) || continue
        [[ -n "$shell" && "$shell" != */nologin && "$shell" != */false ]] || continue
        echo "$name"
    done < <(getent passwd)
    return 0
}

user_home() { getent passwd "$1" | cut -d: -f6; }

# Comptes pouvant porter des clés SSH : root + comptes humains
list_login_accounts() {
    echo root
    list_human_users
}
