#!/bin/bash
# Déploie la copie locale du projet sur une VM de test via SSH (à lancer depuis WSL/Linux).
#
# Usage : ./deploy_vm.sh [options] utilisateur@hote
#   -p PORT    Port SSH (défaut : 22)
#   -d DOSSIER Dossier cible sur la VM (défaut : ~/Wireguard-easy-script)
#   -r SCRIPT  Lance ensuite le script : admin (sudo admin_menu.sh) ou config (config_wg.sh)
#   -c         Vérifie d'abord la syntaxe et SHA256SUMS en local
#
# Les scripts sont lancés avec WG_SKIP_UPDATE=1 pour que la mise à jour
# automatique n'écrase pas le code testé par la version publiée sur GitHub.

set -euo pipefail

PORT=22
DEST="Wireguard-easy-script"
RUN=""
CHECK=0

usage() { sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

while getopts ":p:d:r:ch" opt; do
    case $opt in
        p) PORT="$OPTARG" ;;
        d) DEST="$OPTARG" ;;
        r) RUN="$OPTARG" ;;
        c) CHECK=1 ;;
        h) usage ;;
        *) usage 1 ;;
    esac
done
shift $((OPTIND - 1))
[[ $# -eq 1 ]] || usage 1
TARGET="$1"

case "$RUN" in
    ""|admin|config) ;;
    *) echo "❌ -r attend 'admin' ou 'config'"; exit 1 ;;
esac

for cmd in ssh tar; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "❌ '$cmd' introuvable. Installez-le : sudo apt install -y openssh-client tar"
        exit 1
    fi
done

cd "$(dirname "$(readlink -f "$0")")"

if [[ $CHECK -eq 1 ]]; then
    echo "🔍 Vérifications locales..."
    for f in *.sh lib/*.sh lib_admin/*.sh; do bash -n "$f"; done
    if grep -lq $'\r' ./*.sh lib/*.sh lib_admin/*.sh 2>/dev/null; then
        echo "❌ Fins de ligne CRLF détectées dans des .sh"; exit 1
    fi
    sha256sum -c --strict --quiet SHA256SUMS || echo "⚠️  SHA256SUMS non à jour (normal hors release)"
fi

SSH=(ssh -p "$PORT" -o ConnectTimeout=10)

echo "📦 Envoi vers $TARGET:$DEST ..."
# tar via SSH : pas besoin de rsync sur la VM ; .git et fichiers Windows exclus
tar --exclude=.git --exclude=.github --exclude=server --exclude='*.ps1' --exclude='*.backup.*' -czf - . \
    | "${SSH[@]}" "$TARGET" "mkdir -p '$DEST' && tar -xzf - -C '$DEST' && chmod +x '$DEST'/*.sh '$DEST'/lib/*.sh '$DEST'/lib_admin/*.sh"
echo "✅ Déploiement terminé."

case "$RUN" in
    # En root (Debian minimal sans sudo), pas de sudo
    admin)  exec "${SSH[@]}" -t "$TARGET" "cd '$DEST' && if [ \"\$(id -u)\" -eq 0 ]; then WG_SKIP_UPDATE=1 ./admin_menu.sh; else sudo WG_SKIP_UPDATE=1 ./admin_menu.sh; fi" ;;
    config) exec "${SSH[@]}" -t "$TARGET" "cd '$DEST' && WG_SKIP_UPDATE=1 ./config_wg.sh" ;;
esac
