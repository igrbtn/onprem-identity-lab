#!/usr/bin/env bash
# Create and start the lab VMs.
# Windows: per-VM unattend ISO -> qm create -> start. The guests then drive
# themselves: the first DC promotes a new forest (DONE-forest), a dcreplica
# promotes into it (DONE-replica), members wait for AD and join (DONE-node).
# Linux (LINUX_VMS): cloud image + cloud-init; deploy.sh configures them later.
#   ./build.sh            # every VM in lab.conf (existing VMs with these ids are DESTROYED)
#   ./build.sh EX01       # only the named VMs
set -euo pipefail
. "$(dirname "$0")/lib/common.sh"
load_env
require_lab_pw
. "$KIT_ROOT/lib/pve.sh"
. "$KIT_ROOT/lib/unattend.sh"
. "$KIT_ROOT/lib/linux.sh"

WANT="${*:-}"
DC=$(vm_with_role dc)
DC_IP=$(vm_field "$DC" 4)
DC_FQDN="$(echo "$DC" | tr 'A-Z' 'a-z').$DOMAIN"

echo "$VMS" | while IFS=: read -r vmid name node ip ram cores osdisk image roles; do
    [ -z "${vmid:-}" ] && continue
    if [ -n "$WANT" ] && ! echo " $WANT " | grep -q " $name "; then continue; fi
    eval "img=\${IMG_$image:-}"
    [ -n "$img" ] || { echo "image '$image' of $name is not defined as IMG_$image" >&2; exit 1; }
    tpl="$KIT_ROOT/guest/bootstrap_member.ps1"
    case ",$roles," in
        *,dc,*)        tpl="$KIT_ROOT/guest/bootstrap_dc_forest.ps1" ;;
        *,dcreplica,*) tpl="$KIT_ROOT/guest/bootstrap_dc_replica.ps1" ;;
    esac
    echo "=== $name (vmid $vmid) on $node -> $ip [$roles] $img"

    tmp=$(mktemp -d)
    cp "$tpl" "$tmp/bootstrap.ps1"
    render_tokens "$tmp/bootstrap.ps1" "VMTAG=$name" "IP=$ip" "PREFIX=$PREFIX" "GW=$GATEWAY" \
        "DNS=$DC_IP" "DNS_ALL=$(dc_ips)" "DOMAIN=$DOMAIN" "NETBIOS=$NETBIOS" \
        "DNS_FORWARD=$DNS_FORWARD" "DC_FQDN=$DC_FQDN"
    make_unattend_iso "$name" "$tmp/bootstrap.ps1" "$node" "$img"
    rm -rf "$tmp"

    new_lab_vm "$name" "$vmid" "$node" "$ram" "$cores" "$osdisk"
    start_lab_vm "$vmid" "$node"
    echo "    started (UEFI boot prompt answered)"
done

echo "${LINUX_VMS:-}" | while IFS=: read -r vmid name node ip rest; do
    [ -z "${vmid:-}" ] && continue
    if [ -n "$WANT" ] && ! echo " $WANT " | grep -q " $name "; then continue; fi
    echo "=== $name (vmid $vmid) on $node -> $ip [linux]"
    new_linux_vm "$name"
    echo "    started (cloud-init)"
done

echo
echo "Watch: ./bin/status.sh -w   (expect $DC|DONE-forest, members |DONE-node)"
