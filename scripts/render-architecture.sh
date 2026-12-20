#!/bin/bash
# Regenerate the architecture diagrams (docs/assets/architecture-{zh,en}.png)
# from the committed SVG sources. Requires librsvg (`brew install librsvg`).
set -euo pipefail
cd "$(dirname "$0")/.."

command -v rsvg-convert >/dev/null 2>&1 || {
  echo "rsvg-convert not found; install librsvg (brew install librsvg)" >&2
  exit 1
}

for lang in zh en; do
  rsvg-convert -w 2880 -h 1496 "docs/assets/architecture-$lang.svg" \
    -o "docs/assets/architecture-$lang.png"
  echo "wrote docs/assets/architecture-$lang.png"
done
