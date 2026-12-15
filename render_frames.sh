#!/usr/bin/env bash
# Render pending frames with several worker sessions.
#   ./render_frames.sh [sessions]
#
# The queue is frame WHERE png IS NULL; render_next_frame() claims rows with
# FOR UPDATE SKIP LOCKED, so workers need no shared work list and a killed
# worker returns its uncommitted frame to the queue.  The driver lives outside
# PostgreSQL because core has no background job scheduler.
set -euo pipefail
cd "$(dirname "$0")"

N=${1:-4}
case "$N" in
  ''|*[!0-9]*) echo "render_frames.sh: sessions must be a positive integer: $N" >&2; exit 1 ;;
esac
if [ "$N" -lt 1 ]; then
  echo "render_frames.sh: sessions must be a positive integer: $N" >&2
  exit 1
fi

# One snapshot per frame and explicit failure on SQL errors.
q() {
  docker exec pg_rt psql -U rt -d rt -tAq -v ON_ERROR_STOP=1 \
    -c "BEGIN ISOLATION LEVEL REPEATABLE READ" "$@" -c "COMMIT"
}

pending=$(q -c "SELECT count(*) FROM frame WHERE png IS NULL") || {
  echo "render_frames.sh: could not read pending frame count" >&2
  exit 1
}
case "$pending" in
  ''|*[!0-9]*) echo "render_frames.sh: unexpected pending count: $pending" >&2; exit 1 ;;
esac
if [ "$pending" -eq 0 ]; then
  echo "nothing to render"
  exit 0
fi
echo "rendering $pending frame(s), $N session(s) at a time ..."

# One psql per frame so each frame commits independently; a long transaction
# would hold every claimed row lock until the worker exits.
worker() {
  local id
  while :; do
    if ! id=$(q -c "SELECT render_next_frame()"); then
      printf 'session %s failed to claim a frame\n' "$1" >&2
      return 1
    fi
    [ -n "$id" ] || return 0          # empty result: the queue is drained
    case "$id" in
      *[!0-9]*)
        printf 'session %s: unexpected render_next_frame output: %s\n' "$1" "$id" >&2
        return 1 ;;
    esac
    printf '  session %s  frame %s\n' "$1" "$id"
  done
}

t0=$SECONDS
rc=0
pids=()
for i in $(seq 1 "$N"); do
  worker "$i" &
  pids+=("$!")
done
for pid in "${pids[@]}"; do wait "$pid" || rc=1; done

left=$(q -c "SELECT count(*) FROM frame WHERE png IS NULL") || {
  echo "render_frames.sh: could not read remaining frame count" >&2
  exit 1
}
case "$left" in
  ''|*[!0-9]*) echo "render_frames.sh: unexpected remaining count: $left" >&2; exit 1 ;;
esac
printf 'rendered %s frame(s) in %ss (%s still pending)\n' \
  "$((pending - left))" "$((SECONDS - t0))" "$left"
exit $rc
