#!/bin/bash
# Determinism gate (analyzerkit ADR-0034): same inputs must produce byte-identical
# output across repeated runs and across shuffled input file orders.
set -euo pipefail
cd "$(dirname "$0")/.."

BIN="${1:-$(swift build --show-bin-path)/fcheck}"
TARGET="${2:-Sources}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

run_check() {
  local out="$1"; shift
  # Exit 1 means findings were reported, which is still valid output to diff.
  local status=0
  "$BIN" check "$@" --format json --no-cache --relative-to . > "$out" 2> "$TMP/stderr" || status=$?
  if [ "$status" -ne 0 ] && [ "$status" -ne 1 ]; then
    echo "FAIL: fcheck exited $status:" >&2
    cat "$TMP/stderr" >&2
    exit "$status"
  fi
}

run_check "$TMP/run1.json" "$TARGET"
run_check "$TMP/run2.json" "$TARGET"
if ! cmp -s "$TMP/run1.json" "$TMP/run2.json"; then
  echo "FAIL: fcheck check output differs between two consecutive runs" >&2
  diff -u "$TMP/run1.json" "$TMP/run2.json" | head -40 >&2
  exit 1
fi

# Shuffled file order (deterministic seed via python3, no GNU shuf required).
FILES=()
while IFS= read -r f; do
  FILES+=("$f")
done < <(find "$TARGET" -name '*.swift' -type f | python3 -c '
import random, sys
lines = [l.rstrip("\n") for l in sys.stdin if l.strip()]
random.Random(42).shuffle(lines)
print("\n".join(lines))
')

if [ "${#FILES[@]}" -gt 1 ]; then
  run_check "$TMP/run3.json" "${FILES[@]}"
  if ! cmp -s "$TMP/run1.json" "$TMP/run3.json"; then
    echo "FAIL: fcheck check output differs when input file order is shuffled" >&2
    diff -u "$TMP/run1.json" "$TMP/run3.json" | head -40 >&2
    exit 1
  fi
fi

echo "determinism: fcheck check is byte-identical across repeated and shuffled runs (${#FILES[@]} files)"
