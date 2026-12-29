#!/usr/bin/env bash
# Stage 5 checkpoint: the servers are complete. Every server exists, was
# checked after its build, and has its labkit-clean snapshot (unless
# LAB_SNAPSHOTS=off). Sets servers-complete.ok, which the client track needs.

set -euo pipefail
# shellcheck source=lib/config.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/config.sh"

load_config 0
hv_load

log "Stage 5 verification"
if ! problems="$(lab_servers_complete)"; then
  while IFS= read -r line; do printf '  [FAIL] %s\n' "$line"; done <<<"$problems"
  die "Stage 5 checkpoint failed: the servers are not complete"
fi
while IFS= read -r name; do
  printf '  [OK]   %s complete\n' "$name"
done < <(lab_server_names)
marker_set "${MARKERS_DIR}/servers-complete.ok"
log "Stage 5 checkpoint PASSED: the servers are complete"
