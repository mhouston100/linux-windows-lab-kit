#!/usr/bin/env bash
# Stage 6 work: the client track's own disk. Extract WindowsParent.vhdx from
# the kit archive (stage 1 leaves it out), convert it to the hypervisor's
# format, check it, and remove the extracted VHDX again. A converted
# WindowsParent that is already there is kept.
#
# The kit archive stays in DEST/source/extract after stage 1. When it is gone,
# only the archive and zpaq.exe are unzipped from the kit ZIP again.

set -euo pipefail
# shellcheck source=lib/config.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/config.sh"
# shellcheck source=lib/prereqs.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/prereqs.sh"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-prompt|--prompt) ;;
    -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
    *) die "Unknown option: $1" ;;
  esac
  shift
done

load_config 0
hv_load

FORMAT="$(hv_disk_format)"
OUT="${CONVERT_DIR}/WindowsParent.${FORMAT}"
VHDX="${ZPAQ_DIR}/WindowsParent.vhdx"
ARCHIVE="${ZIP_DIR}/Microsoft365DeviceLabKit.zpaq"

if [[ -f "$OUT" ]] && hv_verify_disk "$OUT" >/dev/null 2>&1; then
  log "WindowsParent is already converted: ${OUT}"
  marker_set "${MARKERS_DIR}/client-convert.done"
  exit 0
fi

ensure_dir "$CONVERT_DIR" "$ZPAQ_DIR"

if [[ ! -f "$VHDX" ]]; then
  if [[ ! -f "$ARCHIVE" || ! -f "${ZIP_DIR}/zpaq.exe" ]]; then
    [[ -f "$LAB_ZIP_PATH" ]] || die "The kit archive is gone from ${ZIP_DIR} and the kit ZIP is not at ${LAB_ZIP_PATH}"
    log "Unzipping the kit archive again from ${LAB_ZIP_PATH}"
    ensure_dir "$ZIP_DIR"
    unzip -o "$LAB_ZIP_PATH" Microsoft365DeviceLabKit.zpaq zpaq.exe -d "$ZIP_DIR"
  fi
  log "Extracting WindowsParent.vhdx from the kit archive"
  run_zpaq x "$ARCHIVE" WindowsParent.vhdx -f -to "$VHDX" || die "Could not extract WindowsParent.vhdx"
  [[ -f "$VHDX" ]] || die "zpaq finished but ${VHDX} is not there"
fi
marker_set "${MARKERS_DIR}/client-extract.done"

log "Converting WindowsParent → ${OUT}"
rm -f -- "${OUT}.part"
qemu-img convert -p -f vhdx -O "$FORMAT" "$VHDX" "${OUT}.part"
mv -f -- "${OUT}.part" "$OUT"
hv_verify_disk "$OUT" || die "The converted WindowsParent does not open: ${OUT}"
rm -f -- "$VHDX"
marker_set "${MARKERS_DIR}/client-convert.done"
log "WindowsParent converted; the extracted VHDX was removed"
