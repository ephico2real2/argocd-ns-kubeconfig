#!/usr/bin/env python3
"""Pull the bash blocks of each '### Step N' section out of manual-runbook.md.

Writes step1.sh, step2.sh, step3.sh, step4a.sh (CA from the API URL),
step4b.sh (CA from a file), step4-check.sh (curl check), step5.sh .. step7.sh,
so the test runs the runbook's own commands, not a copy of them.
"""
import pathlib
import re
import sys

md = pathlib.Path(sys.argv[1]).read_text()
out = pathlib.Path(sys.argv[2])
out.mkdir(parents=True, exist_ok=True)

steps = {}
for sec in re.split(r"^### ", md, flags=re.M)[1:]:
    m = re.match(r"Step (\d+):", sec)
    if not m:
        continue
    sec = re.split(r"^## ", sec, flags=re.M)[0]          # stop at the next H2
    steps[int(m.group(1))] = re.findall(r"```bash\n(.*?)```", sec, re.S)

expected = {0: 1, 1: 1, 2: 1, 3: 1, 4: 3, 5: 1, 6: 1, 7: 1}
for n, count in expected.items():
    got = len(steps.get(n, []))
    if got != count:
        sys.exit(f"manual-runbook.md step {n}: expected {count} bash block(s), found {got}")

header = "#!/usr/bin/env bash\n# extracted from manual-runbook.md\nset -euo pipefail\n"
files = {"step1.sh": steps[1][0], "step2.sh": steps[2][0], "step3.sh": steps[3][0],
         "step4a.sh": steps[4][0], "step4b.sh": steps[4][1], "step4-check.sh": steps[4][2],
         "step5.sh": steps[5][0], "step6.sh": steps[6][0], "step7.sh": steps[7][0]}
for name, body in files.items():
    (out / name).write_text(header + body)
    print(f"extracted {name}")
