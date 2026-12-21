#!/usr/bin/env bash
# Testar backup.sh och restore.sh: rundtur, gallring och skadad fil.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
w=$(mktemp -d); trap 'rm -rf "$w"' EXIT
fail() { echo "FEL: $*"; exit 1; }

mkdir -p "$w/data/sub"
echo '{"a": "å"}' > "$w/data/notes.json"
echo x > "$w/data/sub/f"

# 1. rundtur
arc=$("$here/scripts/backup.sh" "$w/data" "$w/bk")
"$here/scripts/restore.sh" "$arc" "$w/ut" >/dev/null
diff -r "$w/data" "$w/ut" || fail "återställd data skiljer sig"

# 2. gallring: KEEP=3 efter 5 körningar ger 3 arkiv
for _ in 1 2 3 4 5; do KEEP=3 "$here/scripts/backup.sh" "$w/data" "$w/bk2" >/dev/null; sleep 1; done
n=$(find "$w/bk2" -name 'backup-*.tar.gz' | wc -l)
[[ "$n" == 3 ]] || fail "gallring gav $n arkiv, väntade 3"
[[ $(find "$w/bk2" -name '*.sha256' | wc -l) == 3 ]] || fail "checksummor gallrades inte i takt"

# 3. skadat arkiv vägras och målet lämnas orört
echo gammalt > "$w/ut/markor"
printf 'X' | dd of="$arc" bs=1 seek=20 conv=notrunc status=none
if "$here/scripts/restore.sh" "$arc" "$w/ut" 2>/dev/null; then fail "skadat arkiv accepterades"; fi
[[ -f "$w/ut/markor" ]] || fail "målet ändrades trots fel"

# 4. ogiltig KEEP
if KEEP=0 "$here/scripts/backup.sh" "$w/data" "$w/bk3" 2>/dev/null; then fail "KEEP=0 accepterades"; fi
echo "OK: backup-tester gick igenom"
