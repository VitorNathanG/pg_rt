#!/usr/bin/env bash
# Run the verification suite.
set -euo pipefail
cd "$(dirname "$0")"

rc=0
out=$(docker exec -i pg_rt psql -U rt -d rt -v ON_ERROR_STOP=1 \
  < test/tests.sql 2>&1) || rc=$?
echo "$out"
passed=$(grep -c '^pass' <<<"$out" || true)
failed=$(grep -c '^FAIL' <<<"$out" || true)
echo "-----------------------------------------------"
printf 'passed: %s   failed: %s\n' "$passed" "$failed"
if [ "$rc" -ne 0 ]; then
  echo "test.sh: psql exited with status $rc" >&2
  exit 1
fi
if [ "$failed" -ne 0 ]; then
  exit 1
fi
if [ "$passed" -eq 0 ]; then
  echo "test.sh: no checks passed" >&2
  exit 1
fi
