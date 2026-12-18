#!/usr/bin/env bash
# Linux building blocks: Debian cloud image VMs with cloud-init, and running
# rendered scripts on them as root over ssh. Sourced after lib/common.sh.
# bash 3.2 compatible. ASCII only.

LSSH_OPTS="-o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5"

linux_field() {
    # linux_field <name> <column> - LINUX_VMS rows: vmid:name:node:ip:ram_mb:cores:disk_gb:roles
    echo "${LINUX_VMS:-}" | awk -F: -v n="$1" -v c="$2" '$2==n{print $c}'
}

linux_with_role() {
    # every Linux VM whose roles contain <role>, space separated, in table order
    echo "${LINUX_VMS:-}" | awk -F: -v r="$1" '{n=split($8,a,","); for(i=1;i<=n;i++) if(a[i]==r){printf "%s ", $2}}' | sed 's/ $//'
}

new_linux_vm() {
    # new_linux_vm <name> - an existing VM with that vmid is DESTROYED.
    # The cloud image is imported as the OS disk, cloud-init sets the static IP,
    # the lab DNS (both DCs), user "lab" with the workstation key, no password.
    local name="$1" vmid node ip ram cores disk pub
    vmid=$(linux_field "$name" 1); node=$(linux_field "$name" 3); ip=$(linux_field "$name" 4)
    ram=$(linux_field "$name" 5); cores=$(linux_field "$name" 6); disk=$(linux_field "$name" 7)
    pub="${LAB_SSH_PUBKEY:-$HOME/.ssh/id_ed25519.pub}"
    [ -f "$pub" ] || { echo "ssh public key $pub not found (set LAB_SSH_PUBKEY)" >&2; return 1; }
    scp -q $LSSH_OPTS "$pub" "$(node_addr "$node"):/tmp/lab-$vmid.pub"
    on_node "$node" "
      set -e
      qm status $vmid >/dev/null 2>&1 && { qm stop $vmid --skiplock 1 >/dev/null 2>&1 || true; sleep 2; qm destroy $vmid --purge 1 >/dev/null 2>&1 || true; }
      qm create $vmid --name $name --memory $ram --cores $cores --cpu host --ostype l26 \
        --scsihw virtio-scsi-single --net0 virtio,bridge=$BRIDGE --agent enabled=1 \
        --serial0 socket --vga serial0 --onboot 0 >/dev/null
      qm set $vmid --scsi0 $STORAGE:0,import-from=/var/lib/vz/template/iso/$LINUX_IMAGE,discard=on >/dev/null
      qm set $vmid --ide2 $STORAGE:cloudinit --boot order=scsi0 >/dev/null
      qm disk resize $vmid scsi0 ${disk}G >/dev/null
      qm set $vmid --ciuser lab --sshkeys /tmp/lab-$vmid.pub \
        --ipconfig0 ip=$ip/$PREFIX,gw=$GATEWAY --nameserver '$(dc_ips ' ')' --searchdomain $DOMAIN >/dev/null
      rm -f /tmp/lab-$vmid.pub
      qm start $vmid >/dev/null
    "
}

wait_ssh() {
    # wait_ssh <ip> - cloud-init takes 1-2 minutes on first boot
    local i
    for i in $(seq 1 40); do
        ssh -n $LSSH_OPTS "lab@$1" true 2>/dev/null && return 0
        sleep 10
    done
    echo "    $1 did not come up over SSH" >&2
    return 1
}

lsh() {
    # lsh <ip> <command> - one command as root
    ssh -n $LSSH_OPTS "lab@$1" "sudo bash -c $(printf '%q' "$2")"
}

lsh_script() {
    # lsh_script <ip> <rendered script file> - runs as root. The script travels
    # on stdin (secrets never show up in a process list) into a 0600 temp file:
    # with "bash -s" apt-get, psql and friends would eat the rest of the script.
    ssh $LSSH_OPTS "lab@$1" 'umask 077; f=$(mktemp); cat >"$f"; sudo bash "$f"; rc=$?; rm -f "$f"; exit $rc' < "$2"
}

lsh_put() {
    # lsh_put <ip> <guest path> <mode> - stdin -> file owned by root
    ssh $LSSH_OPTS "lab@$1" "sudo install -D -m $3 /dev/stdin $2"
}

render_linux() {
    # render_linux <template> <out> KEY=value ... -> tokens + __LAB_PW__
    cp "$1" "$2"; local out="$2"; shift 2
    render_tokens "$out" "$@"
    render_secret "$out"
    if grep -o '__[A-Z0-9_]*__' "$out" >/dev/null; then
        echo "unrendered tokens: $(grep -o '__[A-Z0-9_]*__' "$out" | sort -u | tr '\n' ' ')" >&2
        return 1
    fi
}
