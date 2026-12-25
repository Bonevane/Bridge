#!/bin/sh
# Copies the reports people sent into inbox/ (not in git) and names the new ones.
cd "$(dirname "$0")" && mkdir -p inbox
curl -fsS --retry 3 https://bridge-reports.fly.dev/ > /dev/null || exit 1     # wakes it up
fly ssh console -a bridge-reports -C "python3 /reports.py dump" | python3 -c '
import json, os, sys
text = sys.stdin.read()
reports = json.loads(text[text.index("{"):])
new = [n for n in sorted(reports) if not os.path.exists(os.path.join("inbox", os.path.basename(n)))]
for n in new:
    open(os.path.join("inbox", os.path.basename(n)), "w").write(reports[n])
    print(n, " ", reports[n].splitlines()[0][:100])
print(len(new), "new,", len(reports), "on the server")
'
