#!/usr/bin/env bash
# Builds manual-runbook.html from manual-runbook.md: one self-contained page (no CDN, works offline on the BEN).
# The Mermaid block in the Markdown (for GitLab/GitHub) becomes the static SVG in tools/manual-runbook-diagram.svg.
# Needs pandoc and python3. Run from anywhere: tools/build-manual-runbook-html.sh
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
pandoc manual-runbook.md -f gfm -t html5 --standalone \
  --metadata title="External Argo CD → OpenShift (namespace-scoped): manual runbook" \
  --variable pagetitle="External Argo CD → OpenShift: manual runbook" \
  -H tools/manual-runbook-head.html -o manual-runbook.html
python3 - <<'PY'
import re
p = "manual-runbook.html"
s = open(p).read()
s = re.sub(r'<header id="title-block-header">.*?</header>\s*', "", s, flags=re.S)   # the Markdown has its own H1
svg = open("tools/manual-runbook-diagram.svg").read()
s, n = re.subn(r'<pre class="mermaid">.*?</pre>', '<figure style="margin:1em 0">' + svg + "</figure>", s, flags=re.S)
if n != 1:
    raise SystemExit(f"expected one Mermaid block in manual-runbook.md, found {n}")
open(p, "w").write(s)
print("wrote manual-runbook.html")
PY
