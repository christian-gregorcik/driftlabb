#!/usr/bin/env bash
# Återställer en säkerhetskopia efter att checksumman kontrollerats.
# Packar upp i en tillfällig katalog först och byter sedan plats,
# så målet aldrig blir halvskrivet.
set -euo pipefail

ARCHIVE="${1:?ange arkivfil}"
TARGET="${2:?ange målkatalog}"

[[ -f "$ARCHIVE" && -f "$ARCHIVE.sha256" ]] || { echo "arkiv eller checksumma saknas" >&2; exit 1; }
(cd "$(dirname "$ARCHIVE")" && sha256sum --quiet -c "$(basename "$ARCHIVE").sha256" >&2) \
  || { echo "checksumman stämmer inte, avbryter" >&2; exit 2; }

parent=$(dirname "$TARGET")
mkdir -p "$parent"
staging=$(mktemp -d "$parent/.restore.XXXXXX")
trap 'rm -rf "$staging"' EXIT
tar -C "$staging" -xzf "$ARCHIVE"

if [[ -e "$TARGET" ]]; then
  mv "$TARGET" "$TARGET.old.$$"
fi
mv "$staging" "$TARGET"
trap - EXIT
rm -rf "$TARGET.old.$$"
echo "återställt till $TARGET"
