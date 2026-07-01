#!/usr/bin/env bash
# Quick functional check: place N orders, wait, and verify they become FULFILLED.
# Works against either version — pass the context root.
#   ./smoke_test.sh petstore-polling   [N]
#   ./smoke_test.sh petstore-event     [N]
set -euo pipefail

CTX="${1:-petstore-polling}"
N="${2:-20}"
BASE="http://localhost:8080/${CTX}/rest/orders"

echo "==> Placing $N orders at $BASE"
for i in $(seq 1 "$N"); do
   curl -s -X POST "${BASE}?itemId=1000&quantity=1" > /dev/null
done

echo "==> Waiting 5s for fulfilment..."
sleep 5

echo "==> Stats:"
curl -s "${BASE}/stats"; echo
echo "(expect fulfilled to climb toward $N; pending toward 0)"
