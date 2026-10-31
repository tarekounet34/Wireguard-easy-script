#!/bin/bash
# Validation des saisies et petites fonctions utilitaires

validate_port() {
    [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

validate_ip() {
    local ip="$1" octet
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS=. read -r -a octets <<< "$ip"
    for octet in "${octets[@]}"; do
        (( 10#$octet <= 255 )) || return 1
    done
}

validate_cidr() {
    [[ "$1" =~ ^[0-9]{1,2}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 32 ))
}

validate_username() {
    [[ "$1" =~ ^[a-z][a-z0-9_-]{1,31}$ ]] || return 1
    [[ ! "$1" =~ ^(root|daemon|bin|sys|sync|games|man|lp|mail|news|uucp|proxy|www-data|backup|list|irc|gnats|nobody|sshd|messagebus|uuidd|docker|systemd.*)$ ]]
}

validate_hostname() {
    [[ ${#1} -le 63 && "$1" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$ ]]
}

cidr_to_netmask() {
    local cidr="$1" mask="" i bits
    for (( i = 0; i < 4; i++ )); do
        bits=$(( cidr >= 8 ? 8 : (cidr > 0 ? cidr : 0) ))
        mask+="$(( 256 - (1 << (8 - bits)) ))"
        (( i < 3 )) && mask+="."
        cidr=$(( cidr - bits ))
    done
    echo "$mask"
}

# Vrai si un port est déjà en écoute (tcp|udp)
port_in_use() {
    local port="$1" proto="${2:-tcp}" flag="-ltn"
    [[ "$proto" == "udp" ]] && flag="-lun"
    has_cmd ss || return 1
    ss -H $flag 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}\$"
}

# Mot de passe aléatoire (sans caractères ambigus pour la saisie)
generate_password() {
    local length="${1:-16}" pass=""
    while (( ${#pass} < length )); do
        pass+="$(tr -dc 'A-HJ-NP-Za-km-z2-9!@#%+=_-' < /dev/urandom 2>/dev/null | head -c "$length")"
    done
    echo "${pass:0:length}"
}

# Durée en secondes → « 3 j 04 h 12 min »
format_duration() {
    local s="$1"
    printf '%d j %02d h %02d min' $(( s / 86400 )) $(( s % 86400 / 3600 )) $(( s % 3600 / 60 ))
}
