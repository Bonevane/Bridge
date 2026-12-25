#!/bin/sh
# How many phones use the relay. Only reads: runs this folder's gate.py on the relay's saved numbers, no restart.
cd "$(dirname "$0")" || exit 1
code=$(base64 < gate.py | tr -d '\n')
fly ssh console -a bridge-relay-sin -C "python3 -c 'import base64,sys;sys.argv=[0,\"stats\"];exec(base64.b64decode(\"$code\"))'" 2>&1 | grep -v "^Connecting"
