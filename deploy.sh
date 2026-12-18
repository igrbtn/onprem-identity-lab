#!/usr/bin/env bash
# Whole lab, unattended, in dependency order:
#   build VMs -> forest -> replica DCs -> members joined -> DNS records
#   -> AD CS (+LDAPS on every DC) -> HAProxy cert request signed on the CA
#   -> first Exchange (background, 60-90 min) -> AD FS farm -> Keycloak
#   -> HAProxy + VRRP VIP -> next Exchange servers -> DAG
#   -> remove unattend ISOs (they carry the password).
#   ./deploy.sh            # from scratch (VMs with the lab.conf ids are DESTROYED)
#   ./deploy.sh --keep     # VMs already built, start from the DNS step
# Every wait is bounded and names the phase that timed out.
set -uo pipefail
. "$(dirname "$0")/lib/common.sh"
load_env
require_lab_pw
. "$KIT_ROOT/lib/pve.sh"
. "$KIT_ROOT/lib/linux.sh"

say() { echo "[$(date -u +%H:%M:%SZ)] $*"; }
die() { say "FAILED: $*"; exit 1; }
lc()  { echo "$1" | tr 'A-Z' 'a-z'; }
first() { echo "$1" | awk '{print $1}'; }

DC=$(vm_with_role dc);              REPLICAS=$(vms_with_role dcreplica)
CA=$(vm_with_role adcs);            ADFS_ALL=$(vms_with_role adfs)
KC_WIN=$(vm_with_role keycloak);    EX_ALL=$(vms_with_role exchange)
KC_ALL=$(linux_with_role kc);       HAP_ALL=$(linux_with_role hap)
ADFS=$(first "$ADFS_ALL");          EX=$(first "$EX_ALL")
DC_FQDN="$(lc "$DC").$DOMAIN"
DOMAIN_DN="DC=$(echo "$DOMAIN" | sed 's/\./,DC=/g')"
MAIL1="$(first "$MAIL_HOSTS").$DOMAIN"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT

[ -n "$KC_ALL" ] && [ -z "$HAP_ALL" ] && die "kc VMs need a hap pair in front (hostname=https://$KC_HOST.$DOMAIN)"

if [ "${1:-}" != "--keep" ]; then
    say "=== build VMs"
    "$KIT_ROOT/build.sh" || die "build"
    say "=== waiting for the forest on $DC (Windows setup + promo, ~20-30 min)"
    wait_status "$DC" DONE-forest 50 || die "forest"
    for r in $REPLICAS; do wait_status "$r" DONE-replica 45 || die "replica DC $r"; done
    echo "$VMS" | while IFS=: read -r vmid name node ip ram cores disk image roles; do
        [ -z "${vmid:-}" ] && continue
        case ",$roles," in *,dc,*|*,dcreplica,*) continue ;; esac
        wait_status "$name" DONE-node 45 || exit 1
    done || die "domain join"
fi

say "=== DNS records on $DC"
if [ -n "$HAP_ALL" ]; then
    STS_IP=$HAPROXY_VIP; KC_IP=$HAPROXY_VIP; MAIL_IP=$HAPROXY_VIP
else
    STS_IP=$(vm_field "$ADFS" 4); KC_IP=$(vm_field "$KC_WIN" 4); MAIL_IP=$(vm_field "$EX" 4)
fi
recs=""
[ -n "$ADFS" ] && recs="$recs $STS_HOST=$STS_IP"
[ -n "$KC_WIN$KC_ALL" ] && recs="$recs $KC_HOST=$KC_IP"
if [ -n "$EX" ]; then for h in $MAIL_HOSTS; do recs="$recs $h=$MAIL_IP"; done; fi
for n in $KC_ALL $HAP_ALL; do recs="$recs $(lc "$n")=$(linux_field "$n" 4)"; done
ps=""
for r in $recs; do
    ps="$ps if (-not (Get-DnsServerResourceRecord -ZoneName '$DOMAIN' -Name '${r%%=*}' -ErrorAction SilentlyContinue)) { Add-DnsServerResourceRecordA -ZoneName '$DOMAIN' -Name '${r%%=*}' -IPv4Address '${r#*=}' };"
done
guest_ps "$(vm_field "$DC" 1)" "$(vm_field "$DC" 3)" 60 "$ps Get-DnsServerResourceRecord -ZoneName '$DOMAIN' -RRType A | ForEach-Object { \$_.HostName + ' ' + \$_.RecordData.IPv4Address }"
echo

if [ -n "$CA" ]; then
    say "=== AD CS on $CA"
    run_role "$CA" "$KIT_ROOT"/roles/role_adcs.ps1 Lab-Role-ADCS "CA_NAME=$CA_NAME" "NETBIOS=$NETBIOS"
    wait_status "$CA" DONE-adcs 20 || die "adcs"
    # a replica promoted before the CA existed autoenrolls only at the next GP
    # refresh (hours): pull the DC certificate now, Keycloak needs LDAPS on all
    for r in $REPLICAS; do
        say "    LDAPS on $r"
        out=$(guest_ps "$(vm_field "$r" 1)" "$(vm_field "$r" 3)" 900 "& gpupdate.exe /target:computer /force | Out-Null; for (\$i = 0; \$i -lt 20; \$i++) { & certutil.exe -pulse | Out-Null; Start-Sleep 30; if ((Test-NetConnection localhost -Port 636 -WarningAction SilentlyContinue).TcpTestSucceeded) { 'OK'; break } }")
        case "$out" in *OK*) echo "    $r: LDAPS up" ;; *) die "LDAPS on $r" ;; esac
    done
fi

if [ -n "$HAP_ALL" ]; then
    H1=$(first "$HAP_ALL"); H1_IP=$(linux_field "$H1" 4)
    say "=== HAProxy key + CSR on $H1"
    wait_ssh "$H1_IP" || die "ssh $H1"
    san=""
    for h in $MAIL_HOSTS $STS_HOST $KC_HOST; do san="${san:+$san,}DNS:$h.$DOMAIN"; done
    lsh "$H1_IP" "install -d -m 700 /root/lab-tls && [ -f /root/lab-tls/lab.key ] || openssl req -new -newkey rsa:2048 -nodes -keyout /root/lab-tls/lab.key -out /root/lab-tls/lab.csr -subj /CN=$MAIL1 -addext subjectAltName=$san 2>/dev/null; chmod 600 /root/lab-tls/lab.key" || die "csr"
    lsh "$H1_IP" "cat /root/lab-tls/lab.csr" > "$WORK/lab.csr"
    guest_ps "$(vm_field "$CA" 1)" "$(vm_field "$CA" 3)" 30 "New-Item -ItemType Directory -Force C:\\Lab\\csr | Out-Null" >/dev/null
    push_file "$(vm_field "$CA" 1)" "$(vm_field "$CA" 3)" "$WORK/lab.csr" "C:\\Lab\\csr\\req.csr"
fi

if [ -n "$CA" ]; then
    say "=== CA housekeeping on $CA (bind account, CA PEM, CSR signing)"
    partner=none; [ -n "$REPLICAS" ] && partner=$(vm_field "$(first "$REPLICAS")" 4)
    run_role "$CA" "$KIT_ROOT"/roles/role_dc_post.ps1 Lab-Role-DCPost "NETBIOS=$NETBIOS" "DOMAIN=$DOMAIN" \
        "CA_NAME=$CA_NAME" "PARTNER_IP=$partner" "USERS_DN=CN=Users,$DOMAIN_DN"
    wait_status "$CA" DONE-dcpost 15 || die "dc post"
    guest_ps "$(vm_field "$CA" 1)" "$(vm_field "$CA" 3)" 30 "Get-Content C:\\Lab\\ca.pem -Raw" | tr -d '\r' > "$WORK/ca.pem"
    grep -q 'BEGIN CERTIFICATE' "$WORK/ca.pem" || die "CA PEM not read from $CA"
    if [ -n "$HAP_ALL" ]; then
        guest_ps "$(vm_field "$CA" 1)" "$(vm_field "$CA" 3)" 30 "Get-Content C:\\Lab\\csr\\cert.pem -Raw" | tr -d '\r' > "$WORK/lab.crt"
        grep -q 'BEGIN CERTIFICATE' "$WORK/lab.crt" || die "HAProxy certificate not signed"
    fi
fi

start_exchange() {  # start_exchange <vm> <yes|no>
    on_node "$(vm_field "$1" 3)" "qm set $(vm_field "$1" 1) --ide2 $ISO_STORE:iso/$EXCHANGE_ISO,media=cdrom" >/dev/null \
        || die "Exchange ISO $EXCHANGE_ISO is not on node $(vm_field "$1" 3)"
    run_role "$1" "$KIT_ROOT"/roles/role_exchange.ps1 Lab-Role-Exchange "NETBIOS=$NETBIOS" "ORG=$EXCHANGE_ORG" "PREP=$2"
}
if [ -n "$EX" ]; then
    say "=== Exchange on $EX (prepares AD, runs on its own, 60-90 min)"
    start_exchange "$EX" yes
fi

if [ -n "$ADFS" ]; then
    hosts=$(echo "$ADFS_ALL" | tr ' ' ',')
    adfs_args="NETBIOS=$NETBIOS DOMAIN=$DOMAIN STS_FQDN=$STS_HOST.$DOMAIN GMSA=adfsgmsa GMSA_HOSTS=$hosts PRIMARY_FQDN=$(lc "$ADFS").$DOMAIN"
    say "=== AD FS farm on $ADFS"
    # shellcheck disable=SC2086
    run_role "$ADFS" "$KIT_ROOT"/roles/role_adfs.ps1 Lab-Role-ADFS $adfs_args ADFS_MODE=primary
    wait_status "$ADFS" DONE-adfs 40 || die "adfs $ADFS"
    for n in $ADFS_ALL; do
        [ "$n" = "$ADFS" ] && continue
        say "=== AD FS node $n joins the farm"
        guest_ps "$(vm_field "$ADFS" 1)" "$(vm_field "$ADFS" 3)" 30 "[Convert]::ToBase64String([IO.File]::ReadAllBytes('C:\\Lab\\adfs-ssl.pfx'))" \
            | tr -d '\r\n' | base64 -d > "$WORK/adfs.pfx" 2>/dev/null
        [ -s "$WORK/adfs.pfx" ] || die "farm certificate PFX not read from $ADFS"
        push_file "$(vm_field "$n" 1)" "$(vm_field "$n" 3)" "$WORK/adfs.pfx" "C:\\Lab\\adfs-ssl.pfx"
        rm -f "$WORK/adfs.pfx"
        # shellcheck disable=SC2086
        run_role "$n" "$KIT_ROOT"/roles/role_adfs.ps1 Lab-Role-ADFS $adfs_args ADFS_MODE=node
        wait_status "$n" DONE-adfs 40 || die "adfs $n"
    done
    guest_ps "$(vm_field "$ADFS" 1)" "$(vm_field "$ADFS" 3)" 30 "Remove-Item C:\\Lab\\adfs-ssl.pfx -ErrorAction SilentlyContinue" >/dev/null
fi

if [ -n "$KC_WIN" ]; then
    say "=== Keycloak (Windows) on $KC_WIN"
    run_role "$KC_WIN" "$KIT_ROOT"/roles/role_keycloak.ps1 Lab-Role-Keycloak "NETBIOS=$NETBIOS" "DOMAIN=$DOMAIN" \
        "KC_FQDN=$KC_HOST.$DOMAIN" "KC_PORT=$KC_PORT" "KC_VERSION=$KC_VERSION" "KC_REALM=$KC_REALM" \
        "CA_NAME=$CA_NAME" "DC_FQDN=$DC_FQDN" "USERS_DN=CN=Users,$DOMAIN_DN"
    wait_status "$KC_WIN" DONE-keycloak 40 || die "keycloak"
fi

if [ -n "$KC_ALL" ]; then
    KC1=$(first "$KC_ALL"); KC1_IP=$(linux_field "$KC1" 4)
    kc_ips=""; for n in $KC_ALL; do kc_ips="${kc_ips:+$kc_ips,}$(linux_field "$n" 4)"; done
    hap_ips=""; for n in $HAP_ALL; do hap_ips="${hap_ips:+$hap_ips,}$(linux_field "$n" 4)"; done
    for n in $KC_ALL; do
        ip=$(linux_field "$n" 4)
        role=standby; [ "$n" = "$KC1" ] && role=primary
        say "=== Keycloak + PostgreSQL ($role) on $n"
        wait_ssh "$ip" || die "ssh $n"
        lsh_put "$ip" /etc/keycloak/lab-ca.pem 644 < "$WORK/ca.pem" || die "CA to $n"
        render_linux "$KIT_ROOT/linux/kc-node.sh" "$WORK/kc.sh" "ROLE=$role" "HOSTNAME=$(lc "$n")" \
            "DOMAIN=$DOMAIN" "NODE_IP=$ip" "PEER_IP=$KC1_IP" "KC_IPS=$kc_ips" "HAP_IPS=$hap_ips" \
            "KC_VERSION=$KC_VERSION" "KC_FQDN=$KC_HOST.$DOMAIN" || die "render kc-node"
        lsh_script "$ip" "$WORK/kc.sh" || die "keycloak on $n (journalctl -u keycloak)"
        rm -f "$WORK/kc.sh"
    done
    say "=== realm $KC_REALM, LDAP federation, TOTP (via $KC1)"
    ldap_urls=""; for d in $DC $REPLICAS; do ldap_urls="${ldap_urls:+$ldap_urls }ldaps://$(lc "$d").$DOMAIN:636"; done
    render_linux "$KIT_ROOT/linux/kc-realm.py" "$WORK/realm.py" "KC_REALM=$KC_REALM" "LDAP_URLS=$ldap_urls" \
        "BIND_UPN=svc-kc-ldap@$DOMAIN" "BASE_DN=CN=Users,$DOMAIN_DN" || die "render kc-realm"
    ssh $LSSH_OPTS "lab@$KC1_IP" 'python3 -' < "$WORK/realm.py" || die "realm setup"
    rm -f "$WORK/realm.py"
    # the bootstrap admin password must not stay in a file once the admin exists
    lsh "$KC1_IP" "rm -f /etc/keycloak/bootstrap.env"
fi

if [ -n "$HAP_ALL" ]; then
    ex_srv=""; adfs_srv=""; kc_srv=""
    for n in $EX_ALL; do
        ex_srv="$ex_srv    server $(lc "$n") $(vm_field "$n" 4):443 ssl verify none sni str($MAIL1) check check-sni $MAIL1 inter 5s downinter 2s fall 3 rise 2
"
    done
    for n in $ADFS_ALL; do
        adfs_srv="$adfs_srv    server $(lc "$n") $(vm_field "$n" 4):443 ssl verify required ca-file internal-ca.pem verifyhost $STS_HOST.$DOMAIN sni str($STS_HOST.$DOMAIN) check port 80 no-check-ssl inter 5s downinter 2s fall 3 rise 2
"
    done
    for n in $KC_ALL; do
        kc_srv="$kc_srv    server $(lc "$n") $(linux_field "$n" 4):8080 check inter 5s downinter 2s fall 3 rise 2
"
    done
    [ -n "$KC_WIN" ] && kc_srv="    server $(lc "$KC_WIN") $(vm_field "$KC_WIN" 4):$KC_PORT ssl verify required ca-file internal-ca.pem sni str($KC_HOST.$DOMAIN) check inter 5s fall 3 rise 2
"
    ex_hosts=""; for h in $MAIL_HOSTS; do ex_hosts="${ex_hosts:+$ex_hosts }$h.$DOMAIN"; done
    cp "$KIT_ROOT/linux/haproxy.cfg.tpl" "$WORK/haproxy.cfg"
    render_tokens "$WORK/haproxy.cfg" "VIP=$HAPROXY_VIP" "TRUST_NETS=$TRUST_NETS" "EX_HOSTS=$ex_hosts" \
        "STS_FQDN=$STS_HOST.$DOMAIN" "KC_FQDN=$KC_HOST.$DOMAIN" \
        "EX_SERVERS=${ex_srv%?}" "ADFS_SERVERS=${adfs_srv%?}" "KC_SERVERS=${kc_srv%?}"
    if grep -o '__[A-Z0-9_]*__' "$WORK/haproxy.cfg" >/dev/null; then die "haproxy.cfg has unrendered tokens"; fi

    # one key for the pair: lab.pem is built on the first node and copied
    H1=$(first "$HAP_ALL"); H1_IP=$(linux_field "$H1" 4)
    cat "$WORK/lab.crt" "$WORK/ca.pem" | lsh_put "$H1_IP" /root/lab-tls/chain.pem 600
    lsh "$H1_IP" "cat /root/lab-tls/chain.pem /root/lab-tls/lab.key > /root/lab-tls/lab.pem; chmod 600 /root/lab-tls/lab.pem"
    prio=150; state=MASTER
    for n in $HAP_ALL; do
        ip=$(linux_field "$n" 4)
        peer=""; for m in $HAP_ALL; do [ "$m" = "$n" ] || peer=$(linux_field "$m" 4); done
        say "=== HAProxy + keepalived ($state) on $n"
        wait_ssh "$ip" || die "ssh $n"
        if [ "$n" != "$H1" ]; then
            lsh "$H1_IP" "cat /root/lab-tls/lab.pem" | lsh_put "$ip" /root/lab-tls/lab.pem 600 || die "cert to $n"
        fi
        lsh_put "$ip" /root/lab-tls/ca.pem 644 < "$WORK/ca.pem"
        lsh_put "$ip" /root/lab-tls/haproxy.cfg 644 < "$WORK/haproxy.cfg"
        render_linux "$KIT_ROOT/linux/hap-node.sh" "$WORK/hap.sh" "HOSTNAME=$(lc "$n")" "DOMAIN=$DOMAIN" \
            "VIP=$HAPROXY_VIP" "PREFIX=$PREFIX" "VRID=$VRRP_ID" "STATE=$state" "PRIO=$prio" \
            "NODE_IP=$ip" "PEER_IP=$peer" || die "render hap-node"
        lsh_script "$ip" "$WORK/hap.sh" || die "haproxy on $n"
        rm -f "$WORK/hap.sh"
        prio=$((prio - 50)); state=BACKUP
    done
fi

if [ -n "$EX" ]; then
    say "=== waiting for Exchange on $EX"
    wait_status "$EX" DONE-exchange 120 || die "exchange $EX (guest logs: C:\\Lab\\role_exchange.log, C:\\ExchangeSetupLogs)"
    # next servers one at a time: setup of two servers in parallel races on AD objects
    for n in $EX_ALL; do
        [ "$n" = "$EX" ] && continue
        say "=== Exchange on $n"
        start_exchange "$n" no
        wait_status "$n" DONE-exchange 120 || die "exchange $n"
    done
    if [ "$(echo "$EX_ALL" | wc -w)" -ge 2 ]; then
        say "=== DAG $DAG_NAME ($EX_ALL), witness $DAG_WITNESS"
        wdc=no
        case " $DC $REPLICAS " in *" $DAG_WITNESS "*) wdc=yes ;; esac
        run_role "$EX" "$KIT_ROOT"/roles/role_dag.ps1 Lab-Role-DAG "NETBIOS=$NETBIOS" "DAG_NAME=$DAG_NAME" \
            "DAG_MEMBERS=$(echo "$EX_ALL" | tr ' ' ',')" "WITNESS=$DAG_WITNESS" "WITNESS_IS_DC=$wdc"
        wait_status "$EX" DONE-dag 60 || die "dag (guest log: C:\\Lab\\Lab-Role-DAG.log)"
    fi
fi

say "=== removing unattend ISOs (they carry the lab password)"
echo "$VMS" | while IFS=: read -r vmid name node rest; do
    [ -z "${vmid:-}" ] && continue
    on_node "$node" "qm set $vmid --delete ide0 >/dev/null 2>&1; rm -f /var/lib/vz/template/iso/unattend-$name.iso"
done

say "=== done. Checks: ./bin/verify.sh"
