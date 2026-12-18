#!/usr/bin/env bash
# Lab progress: Proxmox VM state + C:\Lab\status.txt of every guest (via the agent).
#   ./bin/status.sh [-w]     -w = refresh every 60 s
set -uo pipefail
. "$(dirname "$0")/../lib/common.sh"
load_env
. "$KIT_ROOT/lib/pve.sh"

show() {
    echo "$VMS" | while IFS=: read -r vmid name node ip rest; do
        [ -z "${vmid:-}" ] && continue
        printf '%-7s %-7s %-15s %s\n' "$name" "$node" "$ip" "$(guest_status "$vmid" "$node" 2>/dev/null)"
    done
}
if [ "${1:-}" = "-w" ]; then
    while true; do clear; date '+%H:%M:%S'; echo; show; sleep 60; done
else
    show
fi
