#!/bin/bash
# Local release path: build on the dev Mac (same toolchain as local tests),
# package BoltKVM.app, create/push the tag and publish the GitHub Release.
#
#   scripts/release.sh 0.31.0
#   scripts/release.sh 0.31.0 --dry-run      # build + package, no tag/push/release
#   scripts/release.sh 0.31.0 --skip-tests   # package only (not for real releases)
#
# The version in Packaging/Info.plist must already be bumped and committed, and
# main must be clean and in sync with origin/main. The release workflow remains
# available for tag pushes on the self-hosted runner, but this script does not
# depend on GitHub-hosted macOS runner capacity.
set -euo pipefail
cd "$(dirname "$0")/.."

# Match scripts/test.sh and the self-hosted runner: use Xcode when present so
# the release build, tests and packaged app share one toolchain.
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

usage() {
  sed -n '2,14p' "$0"
  exit "${1:-0}"
}

DRY_RUN=0
SKIP_TESTS=0
VERSION=""
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --skip-tests) SKIP_TESTS=1 ;;
    -h|--help) usage 0 ;;
    -*) echo "release: unknown argument '$arg'" >&2; usage 2 ;;
    *)
      if [ -n "$VERSION" ]; then echo "release: only one version argument is accepted" >&2; usage 2; fi
      VERSION="${arg#v}"
      ;;
  esac
done
[ -n "$VERSION" ] || usage 2

if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "release: version must be X.Y.Z (got '$VERSION')" >&2
  exit 2
fi
TAG="v$VERSION"

if [ -n "$(git status --porcelain)" ]; then
  echo "release: working tree is dirty; commit or stash first" >&2
  exit 1
fi
BRANCH="$(git branch --show-current)"
if [ "$BRANCH" != "main" ]; then
  echo "release: must run on main (currently '$BRANCH')" >&2
  exit 1
fi
git fetch origin main --tags >/dev/null
if [ "$(git rev-parse HEAD)" != "$(git rev-parse origin/main)" ]; then
  echo "release: main is not in sync with origin/main; push first" >&2
  exit 1
fi

CURRENT_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Packaging/Info.plist)"
if [ "$CURRENT_VERSION" != "$VERSION" ]; then
  echo "release: Packaging/Info.plist is $CURRENT_VERSION, expected $VERSION; bump and commit first" >&2
  exit 1
fi
if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
  if [ "$DRY_RUN" = 1 ]; then
    echo "release: tag $TAG already exists (allowed for --dry-run)"
  else
    echo "release: tag $TAG already exists" >&2
    exit 1
  fi
fi
if ! command -v gh >/dev/null 2>&1; then
  echo "release: gh CLI is required for publishing" >&2
  exit 1
fi

if [ "$SKIP_TESTS" = 0 ]; then
  echo "==> build + deterministic tests + self-tests"
  swift build -c release
  ./scripts/test-ci.sh
  .build/release/boltkvm selftest
  .build/release/boltkvm cryptotest
else
  echo "==> skipping tests (--skip-tests)"
fi

echo "==> package BoltKVM $VERSION"
export BOLTKVM_VERSION="$VERSION"
export BOLTKVM_BUILD="$(git rev-list --count HEAD)"
export BOLTKVM_CODESIGN_IDENTITY="${BOLTKVM_CODESIGN_IDENTITY:--}"
bash Packaging/build-app.sh
rm -rf out
mkdir -p out
ditto -c -k --sequesterRsrc --keepParent dist/BoltKVM.app "out/BoltKVM-$VERSION.zip"
( cd out && shasum -a 256 "BoltKVM-$VERSION.zip" > "BoltKVM-$VERSION.zip.sha256" )
ls -la "out/BoltKVM-$VERSION.zip" "out/BoltKVM-$VERSION.zip.sha256"
cat "out/BoltKVM-$VERSION.zip.sha256"

if [ "$DRY_RUN" = 1 ]; then
  echo "==> dry run: skipping tag, push and GitHub Release"
  exit 0
fi

echo "==> tag and push $TAG"
git tag "$TAG"
git push origin main
git push origin "$TAG"

echo "==> publish GitHub Release $TAG"
gh release create "$TAG" \
  "out/BoltKVM-$VERSION.zip" "out/BoltKVM-$VERSION.zip.sha256" \
  --title "BoltKVM $VERSION" \
  --generate-notes
echo "release: $TAG published"
