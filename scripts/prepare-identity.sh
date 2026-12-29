#!/usr/bin/env bash
# Operator notes for the lab, written at the end of stage 3 into
# TMP_DIR/identity: credentials.md, first-boot-notes.md and summary.env. They
# hold no password. (Client answer files are written straight onto each
# client's disk in stage 7; VM descriptions are set when each VM is created.)

set -euo pipefail
# shellcheck source=lib/config.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/config.sh"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-prompt|--prompt) ;;
    -h|--help) sed -n '2,6p' "$0"; exit 0 ;;
    *) die "Unknown option: $1" ;;
  esac
  shift
done

load_config 0

IDENTITY_DIR="${TMP_DIR}/identity"
ensure_dir "$IDENTITY_DIR"
# Answer files an older kit rendered here carried the lab password.
rm -rf -- "${IDENTITY_DIR}/unattend"

CORPNET_INTNET="${LAB_PREFIX}-${LAB_NETWORK_NAME}"

render() {
  local src="$1" dest="$2" content
  content="$(cat "$src")"
  content="${content//\{\{LAB_ADMIN_USER\}\}/"${LAB_ADMIN_USER}"}"
  content="${content//\{\{LAB_DOMAIN\}\}/"${LAB_DOMAIN}"}"
  content="${content//\{\{VM_ROOT\}\}/"${VM_ROOT}"}"
  content="${content//\{\{IDENTITY_DIR\}\}/"${IDENTITY_DIR}"}"
  content="${content//\{\{CORPNET_INTNET\}\}/"${CORPNET_INTNET}"}"
  content="${content//\{\{TIMEZONE\}\}/"${LAB_WINDOWS_TIMEZONE}"}"
  printf '%s\n' "$content" >"$dest"
  log "Wrote $dest"
}

render "${ROOT_DIR}/templates/identity/credentials.md.tmpl" "${IDENTITY_DIR}/credentials.md"
render "${ROOT_DIR}/templates/identity/first-boot-notes.md.tmpl" "${IDENTITY_DIR}/first-boot-notes.md"

cat >"${IDENTITY_DIR}/summary.env" <<SUMMARY
LAB_DOMAIN=${LAB_DOMAIN}
LAB_ADMIN_USER=${LAB_ADMIN_USER}
LAB_ADMIN_PASSWORD_SET=1
CORPNET_INTNET=${CORPNET_INTNET}
IDENTITY_DIR=${IDENTITY_DIR}
SUMMARY
log "Operator notes: ${IDENTITY_DIR}"
