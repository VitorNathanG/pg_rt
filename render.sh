#!/usr/bin/env bash
# Render the current scene to PNG, or GIF when the output path ends in .gif.
#   ./render.sh [width] [height] [samples-per-axis] [max-depth] [exposure] [out]
set -euo pipefail
cd "$(dirname "$0")"

W=${1:-480} H=${2:-320} AA=${3:-2} D=${4:-5} EXP=${5:-1.35} OUT=${6:-out.png}

case "$OUT" in
  *.gif) ENCODE="gif_of('img')" ;;
  *)     ENCODE="png_encode($W, $H, png_scanlines('img'))" ;;
esac

echo "rendering ${W}x${H}, ${AA}x${AA} samples/pixel, max depth ${D} -> $OUT ..."

# Run render and encode on one connection because img is session-local.
# REPEATABLE READ gives every statement inside render() one scene snapshot;
# ON_ERROR_STOP and the status check prevent an empty payload on SQL error.
out=$(docker exec pg_rt psql -U rt -d rt -tAq \
  -v ON_ERROR_STOP=1 \
  -c "BEGIN ISOLATION LEVEL REPEATABLE READ" \
  -c "\timing on" \
  -c "SELECT render($W, $H, $AA, $D, $EXP);" \
  -c "SELECT encode($ENCODE, 'hex');" \
  -c "COMMIT" 2>&1) || {
  printf '%s\n' "$out" >&2
  exit 1
}

grep -E '^Time:' <<<"$out" || true
hex=$(grep -E '^[0-9a-f]+$' <<<"$out" | tr -d '\n' || true)
if [ -z "$hex" ] || [ $(( ${#hex} % 2 )) -ne 0 ]; then
  printf 'render.sh: psql returned no valid hex image payload\n' >&2
  exit 1
fi

tmp=$(mktemp "${OUT}.XXXXXX")
trap 'rm -f "$tmp"' EXIT
printf '%s' "$hex" | xxd -r -p > "$tmp"
mv "$tmp" "$OUT"
trap - EXIT

echo "wrote $OUT ($(wc -c < "$OUT" | tr -d ' ') bytes)"
