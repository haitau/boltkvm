#!/bin/bash
# Regression tests. XCTest ships with Xcode, not with the Command Line Tools, so
# a machine that only has CLT (or has Xcode installed but not selected — common
# on a headless Mac) cannot run `swift test`. In that case fall back to the two
# dependency-free self-tests in the CLI, which cover the same wire/crypto paths.
set -euo pipefail
cd "$(dirname "$0")/.."

if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app ]; then
  # Pointing DEVELOPER_DIR at Xcode is enough; no sudo xcode-select switch needed.
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

have_xctest() { xcrun --find xctest >/dev/null 2>&1; }

if ! have_xctest && [ -n "${DEVELOPER_DIR:-}" ]; then
  # A broken Xcode poisons every tool invocation under DEVELOPER_DIR —
  # including the plain `swift build` in the fallback below (observed:
  # license not agreed makes xcrun/swift die with exit 69, and set -e then
  # killed this script before the self-tests ever ran). Drop the variable
  # and re-probe with the CLT toolchain before declaring XCTest unavailable.
  # (pipefail turns `xcrun | grep -q` itself non-zero on the license path,
  # so capture the probe output instead of grepping a live pipe.)
  probe="$(xcrun --find xctest 2>&1 || true)"
  case "$probe" in
    *license*) echo "==> Xcode license not agreed; unlock the full suite with: sudo xcodebuild -license" ;;
  esac
  unset DEVELOPER_DIR
fi

if have_xctest; then
  exec swift test "$@"
fi

echo "==> XCTest not available (Command Line Tools only); running CLI self-tests"
swift build -c release --product boltkvm
.build/release/boltkvm selftest
.build/release/boltkvm cryptotest
