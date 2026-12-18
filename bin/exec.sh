#!/usr/bin/env bash
# Run PowerShell inside a lab guest through the guest agent (as SYSTEM).
#   ./bin/exec.sh DC01 "Get-ADDomain | Select DNSRoot"
set -euo pipefail
. "$(dirname "$0")/../lib/common.sh"
load_env
. "$KIT_ROOT/lib/pve.sh"
NAME="${1:?usage: exec.sh <VM> <powershell>}"; shift
[ $# -gt 0 ] || { echo "usage: exec.sh <VM> <powershell>" >&2; exit 1; }
vmid=$(vm_field "$NAME" 1); node=$(vm_field "$NAME" 3)
[ -n "$vmid" ] || { echo "unknown VM: $NAME" >&2; exit 1; }
guest_ps "$vmid" "$node" "${EXEC_TIMEOUT:-300}" "$*"
echo
