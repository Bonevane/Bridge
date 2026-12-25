#!/bin/sh
# How many times Bridge was installed, per app, version and day.
curl -fsS --retry 3 https://bridge-reports.fly.dev/ > /dev/null || exit 1     # wakes it up
fly ssh console -a bridge-reports -C "python3 /reports.py installs" | grep -v "^Connecting"
