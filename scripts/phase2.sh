#!/usr/bin/env bash
# Stage 2: inventory Hyper-V disks, flatten differencing VHDX, convert the
# server disks. qemu-img cannot open Hyper-V differencing disks, so
# VhdxFlatten runs first. Converted files stay in DEST/tmp/convert. Once they
# pass, tidy-work.sh removes the extracted VHDX; a later run that has to
# convert a disk again extracts the kit again first. Exit 0 when
# verify-phase2.sh passes.

set -euo pipefail
# shellcheck source=lib/config.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/config.sh"
# shellcheck source=lib/cli.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/cli.sh"
# shellcheck source=lib/status.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/status.sh"

lab_install_exit_trap

usage() {
  cat <<EOF
Usage: phase2.sh [--kit ZIP] [--dest DIR] [--force] [--no-prompt] [--format vdi|vmdk|qcow2] [--parallel|--no-parallel]

1) inventory-disks.sh
2) convert-disks.sh   (flatten differencing VHDX, convert to VDI)
3) verify-phase2.sh
4) tidy-work.sh       (remove the extracted disks once converted)

$(lab_path_help)
EOF
}

parse_lab_cli "$@"
eval "$(lab_cli_restore_eval)"

ARGS=()
FORMAT=""
FORCE=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --force) ARGS+=("$1"); FORCE=1 ;;
    --no-prompt|--prompt|--parallel|--no-parallel) ARGS+=("$1") ;;
    --format) ARGS+=("$1" "${2:?}"); FORMAT="$2"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown option: $1" ;;
  esac
  shift
done

load_config 0
require_virtio_iso
hv_load
[[ -n "$FORMAT" ]] || FORMAT="$(hv_disk_format)"
log "Stage 2 — convert the server disks"
print_checklist

cd "$ROOT_DIR"

# A server disk still to convert needs its extracted VHDX and ServerParent.
# tidy-work.sh removes those once a conversion passes, so extract again
# (from the kit ZIP if the archive is gone too) when one is missing.
need_extract=()
while IFS= read -r name; do
  out="${CONVERT_DIR}/${name}.${FORMAT}"
  if [[ "$FORCE" -eq 0 && -f "$out" ]] && hv_verify_disk "$out" >/dev/null 2>&1; then
    continue
  fi
  if [[ ! -d "${ZPAQ_DIR}/${name}" || ! -f "${ZPAQ_DIR}/ServerParent.vhdx" ]]; then
    need_extract+=("$name")
  fi
done < <(lab_server_names)
if (( ${#need_extract[@]} )); then
  log "The extracted disks for ${need_extract[*]} were tidied away; extracting the kit again"
  if [[ ! -f "${ZIP_DIR}/Microsoft365DeviceLabKit.zpaq" ]]; then
    "${SCRIPTS_DIR}/extract-lab.sh" --no-prompt --step zip --force
  fi
  "${SCRIPTS_DIR}/extract-lab.sh" --no-prompt --step zpaq --force
  "${SCRIPTS_DIR}/extract-lab.sh" --no-prompt --step organize --force
fi

"${SCRIPTS_DIR}/inventory-disks.sh" --no-prompt
"${SCRIPTS_DIR}/convert-disks.sh" "${ARGS[@]+"${ARGS[@]}"}"
"${SCRIPTS_DIR}/verify-phase2.sh"
"${SCRIPTS_DIR}/tidy-work.sh"

print_checklist
lab_status_ok
