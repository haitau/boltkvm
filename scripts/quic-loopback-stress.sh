#!/bin/bash
# Repeat the 11 real-loopback QUIC / real-socket tests with stage tracing on.
# Stops at the first failed iteration and keeps every iteration's log.
#
#   scripts/quic-loopback-stress.sh --iterations 20
#   BOLTKVM_TEST_TIMEOUT_SCALE=4 scripts/quic-loopback-stress.sh --iterations 50
#
# Output: <tmp>/boltkvm-quic-stress-<timestamp>/iter-N.log + summary.txt
set -u
cd "$(dirname "$0")/.."

ITERATIONS=20
while [ $# -gt 0 ]; do
  case "$1" in
    --iterations) ITERATIONS="${2:?--iterations needs a number}"; shift 2 ;;
    -h|--help) sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
case "$ITERATIONS" in
  ''|*[!0-9]*|0) echo "--iterations must be a positive integer" >&2; exit 2 ;;
esac

OUTDIR="${BOLTKVM_QUIC_STRESS_DIR:-${TMPDIR:-/tmp}/boltkvm-quic-stress-$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$OUTDIR"
SUMMARY="$OUTDIR/summary.txt"
: > "$SUMMARY"

echo "iterations=$ITERATIONS outdir=$OUTDIR timeout_scale=${BOLTKVM_TEST_TIMEOUT_SCALE:-4}" | tee -a "$SUMMARY"
pass=0
for i in $(seq 1 "$ITERATIONS"); do
  log="$OUTDIR/iter-$i.log"
  started=$(date +%s)
  if BOLTKVM_QUIC_TRACE=1 ./scripts/test-loopback.sh > "$log" 2>&1; then
    result="$(grep -a -E 'Executed [0-9]+ tests, with [0-9]+ failure' "$log" | tail -1 | sed 's/^[[:space:]]*//')"
    echo "iter $i ok ($(( $(date +%s) - started ))s) $result" | tee -a "$SUMMARY"
    pass=$((pass + 1))
  else
    echo "iter $i FAIL ($(( $(date +%s) - started ))s) log=$log" | tee -a "$SUMMARY"
    grep -a -E 'error:|Test Case.*failed|quic-trace:' "$log" | tail -40 | cut -c1-260 | tee -a "$SUMMARY"
    echo "stopped after $pass passed, 1 failed; logs in $OUTDIR" | tee -a "$SUMMARY"
    exit 1
  fi
done
echo "all $pass iterations passed; logs in $OUTDIR" | tee -a "$SUMMARY"
