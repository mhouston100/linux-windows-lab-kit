#!/usr/bin/env bash
# Remove work files the build no longer needs. Stages 2 and 6 run this once
# they pass; it can also be run by hand at any time.
#
# Only files that can be made again from the kit ZIP are removed, and only
# once what was made from them is in place and opens:
#   - flat VHDX intermediates left in tmp/convert by an interrupted run
#   - tmp/convert/ServerParent.* (nothing boots from it)
#   - a server's extracted VHDX tree in tmp/zpaq, once its converted disk opens
#   - tmp/zpaq/ServerParent.vhdx, once every server's converted disk opens
#   - tmp/zpaq/WindowsParent.vhdx, once the converted WindowsParent opens
#   - the kit archive in source/extract (about 32 GB), once all of the above
#     are converted and the kit ZIP itself is still there
#   - links in tmp/organized that point at what was removed
#
# The converted disks are kept: VMs are built from them, and on btrfs or XFS
# they share their blocks with the VM disks, so removing them frees little.
# Stage 2 extracts again when it needs a disk that was removed here, and
# stage 6 unzips the archive again from the kit ZIP.

set -euo pipefail
# shellcheck source=lib/config.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/config.sh"

DRY=0
usage() {
  cat <<EOF
Usage: tidy-work.sh [--dry-run] [--kit ZIP] [--dest DIR]

Remove work files that can be made again from the kit ZIP once what was made
from them is in place. --dry-run lists them without removing anything.
EOF
}

ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY=1 ;;
    --kit|--dest) ARGS+=("$1" "${2:?}"); shift ;;
    --no-prompt) ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown option: $1" ;;
  esac
  shift
done
if (( ${#ARGS[@]} )); then
  # shellcheck source=lib/cli.sh
  source "${SCRIPTS_DIR}/lib/cli.sh"
  parse_lab_cli "${ARGS[@]}"
  eval "$(lab_cli_restore_eval)"
fi

load_config 0
hv_load
FORMAT="$(hv_disk_format)"

removed=0
remove() {
  local path="$1" why="$2" size
  [[ -e "$path" || -L "$path" ]] || return 0
  size="$(du -sh -- "$path" 2>/dev/null | cut -f1)"
  if (( DRY )); then
    log "Would remove ${path} (${size:-?}): ${why}"
  else
    rm -rf -- "$path"
    log "Removed ${path} (${size:-?}): ${why}"
  fi
  removed=$((removed + 1))
}

converted_ok() {
  local out="${CONVERT_DIR}/${1}.${FORMAT}"
  [[ -f "$out" ]] && hv_verify_disk "$out" >/dev/null 2>&1
}

# Leftovers from conversion.
shopt -s nullglob
for flat in "${CONVERT_DIR}"/*.flat.vhdx; do
  remove "$flat" "flat intermediate"
done
for parent in "${CONVERT_DIR}"/ServerParent.*; do
  [[ "$parent" == *.tsv* ]] && continue
  remove "$parent" "the server parent is only read while its children are flattened"
done
shopt -u nullglob

# Extracted server disks.
servers_done=1
while IFS= read -r name; do
  if converted_ok "$name"; then
    remove "${ZPAQ_DIR}/${name}" "converted to ${name}.${FORMAT}"
  else
    servers_done=0
  fi
done < <(lab_server_names)
if (( servers_done )); then
  remove "${ZPAQ_DIR}/ServerParent.vhdx" "every server disk is converted"
fi

# Extracted client parent.
client_done=0
if converted_ok WindowsParent; then
  client_done=1
  remove "${ZPAQ_DIR}/WindowsParent.vhdx" "converted to WindowsParent.${FORMAT}"
fi

# The archive is only read to extract; keep it while anything is left to
# extract, and always when the kit ZIP is gone (it would be the only copy).
if (( servers_done && client_done )); then
  if [[ -f "$LAB_ZIP_PATH" ]]; then
    remove "${ZIP_DIR}/Microsoft365DeviceLabKit.zpaq" "every disk is converted; the kit ZIP has it"
  else
    log "Keeping the kit archive: the kit ZIP is not at ${LAB_ZIP_PATH}"
  fi
fi

# Links that now point nowhere.
if [[ -d "$ORG_DIR" ]]; then
  while IFS= read -r -d '' link; do
    remove "$link" "points at a removed file"
  done < <(find "$ORG_DIR" -xtype l -print0)
fi

if (( removed == 0 )); then
  log "Nothing to tidy."
fi
