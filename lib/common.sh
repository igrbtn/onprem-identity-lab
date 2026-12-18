#!/usr/bin/env bash
# Shared helpers: .env + lab.conf loading, ssh to Proxmox nodes, secret tokens.
# Source from every entry point:  . "$(dirname "$0")/../lib/common.sh"
# bash 3.2 compatible (stock macOS). ASCII only.

KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

load_env() {
    # An already exported variable wins; .env only fills the gaps.
    if [ -f "$KIT_ROOT/.env" ]; then
        set -a
        # shellcheck disable=SC1091
        . "$KIT_ROOT/.env"
        set +a
    fi
    : "${PVE_SSH:?PVE_SSH is not set - copy .env.example to .env and fill it in}"
    local conf="${LAB_CONF:-$KIT_ROOT/lab.conf}"
    [ -f "$conf" ] || { echo "lab config not found: $conf" >&2; exit 1; }
    # shellcheck disable=SC1090
    . "$conf"
}

require_lab_pw() {
    : "${LAB_PW:?LAB_PW is not set - needed for the __LAB_PW__ token}"
    # LAB_PW goes into single-quoted PowerShell strings, XML and keycloak.conf,
    # so refuse the characters that would break out of those contexts.
    case "$LAB_PW" in
        *[\'\"\;\<\>\&\`\$\\\ ]*)
            echo "LAB_PW contains a forbidden character (quote ; < > & backtick \$ backslash space)." >&2
            echo "Allowed: letters, digits, @ # % ^ * ( ) - _ + = . ," >&2
            exit 1 ;;
    esac
}

# --- ssh --------------------------------------------------------------------

# -n is mandatory: without it ssh eats the stdin of "while read" loops over the
# VM list and only the first machine is ever processed.
SSH_OPTS="-n -o BatchMode=yes -o StrictHostKeyChecking=no"

pve() {
    # command on the entry node (ISO assembly, media download)
    # shellcheck disable=SC2086
    ssh $SSH_OPTS "$PVE_SSH" "$@"
}

node_addr() {
    # node name -> ssh target, from NODES="pve-01=10.0.0.11 pve-02=10.0.0.12" in lab.conf
    local pair
    for pair in $NODES; do
        if [ "${pair%%=*}" = "$1" ]; then echo "root@${pair#*=}"; return 0; fi
    done
    echo "node $1 is not in NODES" >&2
    return 1
}

on_node() {
    # on_node <node> <command> - direct ssh to the node that runs the VM.
    # One hop only: a second ssh hop breaks the quoting of "qm guest exec".
    local target; target=$(node_addr "$1") || return 1
    shift
    # shellcheck disable=SC2086
    ssh $SSH_OPTS "$target" "$@"
}

# --- VM table ----------------------------------------------------------------
# VMS rows: vmid:name:node:ip:ram_mb:cores:osdisk_gb:image_var:roles

vm_field() {
    # vm_field <name> <column 1..9>
    echo "$VMS" | awk -F: -v n="$1" -v c="$2" '$2==n{print $c}'
}

vm_with_role() {
    # first VM whose roles column contains <role>
    echo "$VMS" | awk -F: -v r="$1" '{n=split($9,a,","); for(i=1;i<=n;i++) if(a[i]==r){print $2; exit}}'
}

vms_with_role() {
    # every VM whose roles column contains <role>, space separated, table order
    echo "$VMS" | awk -F: -v r="$1" '{n=split($9,a,","); for(i=1;i<=n;i++) if(a[i]==r){printf "%s ", $2}}' | sed 's/ $//'
}

dc_ips() {
    # IPs of the domain controllers, first DC first, joined with <sep> (default ,)
    echo "$VMS" | awk -F: -v s="${1:-,}" '{n=split($9,a,","); for(i=1;i<=n;i++) if(a[i]=="dc"||a[i]=="dcreplica"){printf "%s%s", (c++?s:""), $4}}'
}

# --- secrets ----------------------------------------------------------------

render_secret() {
    # Replace __LAB_PW__ in a file in place without putting the password on a
    # command line. Python does an ordinal replace - sed would mangle & and \.
    require_lab_pw
    LAB_PW="$LAB_PW" python3 - "$1" <<'PY'
import os, sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read().replace('__LAB_PW__', os.environ['LAB_PW'])
open(p, 'w', encoding='utf-8').write(s)
PY
}

render_secret_xml() {
    require_lab_pw
    LAB_PW="$LAB_PW" python3 - "$1" <<'PY'
import os, sys, xml.sax.saxutils as x
p = sys.argv[1]
s = open(p, encoding='utf-8').read().replace('__LAB_PW__', x.escape(os.environ['LAB_PW']))
open(p, 'w', encoding='utf-8').write(s)
PY
}

render_tokens() {
    # render_tokens <file> KEY=value ... - plain tokens __KEY__, no secrets here
    local f="$1"; shift
    python3 - "$f" "$@" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
for kv in sys.argv[2:]:
    k, v = kv.split('=', 1)
    s = s.replace('__%s__' % k, v)
open(p, 'w', encoding='utf-8').write(s)
PY
}
