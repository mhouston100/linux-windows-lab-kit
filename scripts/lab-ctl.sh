#!/usr/bin/env bash
# Start, stop, and check lab VMs with the hypervisor selected by HYPERVISOR.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
# shellcheck source=lib/hypervisor.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/hypervisor.sh"

case "${1:-}" in
  snapshot|revert) exec "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lab-snapshot.sh" "$@" ;;
esac

hv_load
exec "${HV_DIR}/control.sh" "$@"
