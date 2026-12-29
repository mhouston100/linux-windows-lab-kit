#!/usr/bin/env bash
# Stage 8 checkpoint: every client that exists and was checked after its build
# has its labkit-clean snapshot (unless LAB_SNAPSHOTS=off). Sets
# clients-complete.ok.

set -euo pipefail
# shellcheck source=lib/config.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/config.sh"

load_config 0
hv_load

log "Stage 8 verification"
failed=0
while IFS= read -r name; do
  hv_vm_exists "$name" || continue
  verified="$(lab_build_field "$name" 4 2>/dev/null || true)"
  snap="$(lab_build_field "$name" 5 2>/dev/null || true)"
  if [[ -z "$verified" || "$verified" == "-" ]]; then
    printf '  [INFO] %s was not checked by the kit; no snapshot expected\n' "$name"
  elif ! lab_snapshots_on; then
    printf '  [INFO] %s: snapshots are off\n' "$name"
  elif [[ -n "$snap" && "$snap" != "-" ]] || hv_snapshot_has "$name" labkit-clean; then
    printf '  [OK]   %s has its labkit-clean snapshot\n' "$name"
  else
    printf '  [FAIL] %s has no labkit-clean snapshot\n' "$name"
    failed=1
  fi
done < <(lab_client_names)
[[ "$failed" -eq 0 ]] || die "Stage 8 checkpoint failed"
marker_set "${MARKERS_DIR}/clients-complete.ok"
log "Stage 8 checkpoint PASSED"
