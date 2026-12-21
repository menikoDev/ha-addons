#!/usr/bin/env bash
# Runs the export once at start, then every interval_minutes (0 = once only).
set -uo pipefail
INTERVAL="$(jq -r '.interval_minutes // 60' /data/options.json)"
while true; do
  /export.sh || echo "export failed, see the lines above"
  [ "$INTERVAL" -gt 0 ] || exit 0
  sleep "$((INTERVAL * 60))"
done
