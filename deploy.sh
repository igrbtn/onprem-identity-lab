#!/usr/bin/env bash
# Whole lab, unattended, in dependency order:
#   build VMs -> forest -> members joined -> DNS records -> AD CS (+LDAPS)
#   -> Exchange (in background, 60-90 min) -> AD FS -> Keycloak -> wait all
#   -> remove unattend ISOs (they carry the password).
#   ./deploy.sh            # from scratch (VMs with the lab.conf ids are DESTROYED)
#   ./deploy.sh --keep     # VMs already built, start from the DNS step
# Every wait is bounded and names the phase that timed out.
set -uo pipefail
. "$(dirname "$0")/lib/common.sh"
load_env
require_lab_pw
. "$KIT_ROOT/lib/pve.sh"

say() { echo "[$(date -u +%H:%M:%SZ)] $*"; }
die() { say "FAILED: $*"; exit 1; }

DC=$(vm_with_role dc);        CA=$(vm_with_role adcs)
ADFS=$(vm_with_role adfs);    KC=$(vm_with_role keycloak)
EX=$(vm_with_role exchange)
DC_FQDN="$(echo "$DC" | tr 'A-Z' 'a-z').$DOMAIN"
DOMAIN_DN="DC=$(echo "$DOMAIN" | sed 's/\./,DC=/g')"

if [ "${1:-}" != "--keep" ]; then
    say "=== build VMs"
    "$KIT_ROOT/build.sh" || die "build"
    say "=== waiting for the forest on $DC (Windows setup + promo, ~20-30 min)"
    wait_status "$DC" DONE-forest 50 || die "forest"
    echo "$VMS" | while IFS=: read -r vmid name rest; do
        [ -z "${vmid:-}" ] || [ "$name" = "$DC" ] && continue
        wait_status "$name" DONE-node 45 || exit 1
    done || die "domain join"
fi

say "=== DNS records on $DC"
recs=""
[ -n "$ADFS" ] && recs="$recs $STS_HOST=$(vm_field "$ADFS" 4)"
[ -n "$KC" ]   && recs="$recs $KC_HOST=$(vm_field "$KC" 4)"
if [ -n "$EX" ]; then for h in $MAIL_HOSTS; do recs="$recs $h=$(vm_field "$EX" 4)"; done; fi
ps=""
for r in $recs; do
    ps="$ps if (-not (Get-DnsServerResourceRecord -ZoneName '$DOMAIN' -Name '${r%%=*}' -ErrorAction SilentlyContinue)) { Add-DnsServerResourceRecordA -ZoneName '$DOMAIN' -Name '${r%%=*}' -IPv4Address '${r#*=}' };"
done
guest_ps "$(vm_field "$DC" 1)" "$(vm_field "$DC" 3)" 60 "$ps Get-DnsServerResourceRecord -ZoneName '$DOMAIN' -RRType A | Select-Object -ExpandProperty HostName"
echo

if [ -n "$CA" ]; then
    say "=== AD CS on $CA"
    run_role "$CA" "$KIT_ROOT"/roles/role_adcs.ps1 Lab-Role-ADCS "CA_NAME=$CA_NAME" "NETBIOS=$NETBIOS"
    wait_status "$CA" DONE-adcs 20 || die "adcs"
fi

if [ -n "$EX" ]; then
    say "=== Exchange on $EX (runs on its own, 60-90 min)"
    on_node "$(vm_field "$EX" 3)" "qm set $(vm_field "$EX" 1) --ide2 $ISO_STORE:iso/$EXCHANGE_ISO,media=cdrom" >/dev/null \
        || die "Exchange ISO $EXCHANGE_ISO is not on node $(vm_field "$EX" 3)"
    run_role "$EX" "$KIT_ROOT"/roles/role_exchange.ps1 Lab-Role-Exchange "NETBIOS=$NETBIOS" "ORG=$EXCHANGE_ORG"
fi

if [ -n "$ADFS" ]; then
    say "=== AD FS on $ADFS"
    run_role "$ADFS" "$KIT_ROOT"/roles/role_adfs.ps1 Lab-Role-ADFS "NETBIOS=$NETBIOS" "DOMAIN=$DOMAIN" \
        "STS_FQDN=$STS_HOST.$DOMAIN" "GMSA=adfsgmsa"
    wait_status "$ADFS" DONE-adfs 40 || die "adfs"
fi

if [ -n "$KC" ]; then
    say "=== Keycloak on $KC"
    run_role "$KC" "$KIT_ROOT"/roles/role_keycloak.ps1 Lab-Role-Keycloak "NETBIOS=$NETBIOS" "DOMAIN=$DOMAIN" \
        "KC_FQDN=$KC_HOST.$DOMAIN" "KC_PORT=$KC_PORT" "KC_VERSION=$KC_VERSION" "KC_REALM=$KC_REALM" \
        "CA_NAME=$CA_NAME" "DC_FQDN=$DC_FQDN" "USERS_DN=CN=Users,$DOMAIN_DN"
    wait_status "$KC" DONE-keycloak 40 || die "keycloak"
fi

if [ -n "$EX" ]; then
    say "=== waiting for Exchange on $EX"
    wait_status "$EX" DONE-exchange 120 || die "exchange (guest logs: C:\\Lab\\role_exchange.log, C:\\ExchangeSetupLogs)"
fi

say "=== removing unattend ISOs (they carry the lab password)"
echo "$VMS" | while IFS=: read -r vmid name node rest; do
    [ -z "${vmid:-}" ] && continue
    on_node "$node" "qm set $vmid --delete ide0 >/dev/null 2>&1; rm -f /var/lib/vz/template/iso/unattend-$name.iso"
done

say "=== done. Checks: ./bin/verify.sh"
