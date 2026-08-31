#!/usr/bin/env bash
# Renders every assets/*.mmd to a matching assets/*.svg.
#
# The generated SVG is committed, because pub.dev does not render Mermaid
# fences in a README (dart-lang/pub-dev#5763) — the README links the image
# instead, and this script is how you regenerate it after editing a .mmd.
#
# Requires node (for npx), python3, and a local Chrome for mermaid-cli's
# headless render.
set -euo pipefail

cd "$(dirname "$0")/.."

command -v npx >/dev/null || { echo "npx not found (install node)" >&2; exit 1; }
command -v python3 >/dev/null || { echo "python3 not found" >&2; exit 1; }

chrome="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
[ -x "$chrome" ] || chrome="$(command -v google-chrome || command -v chromium || true)"
if [ -z "$chrome" ]; then
  echo "No Chrome found; mermaid-cli needs one to render." >&2
  exit 1
fi

# `mktemp -t NAME` is not portable: BSD treats NAME as a prefix, GNU wants a
# template with trailing X's. An explicit template works on both.
config="$(mktemp "${TMPDIR:-/tmp}/puppeteer.XXXXXX")"
trap 'rm -f "$config"' EXIT
printf '{"executablePath":"%s","args":["--no-sandbox"]}\n' "$chrome" >"$config"

for src in assets/*.mmd; do
  out="${src%.mmd}.svg"
  echo "rendering $src -> $out"
  # No -t flag: each .mmd sets theme "base" plus themeVariables in its own
  # %%{init}%% directive, and a CLI theme would fight it.
  npx -y @mermaid-js/mermaid-cli@latest \
    -i "$src" -o "$out" -b transparent -p "$config" >/dev/null

  # mermaid emits width="100%" with no height, which leaves the image without
  # an intrinsic size once GitHub and pub.dev embed it through <img>. Pin both
  # from the viewBox and let the host stylesheet scale it down. This fails loudly
  # if mermaid ever changes the root element, rather than silently shipping an
  # unpinned SVG.
  python3 - "$out" <<'PY'
import re
import sys

path = sys.argv[1]
svg = open(path).read()

box = re.search(r'viewBox="0 0 ([\d.]+) ([\d.]+)"', svg)
if not box:
    sys.exit(f'{path}: no viewBox on the root <svg>; cannot pin a size')
w, h = (round(float(v)) for v in box.groups())

pinned, count = re.subn(
    r'<svg([^>]*?)\swidth="100%"',
    rf'<svg\1 width="{w}" height="{h}"',
    svg,
    count=1,
)
if count != 1:
    sys.exit(f'{path}: expected width="100%" on the root <svg>, found none — '
             'mermaid output changed, update this script')

open(path, 'w').write(pinned)
print(f'  pinned {w}x{h}')
PY
done
