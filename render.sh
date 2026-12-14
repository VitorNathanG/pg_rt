#!/usr/bin/env bash
# Render the scene and write a PNG, or a GIF if the output is named one.
#   ./render.sh [width] [height] [samples-per-axis] [max-depth] [exposure] [out]
set -euo pipefail
cd "$(dirname "$0")"

W=${1:-480} H=${2:-320} AA=${3:-2} D=${4:-5} EXP=${5:-1.35} OUT=${6:-out.png}

# The extension picks the encoder rather than a flag, because it is the only
# thing about the output the caller has already had to decide.
case "$OUT" in
  *.gif) ENCODE="gif_of('img')" ;;
  *)     ENCODE="png_encode($W, $H, png_scanlines('img'))" ;;
esac

echo "rendering ${W}x${H}, ${AA}x${AA} samples/pixel, max depth ${D} -> $OUT ..."

# Both statements go to one psql, and that is a requirement rather than a
# tidiness: `img` lives in a schema named for the backend that filled it, so a
# second connection would look for it in its own empty workspace and find
# nothing.  Renders are isolated from each other by exactly the same mechanism.
#
# REPEATABLE READ gives every statement inside render() one snapshot of the
# scene.  ON_ERROR_STOP and the status check keep a SQL error from producing
# an empty payload that would truncate the output file.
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
# encode(..., 'hex') comes back as one hex line; decode only after the payload
# is confirmed to be complete hex.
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
