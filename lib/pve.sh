#!/usr/bin/env bash
# Proxmox building blocks: create/start lab VMs, read guest status, push and run
# scripts inside a guest through qemu-guest-agent. Sourced after lib/common.sh.
# bash 3.2 compatible. ASCII only.

new_lab_vm() {
    # new_lab_vm <name> <vmid> <node> <ram_mb> <cores> <osdisk_gb>
    # UEFI + q35. OS disk on SATA: Windows installs without extra drivers.
    # NIC is e1000 on purpose: WinPE injects only boot-critical drivers, so
    # virtio-net never reaches the installed system and the guest has no network.
    # An existing VM with this vmid is DESTROYED.
    local name="$1" vmid="$2" node="$3" ram="$4" cores="$5" osdisk="$6"
    on_node "$node" "
      qm status $vmid >/dev/null 2>&1 && { qm stop $vmid --skiplock 1 >/dev/null 2>&1 || true; sleep 2; qm destroy $vmid --purge 1 >/dev/null 2>&1 || true; }
      qm create $vmid --name $name --memory $ram --cores $cores --sockets 1 --cpu host \
        --machine q35 --bios ovmf --efidisk0 $STORAGE:1,efitype=4m,pre-enrolled-keys=0 \
        --scsihw virtio-scsi-single --net0 e1000,bridge=$BRIDGE \
        --ostype win11 --agent enabled=1 --tablet 0 --onboot 0
      qm set $vmid --sata0 $STORAGE:$osdisk,cache=writeback
      qm set $vmid --ide2 $ISO_STORE:iso/$WIN_ISO,media=cdrom
      qm set $vmid --ide0 $ISO_STORE:iso/unattend-$name.iso,media=cdrom
      qm set $vmid --boot order=ide2\;sata0
    "
}

start_lab_vm() {
    # Answers the UEFI "Press any key to boot from CD or DVD" prompt for ~12 s.
    # Without it OVMF falls through to the empty disk; a later keypress would
    # restart setup from scratch on the next reboot.
    local vmid="$1" node="$2"
    on_node "$node" "
      qm start $vmid
      for i in 1 2 3 4 5 6 7 8 9 10 11 12; do echo 'sendkey ret' | qm monitor $vmid >/dev/null 2>&1; sleep 1; done
    "
}

agent_out() {
    # extract out-data from the JSON that "qm guest exec" prints
    python3 -c 'import json,sys
raw = sys.stdin.read()
try:
    print(json.loads(raw, strict=False).get("out-data", "").replace("\r", ""), end="")
except ValueError:
    pass'
}

guest_ps() {
    # guest_ps <vmid> <node> <timeout_s> <powershell one-liner>
    # The command travels as -EncodedCommand (UTF-16LE base64): no quoting
    # survives bash -> ssh -> qm -> powershell otherwise.
    local vmid="$1" node="$2" t="$3" b64
    b64=$(printf '%s' "$4" | iconv -f UTF-8 -t UTF-16LE | base64 | tr -d '\n')
    on_node "$node" "qm guest exec $vmid --timeout $t -- powershell.exe -NoProfile -EncodedCommand $b64" | agent_out
}

guest_status() {
    # guest_status <vmid> <node> -> "<vmstate> | <C:\Lab\status.txt>"
    local vmid="$1" node="$2" st gs
    st=$(on_node "$node" "qm status $vmid 2>/dev/null | awk '{print \$2}'")
    gs=$(on_node "$node" "qm guest exec $vmid --timeout 8 -- cmd.exe /c type C:\\\\Lab\\\\status.txt" 2>/dev/null | agent_out | tr -d '\n')
    echo "${st:-absent} | ${gs:-(agent silent - installing or booting)}"
}

push_file() {
    # push_file <vmid> <node> <local file> <guest path>
    # A Windows command line stops at 32767 chars, so the base64 goes over in
    # 20000-char pieces and is decoded inside the guest.
    local vmid="$1" node="$2" src="$3" dst="$4" b64 chunk tmpb
    b64=$(base64 < "$src" | tr -d '\n')
    tmpb="C:\\Lab\\push-$$.b64"
    guest_ps "$vmid" "$node" 30 "New-Item -ItemType Directory -Force C:\\Lab | Out-Null; Set-Content -Path '$tmpb' -Value '' -NoNewline" >/dev/null
    while [ -n "$b64" ]; do
        chunk="${b64:0:20000}"; b64="${b64:20000}"
        guest_ps "$vmid" "$node" 30 "Add-Content -Path '$tmpb' -Value '$chunk' -NoNewline" >/dev/null
    done
    guest_ps "$vmid" "$node" 60 "[IO.File]::WriteAllBytes('$dst', [Convert]::FromBase64String([IO.File]::ReadAllText('$tmpb'))); Remove-Item '$tmpb'" >/dev/null
}

run_role() {
    # run_role <vm name> <roles/role_x.ps1> <task name> [KEY=value ...]
    # Renders the role template (plain tokens + __LAB_PW__), pushes it as
    # C:\Lab\<task>.ps1 and starts it once as SYSTEM. Every role re-registers
    # itself as a scheduled task under DOMAIN\Administrator: the guest agent runs
    # as SYSTEM, which has no Enterprise/Schema Admin rights.
    local name="$1" tpl="$2" task="$3"; shift 3
    local vmid node tmp
    vmid=$(vm_field "$name" 1); node=$(vm_field "$name" 3)
    [ -n "$vmid" ] || { echo "unknown VM: $name" >&2; return 1; }
    tmp=$(mktemp -d)
    cp "$tpl" "$tmp/role.ps1"
    render_tokens "$tmp/role.ps1" "VMTAG=$name" "TASK=$task" "$@"
    render_secret "$tmp/role.ps1"
    if grep -o '__[A-Z_]*__' "$tmp/role.ps1" >/dev/null; then
        echo "unrendered tokens in $tpl: $(grep -o '__[A-Z_]*__' "$tmp/role.ps1" | sort -u | tr '\n' ' ')" >&2
        rm -rf "$tmp"; return 1
    fi
    push_file "$vmid" "$node" "$tmp/role.ps1" "C:\\Lab\\$task.ps1"
    rm -rf "$tmp"
    # -File with a quadruple backslash: single ssh hop, then qm, then cmd
    on_node "$node" "qm guest exec $vmid --timeout 120 -- powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\\\\Lab\\\\$task.ps1" >/dev/null
    echo "    $task pushed to $name"
}

wait_status() {
    # wait_status <vm name> <substring> <max_minutes> - poll C:\Lab\status.txt
    local name="$1" want="$2" max="$3" vmid node s t=0
    vmid=$(vm_field "$name" 1); node=$(vm_field "$name" 3)
    while [ "$t" -lt $((max * 60)) ]; do
        s=$(guest_status "$vmid" "$node" 2>/dev/null)
        case "$s" in
            *"$want"*) echo "    $name: $s"; return 0 ;;
            *error*|*-exit-*) echo "    $name: $s"; return 1 ;;
        esac
        sleep 60; t=$((t + 60))
    done
    echo "    TIMEOUT: $name did not reach $want in ${max}m (last: $s)"
    return 1
}
