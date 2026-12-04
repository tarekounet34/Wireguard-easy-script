#!/bin/bash
# Interface utilisateur : boîtes whiptail, avec repli en mode texte si
# whiptail est absent (ou si WG_UI=text).
#
# Toute l'interface est dessinée sur stderr : les fonctions restent utilisables
# à l'intérieur d'une capture $(...) sans que l'affichage soit avalé.
#
# Conventions :
#   - ui_menu / ui_input / ui_password / ui_checklist écrivent le résultat sur
#     la sortie standard et retournent 1 si l'utilisateur annule (Échap/Retour).
#   - ui_yesno retourne 0 pour Oui, 1 pour Non.

UI_BACKTITLE="Wireguard Easy Script"
UI_WHIPTAIL=0

ui_init() {
    UI_WHIPTAIL=0
    if [[ "${WG_UI:-}" != "text" ]] && has_cmd whiptail && [[ -t 0 && -t 1 ]]; then
        UI_WHIPTAIL=1
    fi
    UI_BACKTITLE="Wireguard Easy Script v$(app_version) • $APP_AUTHOR"
}

# Calcule UI_H / UI_W selon la taille du terminal
_ui_size() {
    local lines cols
    lines="$(tput lines 2>/dev/null || echo 24)"
    cols="$(tput cols 2>/dev/null || echo 80)"
    UI_H=$(( lines - 3 )); (( UI_H > 32 )) && UI_H=32; (( UI_H < 10 )) && UI_H=10
    # 90 colonnes au plus ; sur un écran étroit (client SSH mobile), presque toute la largeur
    UI_W=$(( cols - 8 ));  (( UI_W > 90 )) && UI_W=90
    (( UI_W < 50 )) && UI_W=$(( cols - 2 < 50 ? cols - 2 : 50 ))
}

# Appel whiptail : le résultat (stderr de whiptail) est renvoyé sur stdout
_wt() {
    whiptail --backtitle "$UI_BACKTITLE" "$@" 3>&1 1>&2 2>&3
}

# Lignes occupées par un texte dans une boîte, retours à la ligne automatiques compris
# (marge de 6 colonnes : bordures, et coupure aux espaces de whiptail)
_ui_lines() {
    # Coupure aux espaces comme whiptail, sur la largeur utile (boîte moins bordures et marges).
    # length() de mawk compte les octets : les accents surestiment un peu, jamais l'inverse.
    printf '%b\n' "$1" | awk -v w=$(( UI_W - 4 )) '
        {
            n++; match($0, /^ */); len = RLENGTH
            for (i = 1; i <= NF; i++) {
                l = length($i)
                if (len > 0 && len + 1 + l > w) { n++; len = 0 }
                len += (len > 0 ? 1 : 0) + l
                while (len > w) { n++; len -= w }   # mot plus long que la ligne
            }
        }
        END { print n + 0 }'
}

# Hauteur de boîte limitée à l'écran
_ui_fit() { echo $(( $1 > UI_H ? UI_H : $1 )); }

# Hauteur et nombre de lignes visibles d'une liste (menu, cases à cocher) :
# la boîte s'ajuste au contenu, la liste défile seulement si l'écran est trop petit
_ui_list_size() {
    local text_h="$1" count="$2"
    UI_BOX_H="$(_ui_fit $(( text_h + count + 7 )))"
    UI_LIST_H=$(( UI_BOX_H - text_h - 7 ))
    (( UI_LIST_H < 3 )) && UI_LIST_H=3
}

# En mode texte, tout l'affichage va sur stderr : stdout est réservé au résultat
_ui_header() {
    {
        clear
        echo -e "\e[1;36m═══ $1 ═══\e[0m"
        [[ -n "${2:-}" ]] && echo -e "$2"
        echo
    } >&2
}

ui_pause() {
    read -n1 -s -r -p $'\n\e[90mAppuyez sur une touche pour continuer...\e[0m'
    echo >&2
}

# ui_menu TITRE TEXTE TAG LIBELLÉ [TAG LIBELLÉ...]
ui_menu() {
    local title="$1" text="$2"; shift 2
    if (( UI_WHIPTAIL )); then
        _ui_size
        _ui_list_size "$(_ui_lines "$text")" $(( $# / 2 ))
        _wt --title " $title " --ok-button "Valider" --cancel-button "Retour" \
            --menu "$text" "$UI_BOX_H" "$UI_W" "$UI_LIST_H" "$@"
        return
    fi
    _ui_header "$title" "$text"
    local args=("$@") i tags=()
    for (( i = 0; i < ${#args[@]}; i += 2 )); do
        printf '  \e[1;36m%3s\e[0m  %s\n' "${args[i]}" "${args[i+1]}" >&2
        tags+=("${args[i]}")
    done
    local choice
    read -r -p $'\n\e[1;33mVotre choix (Entrée = retour) : \e[0m' choice
    [[ -n "$choice" ]] || return 1
    for i in "${tags[@]}"; do
        [[ "$i" == "$choice" ]] && { echo "$choice"; return 0; }
    done
    return 1
}

# ui_yesno TITRE TEXTE [oui|non]  (défaut : non)
ui_yesno() {
    local title="$1" text="$2" default="${3:-non}"
    if (( UI_WHIPTAIL )); then
        _ui_size
        local opts=(--yes-button "Oui" --no-button "Non")
        [[ "$default" == "non" ]] && opts+=(--defaultno)
        whiptail --backtitle "$UI_BACKTITLE" --title " $title " "${opts[@]}" \
            --yesno "$text" "$(_ui_fit $(( $(_ui_lines "$text") + 7 )))" "$UI_W" >&2
        return
    fi
    _ui_header "$title" "$text"
    local hint="[o/N]" answer
    [[ "$default" == "oui" ]] && hint="[O/n]"
    read -r -p $'\e[1;33m'"Confirmer ? $hint : "$'\e[0m' answer
    answer="${answer,,}"
    [[ -z "$answer" ]] && { [[ "$default" == "oui" ]]; return; }
    [[ "$answer" == o* || "$answer" == y* ]]
}

# ui_input TITRE TEXTE [VALEUR_PAR_DÉFAUT]
ui_input() {
    local title="$1" text="$2" default="${3:-}"
    if (( UI_WHIPTAIL )); then
        _ui_size
        _wt --title " $title " --ok-button "Valider" --cancel-button "Annuler" \
            --inputbox "$text" "$(_ui_fit $(( $(_ui_lines "$text") + 7 )))" "$UI_W" "$default"
        return
    fi
    _ui_header "$title" "$text"
    local value
    [[ -n "$default" ]] && echo -e "\e[90m(Entrée = $default)\e[0m" >&2
    read -r -e -i "$default" -p $'\e[1;33m→ \e[0m' value || return 1
    echo "${value:-$default}"
}

ui_password() {
    local title="$1" text="$2"
    if (( UI_WHIPTAIL )); then
        _ui_size
        _wt --title " $title " --ok-button "Valider" --cancel-button "Annuler" \
            --passwordbox "$text" "$(_ui_fit $(( $(_ui_lines "$text") + 7 )))" "$UI_W"
        return
    fi
    _ui_header "$title" "$text"
    local value
    read -r -s -p $'\e[1;33m→ \e[0m' value || return 1
    echo >&2
    echo "$value"
}

# ui_checklist TITRE TEXTE TAG LIBELLÉ ON|OFF [...]  → tags cochés, un par ligne
ui_checklist() {
    local title="$1" text="$2"; shift 2
    if (( UI_WHIPTAIL )); then
        _ui_size
        _ui_list_size "$(_ui_lines "$text")" $(( $# / 3 ))
        local out
        out="$(_wt --title " $title " --separate-output --ok-button "Valider" --cancel-button "Annuler" \
            --checklist "$text" "$UI_BOX_H" "$UI_W" "$UI_LIST_H" "$@")" || return 1
        [[ -n "$out" ]] && printf '%s\n' "$out"
        return 0
    fi
    _ui_header "$title" "$text"
    local args=("$@") i mark selected=()
    for (( i = 0; i < ${#args[@]}; i += 3 )); do
        mark=" "; [[ "${args[i+2]}" == "ON" ]] && mark="x"
        printf '  [%s] \e[1;36m%s\e[0m  %s\n' "$mark" "${args[i]}" "${args[i+1]}" >&2
        [[ "$mark" == "x" ]] && selected+=("${args[i]}")
    done
    local value
    read -r -e -i "${selected[*]}" -p $'\n\e[1;33mÉléments cochés (séparés par des espaces) : \e[0m' value || return 1
    for i in $value; do echo "$i"; done
}

# ui_msg TITRE TEXTE
ui_msg() {
    local title="$1" text="$2"
    if (( UI_WHIPTAIL )); then
        _ui_size
        local h; h="$(_ui_fit $(( $(_ui_lines "$text") + 7 )))"
        whiptail --backtitle "$UI_BACKTITLE" --title " $title " --ok-button "OK" \
            --scrolltext --msgbox "$text" "$h" "$UI_W" >&2
        return 0
    fi
    _ui_header "$title" "$text"
    ui_pause
}

ui_error() { log_msg ERROR "$1: $2"; ui_msg "❌ $1" "$2"; }
ui_ok()    { ui_msg "✅ $1" "$2"; }

# ui_textfile TITRE FICHIER : affiche un fichier dans une fenêtre défilante
ui_textfile() {
    local title="$1" file="$2"
    if (( UI_WHIPTAIL )); then
        _ui_size
        whiptail --backtitle "$UI_BACKTITLE" --title " $title " --scrolltext \
            --textbox "$file" "$UI_H" "$UI_W" >&2
        return 0
    fi
    _ui_header "$title"
    if has_cmd less; then less -R "$file"; else cat "$file"; ui_pause; fi
}

# ui_text TITRE CONTENU : comme ui_textfile, pour un texte
ui_text() {
    local tmp
    tmp="$(mktemp)" || return 1
    printf '%s\n' "$2" > "$tmp"
    ui_textfile "$1" "$tmp"
    rm -f "$tmp"
}

# ui_run TITRE COMMANDE... : exécute une commande en affichant sa sortie,
# puis attend une touche. Retourne le code de la commande.
ui_run() {
    local title="$1"; shift
    clear
    echo -e "\e[1;36m═══ $title ═══\e[0m\n"
    log_msg INFO "$title: $*"
    "$@"
    local rc=$?
    if (( rc == 0 )); then
        echo -e "\n\e[1;32m✅ Terminé\e[0m"
    else
        echo -e "\n\e[1;31m❌ Échec (code $rc)\e[0m"
        log_msg ERROR "$title: code $rc"
    fi
    ui_pause
    return $rc
}
