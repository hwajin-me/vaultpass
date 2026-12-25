#!/usr/bin/env bash
# Fail if the tracked files, or the commits that a push would publish, contain
# personal identifiers or key material. Prints locations only, never the values.
# The identifiers themselves come from this Mac, so none is listed here.
#   EXTRA_PRIVATE_TERMS="a|b"  more terms to look for (extended regular expression)
set -euo pipefail
cd "$(dirname "$0")/.."
. Scripts/team-id.sh
BASE="${1:-origin/main}"
# The scans below treat "no match" as success, so a bad base must stop here.
git rev-parse -q --verify "$BASE^{commit}" >/dev/null || { echo "✗ Unknown base commit: $BASE. Run git fetch first." >&2; exit 1; }
git merge-base "$BASE" HEAD >/dev/null || { echo "✗ $BASE and HEAD share no history." >&2; exit 1; }
# git grep exits 1 for "no match"; anything higher is a real failure.
scan() { local rc=0; "$@" || rc=$?; [ "$rc" -le 1 ] || { echo "✗ Scan failed: $1 $2" >&2; exit 2; }; }
escape() { sed 's/[][\.*^$+?(){}|/]/\\&/g' <<<"$1"; }
TERMS="$(escape "$TEAM_ID")|/Users/$(escape "$(id -un)")"
EMAIL=$(git config --global user.email || true)
[ -z "$EMAIL" ] || TERMS="$TERMS|$(escape "$EMAIL")"
[ -z "${EXTRA_PRIVATE_TERMS:-}" ] || TERMS="$TERMS|$EXTRA_PRIVATE_TERMS"
KEYS='BEGIN ([A-Z]+ )?PRIVATE KEY|gh[pousr]_[A-Za-z0-9]{30}|github_pat_[A-Za-z0-9_]{30}|AKIA[0-9A-Z]{16}|[^a-z][a-z]{4}-[a-z]{4}-[a-z]{4}-[a-z]{4}[^a-z-]'
bad=0
report() { echo "✗ $1:" >&2; sed 's/^/    /' >&2; bad=1; }

# The unit tests (and one iOS journey that types one) contain made-up SSH keys, so key
# patterns skip them; personal terms do not.
# Two importers name the PEM headers they parse (OpenSSH and PKCS#8) in code. They hold no
# key material, so the key patterns skip them; personal terms still apply to every file.
NO_TESTS=(. ':(exclude)VaultPass/VaultPassTests' ':(exclude)VaultPassiOS/UITests/VaultJourneyTests.swift' ':(exclude)VaultPass/Data/Mappers/OnePasswordExportMapper.swift' ':(exclude)VaultPass/Data/Mappers/OpenSSHKeyCodec.swift')
found=$(scan git grep -lIE -e "$TERMS" HEAD -- .; scan git grep -lIE -e "$KEYS" HEAD -- "${NO_TESTS[@]}")
[ -z "$found" ] || report "Private information in files" <<<"$(sort -u <<<"$found")"
found=$(git log "$BASE..HEAD" --format=%h -G"$TERMS" --extended-regexp
        git log "$BASE..HEAD" --format=%h -G"$KEYS" --extended-regexp -- "${NO_TESTS[@]}")
[ -z "$found" ] || report "Private information in the changes of unpushed commits" <<<"$(sort -u <<<"$found")"
messages=$(git log "$BASE..HEAD" --format='%h %ae %ce %B')
found=$(grep -cE "$TERMS" <<<"$messages" || true)
[ "$found" = 0 ] || report "Private information in author fields or messages" <<<"$found lines"
[ "$bad" = 0 ] && echo "✓ No private information found in what would be pushed."
exit "$bad"
