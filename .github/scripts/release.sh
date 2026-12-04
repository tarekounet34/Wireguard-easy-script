#!/usr/bin/env bash
# Prépare une release : version, CHANGELOG, SHA256SUMS, signature, commit et tag (sans pousser).
# Usage : release.sh patch|minor|major
# Entrées facultatives (variables d'environnement, éléments séparés par « ; ») :
#   AJOUTE, MODIFIE, CORRIGE   sinon : titres des commits depuis la dernière version
#   WG_SIGNING_KEY             clé privée PEM (contenu), WG_SIGNING_PASSPHRASE sa phrase de passe
set -euo pipefail

type="${1:-}"
[[ "$type" =~ ^(patch|minor|major)$ ]] || { echo "Type attendu : patch, minor ou major" >&2; exit 1; }
[[ -z "$(git status --porcelain)" ]] || { echo "Arbre de travail modifié : release refusée" >&2; exit 1; }

last="$(head -n1 version.txt | tr -d '\r\n ')"
IFS=. read -r major minor patch <<< "$last"
case "$type" in
    major) new="$((major + 1)).0.0" ;;
    minor) new="$major.$((minor + 1)).0" ;;
    patch) new="$major.$minor.$((patch + 1))" ;;
esac
! git rev-parse -q --verify "refs/tags/v$new" >/dev/null || { echo "Le tag v$new existe déjà" >&2; exit 1; }

# Une section du CHANGELOG à partir d'une liste « a ; b ; c »
section() {
    local title="$1" items="$2" item
    [[ -n "${items// }" ]] || return 0
    printf '\n#### %s\n' "$title"
    IFS=';' read -ra list <<< "$items"
    for item in "${list[@]}"; do
        item="$(sed 's/^ *//; s/ *$//' <<< "$item")"
        [[ -n "$item" ]] && printf -- '- %s\n' "$item"
    done
}

entry="$(printf '### [%s] - %s\n' "$new" "$(date -u +%F)"
    section "✅ Ajouté" "${AJOUTE:-}"
    section "🔄 Modifié" "${MODIFIE:-}"
    section "🐛 Corrigé" "${CORRIGE:-}")"
if [[ "$entry" != *"####"* ]]; then
    # Aucune note saisie : titres des commits depuis la dernière version (hors fusions et releases)
    commits="$(git log "v$last..HEAD" --no-merges --format='%s' | grep -v '^🔖 Release' | paste -sd ';' || true)"
    [[ -n "$commits" ]] || { echo "Aucun changement depuis v$last" >&2; exit 1; }
    entry="$entry"$'\n'"$(section "🔄 Modifié" "$commits")"
fi

# Nouvelle entrée sous le titre du CHANGELOG
{ head -n1 CHANGELOG.md; printf '\n%s\n' "$entry"; tail -n +2 CHANGELOG.md; } > CHANGELOG.new
mv CHANGELOG.new CHANGELOG.md
echo "$new" > version.txt

# Sommes de contrôle vérifiées par les machines (format sha256sum)
files=(admin_menu.sh config_wg.sh version.txt CHANGELOG.md WG_EASY_VERSION lib/*.sh lib_admin/*.sh)
printf '%s\n' "${files[@]}" | LC_ALL=C sort | xargs sha256sum > SHA256SUMS

# Signature : obligatoire dès qu'une clé publique est dans les scripts
pubkey="$(sed -n 's/^WG_SIGNING_PUBKEY="\(.*\)"$/\1/p' admin_menu.sh)"
[[ "$pubkey" == "$(sed -n 's/^WG_SIGNING_PUBKEY="\(.*\)"$/\1/p' config_wg.sh)" ]] \
    || { echo "Clés publiques différentes dans admin_menu.sh et config_wg.sh" >&2; exit 1; }
if [[ -n "$pubkey" ]]; then
    [[ -n "${WG_SIGNING_KEY:-}" ]] || { echo "Clé de signature absente (secret WG_SIGNING_KEY) : release refusée" >&2; exit 1; }
    tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
    (umask 077; printf '%s\n' "$WG_SIGNING_KEY" > "$tmp/key.pem")
    export WG_SIGNING_PASSPHRASE="${WG_SIGNING_PASSPHRASE:-}"
    openssl dgst -sha256 -sign "$tmp/key.pem" -passin env:WG_SIGNING_PASSPHRASE -out "$tmp/sig" SHA256SUMS
    { base64 -w0 "$tmp/sig"; echo; } > SHA256SUMS.sig
    # Contrôle avec la clé publique des scripts : une clé privée qui ne correspond pas est refusée
    printf -- '-----BEGIN PUBLIC KEY-----\n%s\n-----END PUBLIC KEY-----\n' "$pubkey" > "$tmp/pub.pem"
    openssl dgst -sha256 -verify "$tmp/pub.pem" -signature "$tmp/sig" SHA256SUMS >/dev/null \
        || { echo "La clé privée ne correspond pas à WG_SIGNING_PUBKEY" >&2; exit 1; }
fi
sha256sum -c --quiet --strict SHA256SUMS

git add CHANGELOG.md version.txt SHA256SUMS
[[ -f SHA256SUMS.sig ]] && git add SHA256SUMS.sig
git commit -q -m "🔖 Release v$new"
git tag -a "v$new" -m "v$last > v$new"
echo "Release v$new prête (commit et tag locaux)"
printf '%s\n' "$entry"
