#!/usr/bin/env bash
# Stage 7 checkpoint: every client in LAB_CLIENTS exists, is running, and was
# checked after its build (VerifiedDate in the kit's build record). Sets
# clients-built.ok.

set -euo pipefail
# shellcheck source=lib/config.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/config.sh"

load_config 0
hv_load

failed=0
log "Stage 7 verification"
while IFS= read -r name; do
  if ! hv_vm_exists "$name"; then
    if lab_client_wanted "$name"; then
      printf '  [FAIL] %s not built\n' "$name"
      failed=1
    else
      printf '  [INFO] %s not selected\n' "$name"
    fi
    continue
  fi
  state="$(hv_vm_state "$name")"
  verified="$(lab_build_field "$name" 4 2>/dev/null || true)"
  if [[ "$state" != running ]]; then
    printf '  [FAIL] %s state=%s\n' "$name" "$state"
    failed=1
  elif [[ -z "$verified" || "$verified" == "-" ]]; then
    printf '  [FAIL] %s was not checked after its build\n' "$name"
    failed=1
  else
    printf '  [OK]   %s running, checked %s\n' "$name" "$verified"
  fi
done < <(lab_client_names)

if [[ "$failed" -ne 0 ]]; then
  die "Stage 7 checkpoint failed"
fi
marker_set "${MARKERS_DIR}/clients-built.ok"
log "Stage 7 checkpoint PASSED"
