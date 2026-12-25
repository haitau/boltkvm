#!/bin/bash
# Run the 11 real-loopback QUIC / real-socket helper tests on a local Mac or a
# self-hosted runner. GitHub-hosted macos-26 is intentionally not used for
# these: its Network.framework loopback path is unreliable under load.
set -euo pipefail
cd "$(dirname "$0")/.."

source scripts/loopback-tests.sh
export BOLTKVM_TEST_TIMEOUT_SCALE="${BOLTKVM_TEST_TIMEOUT_SCALE:-4}"
exec ./scripts/test.sh --filter "$BOLTKVM_LOOPBACK_TEST_REGEX" "$@"
