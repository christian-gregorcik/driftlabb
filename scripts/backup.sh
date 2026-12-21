#!/usr/bin/env bash
# Säkerhetskopierar en katalog till en tidsstämplad tar.gz med SHA-256-summa
# och behåller bara de KEEP senaste kopiorna.
set -euo pipefail

SRC="${1:?ange katalog att säkerhetskopiera}"
DEST="${2:?ange målkatalog}"
KEEP="${KEEP:-7}"

[[ -d "$SRC" ]] || { echo "finns inte: $SRC" >&2; exit 1; }
[[ "$KEEP" =~ ^[1-9][0-9]*$ ]] || { echo "KEEP måste vara ett positivt heltal" >&2; exit 1; }
mkdir -p "$DEST"

stamp=$(date -u +%Y%m%dT%H%M%SZ)
name="backup-$stamp.tar.gz"
tmp=$(mktemp "$DEST/.tmp.XXXXXX")
trap 'rm -f "$tmp"' EXIT

tar -C "$SRC" -czf "$tmp" .
mv "$tmp" "$DEST/$name"
(cd "$DEST" && sha256sum "$name" > "$name.sha256")
trap - EXIT

# Gallra: sortera på namn (tidsstämpeln sorterar rätt) och ta bort de äldsta.
mapfile -t all < <(find "$DEST" -maxdepth 1 -name 'backup-*.tar.gz' -printf '%f\n' | sort)
excess=$(( ${#all[@]} - KEEP ))
for (( i=0; i<excess; i++ )); do
  rm -f "$DEST/${all[$i]}" "$DEST/${all[$i]}.sha256"
done
echo "$DEST/$name"
