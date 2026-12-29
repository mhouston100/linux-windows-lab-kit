#!/usr/bin/env bash
# Stage 6 checkpoint: when a client is to be built, the converted WindowsParent
# is there and opens. Sets client-disk.ok.

set -euo pipefail
# shellcheck source=lib/config.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/config.sh"

load_config 0
hv_load

log "Stage 6 verification"
lab_rebuild_names >/dev/null
lab_wanted_clients >/dev/null
mapfile -t targets < <(lab_client_targets)
if [[ "${#targets[@]}" -eq 0 ]]; then
  printf '  [INFO] no clients to build\n'
else
  disk="${CONVERT_DIR}/WindowsParent.$(hv_disk_format)"
  if [[ -f "$disk" ]] && hv_verify_disk "$disk" >/dev/null 2>&1; then
    printf '  [OK]   %s\n' "$(basename "$disk")"
  else
    printf '  [FAIL] %s missing or does not open\n' "$disk"
    die "Stage 6 checkpoint failed"
  fi
fi
marker_set "${MARKERS_DIR}/client-disk.ok"
log "Stage 6 checkpoint PASSED"
