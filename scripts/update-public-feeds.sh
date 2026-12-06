#!/bin/bash
# Public endpoints only: no access to task data or accounts.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PYTHON="${1:-/usr/bin/python3}"
"$PYTHON" "$ROOT/scripts/update-market.py"
market_result=$?
"$PYTHON" "$ROOT/scripts/update-general-news.py"
exit $((market_result || $?))
