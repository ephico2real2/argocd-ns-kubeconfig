#!/usr/bin/env bash
# Builds manual-runbook.html from manual-runbook.md: one self-contained page (no CDN, works offline on the BEN).
# The figure is the diagram-kit PNG docs/diagrams/runbook-architecture/architecture.light.png, embedded as a data URI.
# Render it first (manual-runbook.md, "Diagram sources"); CI does both on main.
# Needs pandoc and python3. Run from anywhere: tools/build-manual-runbook-html.sh
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
PNG=docs/diagrams/runbook-architecture/architecture.light.png
[[ -s "$PNG" ]] || { echo "missing $PNG: render it with diagram-render first" >&2; exit 1; }
pandoc manual-runbook.md -f gfm -t html5 --standalone \
  --metadata title="External Argo CD → OpenShift (namespace-scoped): manual runbook" \
  --variable pagetitle="External Argo CD → OpenShift: manual runbook" \
  -H tools/manual-runbook-head.html -o manual-runbook.html
python3 - "$PNG" <<'PY'
import base64, re, sys
png = sys.argv[1]
p = "manual-runbook.html"
s = open(p).read()
s = re.sub(r'<header id="title-block-header">.*?</header>\s*', "", s, flags=re.S)   # the Markdown has its own H1
uri = "data:image/png;base64," + base64.b64encode(open(png, "rb").read()).decode()
s, n = re.subn(r'src="' + re.escape(png) + '"', 'class="figure" src="' + uri + '"', s)
if n != 1:
    raise SystemExit(f"expected one <img> of {png} in manual-runbook.md, found {n}")
open(p, "w").write(s)
print("wrote manual-runbook.html")
PY
