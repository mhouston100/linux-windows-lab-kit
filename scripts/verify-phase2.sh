#!/usr/bin/env bash
# Phase 2 checkpoint: converted disks exist and the hypervisor can open them.

set -euo pipefail
# shellcheck source=lib/config.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/config.sh"

load_config 0
hv_load

failed=0
check() {
  local desc="$1"; shift
  if "$@"; then printf '  [OK]   %s\n' "$desc"; else printf '  [FAIL] %s\n' "$desc"; failed=1; fi
}

log "Phase 2 verification (CONVERT_DIR=$CONVERT_DIR)"

check "convert marker" marker_ok "${MARKERS_DIR}/convert.done"
check "conversion map" test -f "${CONVERT_DIR}/conversion-map.tsv"

map="${CONVERT_DIR}/conversion-map.tsv"
count=0
while IFS=$'\t' read -r src mid out method; do
  [[ "$src" == "source" ]] && continue
  [[ "$out" == "-" || -z "$out" ]] && continue
  count=$((count + 1))
  if [[ -f "$out" ]] && hv_verify_disk "$out" >/dev/null 2>&1; then
    printf '  [OK]   %s (%s)\n' "$(basename "$out")" "$method"
  else
    printf '  [FAIL] %s\n' "$out"
    failed=1
  fi
done <"$map"

printf '  [INFO] converted in this run or listed: %s\n' "$count"

# Each server's converted disk, whether or not this run converted it (after
# tidy-work.sh the extracted disks are gone and the list above is empty).
fmt="$(hv_disk_format)"
while IFS= read -r name; do
  disk="${CONVERT_DIR}/${name}.${fmt}"
  if [[ -f "$disk" ]] && hv_verify_disk "$disk" >/dev/null 2>&1; then
    printf '  [OK]   server disk: %s\n' "$(basename "$disk")"
  else
    printf '  [FAIL] missing server disk: %s\n' "$disk"
    failed=1
  fi
done < <(lab_server_names)

if [[ "$failed" -ne 0 ]]; then
  die "Phase 2 checkpoint failed"
fi

marker_set "${MARKERS_DIR}/phase2.ok"
log "Phase 2 checkpoint PASSED"
log "Converted disks are under: $CONVERT_DIR"
