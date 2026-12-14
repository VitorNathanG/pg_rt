#!/usr/bin/env bash
# Render every frame that has no PNG yet, several at a time.
#   ./render_frames.sh [sessions]
#
# The queue lives in the database -- `frame WHERE png IS NULL` -- and
# render_next_frame() claims one row from it with FOR UPDATE SKIP LOCKED.  So
# this script holds no work list and does no scheduling: each session asks for
# whatever is left and the database decides who gets what.  Sessions can be
# added or killed mid-run, and a session that dies loses only the frame it was
# holding, which goes straight back in the queue.
#
# The driver has to live out here.  Nothing in core PostgreSQL starts a
# background job, and dblink and pg_background are extensions.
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

# Every psql runs under REPEATABLE READ so render_next_frame() sees one scene
# snapshot for the whole frame, and ON_ERROR_STOP makes SQL failures exit
# nonzero instead of printing an error as a frame id.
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

# One psql per frame rather than one per session, which costs a connection per
# frame and buys the property that every frame commits on its own.  A session
# looping inside a single transaction would hold every row lock and every PNG
# until the last frame finished, which is the opposite of a resumable queue.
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
