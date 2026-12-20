#!/bin/bash
# Lightweight documentation consistency check:
#   1) every relative Markdown link/image resolves;
#   2) every report file is listed in docs/reports/README.md;
#   3) every ADR file is listed in docs/adr/README.md;
#   4) every architecture PNG has an SVG source.
set -euo pipefail
cd "$(dirname "$0")/.."
python3 - <<'PY'
import os, re, sys

files = ['README.md', 'README_EN.md']
for d, _, fs in os.walk('docs'):
    if '_scratch' in d.split(os.sep):
        continue
    files += [os.path.join(d, f) for f in fs if f.endswith('.md')]

missing = []
total = 0
for p in files:
    s = open(p, encoding='utf-8').read()
    for m in re.finditer(r'!?\[[^\]]*\]\(([^)]+)\)', s):
        url = m.group(1).strip().split('#')[0].split(' ')[0]
        if not url or url.startswith(('http:', 'https:', 'mailto:', '#')):
            continue
        total += 1
        target = url if url.startswith('/') else os.path.join(os.path.dirname(p), url)
        if not os.path.exists(os.path.normpath(target)):
            missing.append(f'{p} -> {url}')

report_index = open('docs/reports/README.md', encoding='utf-8').read()
linked = set(re.findall(r'\]\(([^)]+\.md)\)', report_index))
reports = {f for f in os.listdir('docs/reports') if f.endswith('.md') and f != 'README.md'}
unindexed = sorted(reports - linked)

adr_index = open('docs/adr/README.md', encoding='utf-8').read()
adr_linked = set(re.findall(r'\]\(([^)]+\.md)\)', adr_index))
adrs = {f for f in os.listdir('docs/adr') if f.endswith('.md') and f != 'README.md'}
adr_unindexed = sorted(adrs - adr_linked)

for lang in ('zh', 'en'):
    if os.path.exists(f'docs/assets/architecture-{lang}.png') and not os.path.exists(f'docs/assets/architecture-{lang}.svg'):
        missing.append(f'docs/assets/architecture-{lang}.png -> missing SVG source')

bad = False
if missing:
    bad = True
    print('BROKEN LINKS:')
    for m in missing: print('  ' + m)
if unindexed:
    bad = True
    print('REPORTS MISSING FROM docs/reports/README.md:', *unindexed)
if adr_unindexed:
    bad = True
    print('ADRs MISSING FROM docs/adr/README.md:', *adr_unindexed)
if bad:
    sys.exit(1)
print(f'docs check OK: {total} relative links, {len(reports)} reports, {len(adrs)} ADRs')
PY
