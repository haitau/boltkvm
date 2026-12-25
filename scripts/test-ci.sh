#!/bin/bash
# Run the deterministic XCTest suite that is safe on GitHub-hosted macos-26.
# The 11 real-loopback/real-socket tests are excluded here and run via
# ./scripts/test-loopback.sh on a local Mac or a self-hosted runner.
set -euo pipefail
cd "$(dirname "$0")/.."

source scripts/loopback-tests.sh
exec ./scripts/test.sh --skip "$BOLTKVM_LOOPBACK_TEST_REGEX" "$@"
