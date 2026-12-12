#!/bin/bash
#
# tests/run.sh — run every test suite and fail when any of them fails.
# No root required; nothing touches the real system.
# Run with: bash tests/run.sh

set -u

cd "$(dirname "$0")/.."

rc=0
for t in tests/test_*.sh; do
  echo ""
  echo "===== $t ====="
  bash "$t" || rc=1
done

echo ""
if [ "$rc" -eq 0 ]; then
  echo "ALL TEST SUITES PASSED"
else
  echo "SOME TEST SUITES FAILED"
fi
exit "$rc"
