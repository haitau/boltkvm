#!/bin/bash
# Bidirectional clipboard soak between this Mac and an SSH-reachable peer.
#
# Preconditions: a BoltKVM session is active between the two machines (GUI or
# CLI client), clipboard sync is enabled on both ends, and `ssh <peer> pbcopy`
# / `pbpaste` reaches the peer's GUI pasteboard. Test values are unique markers;
# the script never prints clipboard contents (only lengths and SHA-256).
#
#   scripts/clipboard-soak.sh --peer mini --interval 60 --minutes 480
#   scripts/clipboard-soak.sh --peer mini --iterations 1 --interval 1   # smoke
#   scripts/clipboard-soak.sh --peer mini --images --iterations 1        # smoke + PNG
#
# Each iteration runs a regression sequence for the stale-hash clipboard bug:
#   peer copy A -> local; local copy B -> peer; peer copy A again -> local;
#   local copy B again -> peer; local copy C -> peer; peer copy D -> local;
#   local copy C again -> peer; peer copy D again -> local.
# Plus 300 KiB text both ways (promise lazy-fetch path), including copying the
# same large value twice before the first paste (duplicate-offer re-bind).
# With --images, also sync a 420x420 random PNG (~530 KiB, promise path) in
# both directions and compare the recovered PNG's SHA-256 byte-for-byte.
#
# Output: <tmp>/boltkvm-clipboard-soak/run-<id>.tsv (one row per step) and a
# one-line summary on stdout at exit. Exit status is 1 if any step failed.
set -u

usage() {
  sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

PEER=""
INTERVAL=60
MINUTES=480
ITERATIONS=0
INCLUDE_IMAGES=0
SMALL_TIMEOUT=10
BIG_TIMEOUT=25
SMOKE_BYTES=300000
while [ $# -gt 0 ]; do
  case "$1" in
    --peer) PEER="${2:?--peer needs a host}"; shift 2 ;;
    --interval) INTERVAL="${2:?}"; shift 2 ;;
    --minutes) MINUTES="${2:?}"; shift 2 ;;
    --iterations) ITERATIONS="${2:?}"; shift 2 ;;
    --images) INCLUDE_IMAGES=1; shift ;;
    --small-timeout) SMALL_TIMEOUT="${2:?}"; shift 2 ;;
    --big-timeout) BIG_TIMEOUT="${2:?}"; shift 2 ;;
    --log-dir) LOG_DIR="${2:?}"; shift 2 ;;
    -h|--help) usage 0 ;;
    *) echo "unknown argument: $1" >&2; usage 2 ;;
  esac
done
[ -n "$PEER" ] || { echo "missing --peer <host>" >&2; usage 2; }
if [ "$ITERATIONS" -eq 0 ] && [ "$MINUTES" -le 0 ]; then
  echo "--minutes must be > 0 (or pass --iterations N)" >&2
  exit 2
fi
command -v pbcopy >/dev/null && command -v pbpaste >/dev/null || {
  echo "pbcopy/pbpaste not found on this Mac" >&2; exit 2
}
if [ "$INCLUDE_IMAGES" -eq 1 ]; then
  command -v python3 >/dev/null && command -v osascript >/dev/null || {
    echo "--images needs python3 and osascript" >&2; exit 2
  }
fi

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=5)
ssh_peer() { ssh "${SSH_OPTS[@]}" "$PEER" "$@"; }
ssh_peer 'command -v pbcopy >/dev/null && command -v pbpaste >/dev/null' || {
  echo "peer $PEER is not reachable or has no pbcopy/pbpaste over SSH" >&2; exit 2
}

LOG_DIR="${LOG_DIR:-${TMPDIR:-/tmp}/boltkvm-clipboard-soak}"
mkdir -p "$LOG_DIR"
RUN_ID="$(date +%Y%m%d-%H%M%S)-$$"
RESULTS="$LOG_DIR/run-$RUN_ID.tsv"
printf 'timestamp_utc\titeration\tcase\tstatus\telapsed_s\tgot_len\tgot_sha256\texpected_len\texpected_sha256\n' > "$RESULTS"
{
  echo "run_id=$RUN_ID"
  echo "peer=$PEER"
  echo "interval_s=$INTERVAL"
  echo "minutes=$MINUTES"
  echo "iterations=$ITERATIONS"
  echo "started_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "local_build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' /Applications/BoltKVM.app/Contents/Info.plist 2>/dev/null || echo unknown)"
  echo "peer_build=$(ssh_peer '/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" /Applications/BoltKVM.app/Contents/Info.plist 2>/dev/null || echo unknown' 2>/dev/null || echo unknown)"
} > "$LOG_DIR/run-$RUN_ID.meta"

PASS=0
FAIL=0
FIRST_FAILURE=""

row() { printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$@" >> "$RESULTS"; }
now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }
sha_of() { printf %s "$1" | shasum -a 256 | awk '{print $1}'; }

read_clipboard() { # side
  if [ "$1" = local ]; then
    pbpaste 2>/dev/null
  else
    ssh_peer 'pbpaste 2>/dev/null'
  fi
}

write_clipboard() { # side value
  if [ "$1" = local ]; then
    printf %s "$2" | pbcopy 2>/dev/null
  else
    printf %s "$2" | ssh_peer 'pbcopy' 2>/dev/null
  fi
}

# Poll until the destination pasteboard's exact text equals expected.
wait_exact() { # side expected timeout
  local side="$1" expected="$2" timeout="$3"
  local deadline=$(( $(date +%s) + timeout )) got
  while :; do
    got="$(read_clipboard "$side" | head -c $(( ${#expected} + 64 )))"
    [ "$got" = "$expected" ] && return 0
    [ "$(date +%s)" -ge "$deadline" ] && return 1
    sleep 0.2
  done
}

# Poll until the destination pasteboard's SHA-256 equals expectedHash.
wait_hash() { # side expectedHash timeout
  local side="$1" expected_hash="$2" timeout="$3"
  local deadline=$(( $(date +%s) + timeout )) got_hash
  while :; do
    got_hash="$(read_clipboard "$side" | shasum -a 256 | awk '{print $1}')"
    [ "$got_hash" = "$expected_hash" ] && return 0
    [ "$(date +%s)" -ge "$deadline" ] && return 1
    sleep 0.2
  done
}

step_exact() { # iteration label src dst value
  local iter="$1" label="$2" src="$3" dst="$4" value="$5"
  local t0 got_len got_sha err=0
  t0=$(date +%s)
  write_clipboard "$src" "$value" || err=1
  if [ "$err" -eq 0 ] && wait_exact "$dst" "$value" "$SMALL_TIMEOUT"; then err=0; else err=1; fi
  got_len="$(read_clipboard "$dst" | wc -c | tr -d ' ')"
  got_sha="$(read_clipboard "$dst" | shasum -a 256 | awk '{print $1}')"
  if [ "$err" -eq 0 ]; then
    row "$(now_utc)" "$iter" "$label" ok "$(( $(date +%s) - t0 ))" "$got_len" "$got_sha" "${#value}" "$(sha_of "$value")"
    PASS=$((PASS + 1))
    printf 'iter=%s %-46s ok   (%ss)\n' "$iter" "$label" "$(( $(date +%s) - t0 ))"
  else
    row "$(now_utc)" "$iter" "$label" FAIL "$(( $(date +%s) - t0 ))" "$got_len" "$got_sha" "${#value}" "$(sha_of "$value")"
    FAIL=$((FAIL + 1))
    [ -n "$FIRST_FAILURE" ] || FIRST_FAILURE="iter=$iter $label"
    printf 'iter=%s %-46s FAIL (got_len=%s expected_len=%s)\n' "$iter" "$label" "$got_len" "${#value}"
  fi
}

step_big() { # iteration label src dst value
  local iter="$1" label="$2" src="$3" dst="$4" value="$5"
  local t0 got_len got_sha expected_sha err=0
  expected_sha="$(sha_of "$value")"
  t0=$(date +%s)
  write_clipboard "$src" "$value" || err=1
  if [ "$err" -eq 0 ] && wait_hash "$dst" "$expected_sha" "$BIG_TIMEOUT"; then err=0; else err=1; fi
  got_len="$(read_clipboard "$dst" | wc -c | tr -d ' ')"
  got_sha="$(read_clipboard "$dst" | shasum -a 256 | awk '{print $1}')"
  if [ "$err" -eq 0 ]; then
    row "$(now_utc)" "$iter" "$label" ok "$(( $(date +%s) - t0 ))" "$got_len" "$got_sha" "${#value}" "$expected_sha"
    PASS=$((PASS + 1))
    printf 'iter=%s %-46s ok   (%ss)\n' "$iter" "$label" "$(( $(date +%s) - t0 ))"
  else
    row "$(now_utc)" "$iter" "$label" FAIL "$(( $(date +%s) - t0 ))" "$got_len" "$got_sha" "${#value}" "$expected_sha"
    FAIL=$((FAIL + 1))
    [ -n "$FIRST_FAILURE" ] || FIRST_FAILURE="iter=$iter $label"
    printf 'iter=%s %-46s FAIL (got_len=%s expected_len=%s)\n' "$iter" "$label" "$got_len" "${#value}"
  fi
}

step_big_double_copy() { # iteration label src dst value
  local iter="$1" label="$2" src="$3" dst="$4" value="$5"
  local t0 got_len got_sha expected_sha err=0
  expected_sha="$(sha_of "$value")"
  t0=$(date +%s)
  write_clipboard "$src" "$value" || err=1
  sleep 1.2
  write_clipboard "$src" "$value" || err=1
  sleep 1.2
  if [ "$err" -eq 0 ] && wait_hash "$dst" "$expected_sha" "$BIG_TIMEOUT"; then err=0; else err=1; fi
  got_len="$(read_clipboard "$dst" | wc -c | tr -d ' ')"
  got_sha="$(read_clipboard "$dst" | shasum -a 256 | awk '{print $1}')"
  if [ "$err" -eq 0 ]; then
    row "$(now_utc)" "$iter" "$label" ok "$(( $(date +%s) - t0 ))" "$got_len" "$got_sha" "${#value}" "$expected_sha"
    PASS=$((PASS + 1))
    printf 'iter=%s %-52s ok   (%ss)\n' "$iter" "$label" "$(( $(date +%s) - t0 ))"
  else
    row "$(now_utc)" "$iter" "$label" FAIL "$(( $(date +%s) - t0 ))" "$got_len" "$got_sha" "${#value}" "$expected_sha"
    FAIL=$((FAIL + 1))
    [ -n "$FIRST_FAILURE" ] || FIRST_FAILURE="iter=$iter $label"
    printf 'iter=%s %-52s FAIL (got_len=%s expected_len=%s)\n' "$iter" "$label" "$got_len" "${#value}"
  fi
}

padded_big() { # prefix, bytes
  printf '%s%s' "$1" "$(head -c "$2" /dev/zero | tr '\0' 'x')"
}

gen_png() { # path
  python3 - "$1" <<'PY'
import os, struct, sys, zlib
w = h = 420
raw = bytearray()
for _ in range(h):
    raw.append(0)
    raw.extend(os.urandom(w * 3))
def chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
png = (b"\x89PNG\r\n\x1a\n"
       + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
       + chunk(b"IDAT", zlib.compress(bytes(raw), 6))
       + chunk(b"IEND", b""))
open(sys.argv[1], "wb").write(png)
PY
}

set_image_clipboard() { # side path
  local side="$1" path="$2"
  local script="set the clipboard to (read (POSIX file \"$path\") as «class PNGf»)"
  if [ "$side" = local ]; then
    printf '%s\n' "$script" | osascript >/dev/null 2>&1
  else
    printf '%s\n' "$script" | ssh_peer 'osascript' >/dev/null 2>&1
  fi
}

read_image_hash() { # side read_path
  local side="$1" path="$2" script
  script="set d to the clipboard as «class PNGf»
set outFile to POSIX file \"$path\"
set f to open for access outFile with write permission
set eof f to 0
write d to f
close access f"
  if [ "$side" = local ]; then
    rm -f "$path"
    printf '%s\n' "$script" | osascript >/dev/null 2>&1 || return 1
    shasum -a 256 "$path" 2>/dev/null | awk '{print $1}'
  else
    ssh_peer "rm -f '$path'; osascript >/dev/null 2>&1; [ -f '$path' ] && shasum -a 256 '$path' | awk '{print \$1}'" <<< "$script" 2>/dev/null
  fi
}

wait_image_hash() { # side expectedHash timeout
  local side="$1" expected_hash="$2" timeout="$3"
  local deadline=$(( $(date +%s) + timeout )) got_hash
  while :; do
    if [ "$side" = local ]; then
      got_hash="$(read_image_hash local /tmp/boltkvm-soak-clip-read-local.png)"
    else
      got_hash="$(read_image_hash peer /tmp/boltkvm-soak-clip-read-peer.png)"
    fi
    [ "$got_hash" = "$expected_hash" ] && return 0
    [ "$(date +%s)" -ge "$deadline" ] && return 1
    sleep 0.3
  done
}

step_image() { # iteration label src pathOnSrc [localPathWithExpectedBytes]
  local iter="$1" label="$2" src="$3" src_path="$4" expected_path="${5:-$4}" dst expected_sha expected_len err=0 t0 got_sha
  if [ "$src" = local ]; then dst=peer; else dst=local; fi
  expected_sha="$(shasum -a 256 "$expected_path" | awk '{print $1}')"
  expected_len="$(wc -c < "$expected_path" | tr -d ' ')"
  t0=$(date +%s)
  set_image_clipboard "$src" "$src_path" || err=1
  if [ "$err" -eq 0 ] && wait_image_hash "$dst" "$expected_sha" "$BIG_TIMEOUT"; then err=0; else err=1; fi
  if [ "$err" -eq 0 ]; then
    row "$(now_utc)" "$iter" "$label" ok "$(( $(date +%s) - t0 ))" "$expected_len" "$expected_sha" "$expected_len" "$expected_sha"
    PASS=$((PASS + 1))
    printf 'iter=%s %-52s ok   (%ss)\n' "$iter" "$label" "$(( $(date +%s) - t0 ))"
  else
    got_sha=""
    if [ "$dst" = local ]; then got_sha="$(shasum -a 256 /tmp/boltkvm-soak-clip-read-local.png 2>/dev/null | awk '{print $1}')"; else got_sha="$(ssh_peer 'shasum -a 256 /tmp/boltkvm-soak-clip-read-peer.png 2>/dev/null | awk "{print \$1}"')"; fi
    row "$(now_utc)" "$iter" "$label" FAIL "$(( $(date +%s) - t0 ))" 0 "$got_sha" "$expected_len" "$expected_sha"
    FAIL=$((FAIL + 1))
    [ -n "$FIRST_FAILURE" ] || FIRST_FAILURE="iter=$iter $label"
    printf 'iter=%s %-52s FAIL (expected_len=%s)\n' "$iter" "$label" "$expected_len"
  fi
}

run_image_tests() {
  local n="$1" local_png peer_png peer_png_remote
  local_png="/tmp/boltkvm-soak-$RUN_ID-$n-local.png"
  peer_png="/tmp/boltkvm-soak-$RUN_ID-$n-peer-src.png"
  peer_png_remote="/tmp/boltkvm-soak-$RUN_ID-$n-peer.png"
  gen_png "$local_png" || return
  gen_png "$peer_png" || return
  ssh_peer "cat > '$peer_png_remote'" < "$peer_png" || return
  step_image "$n" "local image promise -> peer" local "$local_png"
  step_image "$n" "peer image promise -> local" peer "$peer_png_remote" "$peer_png"
  rm -f "$local_png" "$peer_png"
  ssh_peer "rm -f '$peer_png_remote'" >/dev/null 2>&1 || true
}

run_iteration() {
  local n="$1" a b c d big
  a="BOLTKVM-SOAK-$RUN_ID-$n-A-$(uuidgen)"
  b="BOLTKVM-SOAK-$RUN_ID-$n-B-$(uuidgen)"
  c="BOLTKVM-SOAK-$RUN_ID-$n-C-$(uuidgen)"
  d="BOLTKVM-SOAK-$RUN_ID-$n-D-$(uuidgen)"
  # The regression sequence: repeat the same value after the other side has
  # replaced the pasteboard, in both directions.
  step_exact "$n" "peer copy A -> local"       peer  local "$a"
  step_exact "$n" "local copy B -> peer"       local peer  "$b"
  step_exact "$n" "peer re-copy A -> local"    peer  local "$a"
  step_exact "$n" "local re-copy B -> peer"    local peer  "$b"
  step_exact "$n" "local copy C -> peer"       local peer  "$c"
  step_exact "$n" "peer copy D -> local"       peer  local "$d"
  step_exact "$n" "local re-copy C -> peer"    local peer  "$c"
  step_exact "$n" "peer re-copy D -> local"    peer  local "$d"
  # Large text exercises the promise lazy-fetch path in both directions.
  big="$(padded_big "BOLTKVM-SOAK-$RUN_ID-$n-BIG-" "$SMOKE_BYTES")"
  step_big "$n" "local copy big promise -> peer" local peer "$big"
  big="$(padded_big "BOLTKVM-SOAK-$RUN_ID-$n-BIG2-" "$SMOKE_BYTES")"
  step_big "$n" "peer copy big promise -> local" peer local "$big"
  # Copy the same large value twice before the first paste: the receiver sees
  # a duplicate offer but the sender has already replaced the old promise ID.
  big="$(padded_big "BOLTKVM-SOAK-$RUN_ID-$n-BIGDUP-" "$SMOKE_BYTES")"
  step_big_double_copy "$n" "local big twice before peer paste" local peer "$big"
  big="$(padded_big "BOLTKVM-SOAK-$RUN_ID-$n-BIGDUP2-" "$SMOKE_BYTES")"
  step_big_double_copy "$n" "peer big twice before local paste" peer local "$big"
  if [ "$INCLUDE_IMAGES" -eq 1 ]; then
    run_image_tests "$n"
  fi
}

END_AT=$(( $(date +%s) + MINUTES * 60 ))
n=0
while :; do
  n=$((n + 1))
  iter_start=$(date +%s)
  run_iteration "$n"
  [ "$ITERATIONS" -gt 0 ] && [ "$n" -ge "$ITERATIONS" ] && break
  [ "$ITERATIONS" -eq 0 ] && [ "$(date +%s)" -ge "$END_AT" ] && break
  sleep_for=$(( INTERVAL - ($(date +%s) - iter_start) ))
  [ "$sleep_for" -lt 1 ] && sleep_for=1
  sleep "$sleep_for"
done

TOTAL=$((PASS + FAIL))
{
  echo "finished_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "iterations=$n"
  echo "pass=$PASS"
  echo "fail=$FAIL"
  echo "total=$TOTAL"
  echo "first_failure=${FIRST_FAILURE:-none}"
  echo "results=$RESULTS"
} | tee "$LOG_DIR/run-$RUN_ID.summary"
[ "$FAIL" -eq 0 ]
