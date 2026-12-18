#!/usr/bin/env bash
# Post-deploy checks from inside the lab, PASS/FAIL per line: Windows through
# the guest agent, Linux over ssh. Covers the minimal and the HA layout.
#   ./bin/verify.sh
set -uo pipefail
. "$(dirname "$0")/../lib/common.sh"
load_env
. "$KIT_ROOT/lib/pve.sh"
. "$KIT_ROOT/lib/linux.sh"

lc() { echo "$1" | tr 'A-Z' 'a-z'; }
DC=$(vm_with_role dc); CA=$(vm_with_role adcs)
DCS="$DC $(vms_with_role dcreplica)"
ADFS_ALL=$(vms_with_role adfs); ADFS=$(echo "$ADFS_ALL" | awk '{print $1}')
EX_ALL=$(vms_with_role exchange); EX=$(echo "$EX_ALL" | awk '{print $1}')
KC_WIN=$(vm_with_role keycloak)
KC_ALL=$(linux_with_role kc); HAP_ALL=$(linux_with_role hap)
fails=0
result() { if [ "$2" = "OK" ]; then echo "PASS  $1"; else echo "FAIL  $1  ($2)"; fails=$((fails + 1)); fi; }
check() {  # check <label> <vm> <powershell that prints OK on success>
    result "$1" "$(guest_ps "$(vm_field "$2" 1)" "$(vm_field "$2" 3)" 120 "$3" 2>/dev/null | tr -d '\r' | tail -1)"
}
lcheck() {  # lcheck <label> <linux vm> <shell that prints OK on success>
    result "$1" "$(lsh "$(linux_field "$2" 4)" "$3" 2>/dev/null | tail -1)"
}
# accept the lab CA-issued or self-signed backend certs inside Windows PowerShell 5.1
TRUSTALL="add-type 'using System.Net;using System.Security.Cryptography.X509Certificates;public class T:ICertificatePolicy{public bool CheckValidationResult(ServicePoint a,X509Certificate b,WebRequest c,int d){return true;}}'; [Net.ServicePointManager]::CertificatePolicy = New-Object T;"

check "forest $DOMAIN answers" "$DC" "if ((Get-ADDomain).DNSRoot -eq '$DOMAIN') { 'OK' }"
for d in $DCS; do
    check "LDAPS 636 on $d" "$d" "if ((Test-NetConnection localhost -Port 636 -WarningAction SilentlyContinue).TcpTestSucceeded) { 'OK' }"
done
if [ "$(echo "$DCS" | wc -w)" -ge 2 ]; then
    check "AD replication without failures" "$DC" \
        "\$f = Get-ADReplicationFailure -Target '$DOMAIN' -Scope Domain -ErrorAction SilentlyContinue | Where-Object FailureCount -gt 0; if (-not \$f) { 'OK' } else { (\$f | ForEach-Object { \$_.Server + ':' + \$_.FailureCount }) -join ' ' }"
fi
[ -n "$CA" ] && check "enterprise CA $CA_NAME online" "$CA" "if ((Get-Service CertSvc).Status -eq 'Running') { 'OK' }"

if [ -n "$ADFS" ]; then
    for n in $ADFS_ALL; do
        check "AD FS probe on $n" "$n" "try { if ((Invoke-WebRequest 'http://localhost/adfs/probe' -UseBasicParsing).StatusCode -eq 200) { 'OK' } } catch { \$_.Exception.Message }"
    done
    if [ "$(echo "$ADFS_ALL" | wc -w)" -ge 2 ]; then
        check "AD FS farm has $(echo "$ADFS_ALL" | wc -w | tr -d ' ') nodes" "$ADFS" \
            "\$n = @((Get-AdfsFarmInformation).FarmNodes).Count; if (\$n -ge $(echo "$ADFS_ALL" | wc -w)) { 'OK' } else { \"nodes=\$n\" }"
    fi
    check "AD FS metadata https://$STS_HOST.$DOMAIN" "$ADFS" \
        "$TRUSTALL try { if ((Invoke-WebRequest 'https://$STS_HOST.$DOMAIN/FederationMetadata/2007-06/FederationMetadata.xml' -UseBasicParsing).StatusCode -eq 200) { 'OK' } } catch { \$_.Exception.Message }"
fi

if [ -n "$KC_WIN" ]; then
    check "Keycloak realm $KC_REALM SAML descriptor" "$KC_WIN" \
        "try { if ((Invoke-WebRequest 'https://$KC_HOST.$DOMAIN:$KC_PORT/realms/$KC_REALM/protocol/saml/descriptor' -UseBasicParsing).StatusCode -eq 200) { 'OK' } } catch { \$_.Exception.Message }"
fi
if [ -n "$KC_ALL" ]; then
    KC1=$(echo "$KC_ALL" | awk '{print $1}')
    for n in $KC_ALL; do
        lcheck "Keycloak ready on $n" "$n" "curl -fsS http://127.0.0.1:9000/health/ready >/dev/null && echo OK || echo not-ready"
    done
    lcheck "PostgreSQL streaming to the standby" "$KC1" \
        "n=\$(sudo -u postgres psql -tAc \"select count(*) from pg_stat_replication where state='streaming'\"); [ \"\$n\" -ge 1 ] && echo OK || echo streaming=\$n"
    lcheck "Keycloak cluster members (jdbc-ping)" "$KC1" \
        "n=\$(sudo -u postgres psql -d keycloak -tAc 'select count(*) from jgroups_ping' 2>/dev/null); [ \"\${n:-0}\" -ge $(echo "$KC_ALL" | wc -w) ] && echo OK || echo members=\${n:-none}"
fi

if [ -n "$HAP_ALL" ]; then
    holders=0
    for n in $HAP_ALL; do
        if lsh "$(linux_field "$n" 4)" "ip -o addr" 2>/dev/null | grep -q " $HAPROXY_VIP/"; then holders=$((holders + 1)); echo "      VIP $HAPROXY_VIP on $n"; fi
    done
    [ "$holders" -eq 1 ] && result "VIP held by exactly one node" OK || result "VIP held by exactly one node" "holders=$holders"
    for n in $HAP_ALL; do
        lcheck "HAProxy backends UP on $n" "$n" \
            "o=\$(curl -fsS 'http://127.0.0.1:9000/;csv' | awk -F, '\$2!=\"FRONTEND\" && \$2!=\"BACKEND\" && \$1!~/^#/ && \$1!=\"stats\" && \$1!=\"be_tarpit\" && \$18!~/UP/ {print \$1\"/\"\$2\":\"\$18}' | tr '\n' ' '); [ -z \"\$o\" ] && echo OK || echo \"\$o\""
    done
    probe_host=$(echo "$HAP_ALL" | awk '{print $1}')
    lcheck "OWA through the VIP" "$probe_host" \
        "curl -sk -o /dev/null -w '%{http_code}' --resolve mail.$DOMAIN:443:$HAPROXY_VIP https://mail.$DOMAIN/owa/healthcheck.htm | sed 's/^200\$/OK/'"
    lcheck "AD FS metadata through the VIP" "$probe_host" \
        "curl -s -o /dev/null -w '%{http_code}' --cacert /root/lab-tls/ca.pem --resolve $STS_HOST.$DOMAIN:443:$HAPROXY_VIP https://$STS_HOST.$DOMAIN/FederationMetadata/2007-06/FederationMetadata.xml | sed 's/^200\$/OK/'"
    lcheck "Keycloak realm $KC_REALM through the VIP" "$probe_host" \
        "curl -s -o /dev/null -w '%{http_code}' --cacert /root/lab-tls/ca.pem --resolve $KC_HOST.$DOMAIN:443:$HAPROXY_VIP https://$KC_HOST.$DOMAIN/realms/$KC_REALM/.well-known/openid-configuration | sed 's/^200\$/OK/'"
fi

if [ -n "$EX" ]; then
    for n in $EX_ALL; do
        check "Exchange services on $n" "$n" "if ((Get-Service MSExchangeIS, MSExchangeTransport, MSExchangeFrontEndTransport | Where-Object Status -ne 'Running').Count -eq 0) { 'OK' }"
    done
    if [ "$(echo "$EX_ALL" | wc -w)" -ge 2 ]; then
        check "DAG $DAG_NAME copies Mounted/Healthy" "$EX" \
            ". 'C:\\Program Files\\Microsoft\\Exchange Server\\V15\\bin\\RemoteExchange.ps1' | Out-Null; Connect-ExchangeServer -auto -ClientApplication:ManagementShell | Out-Null; \$s = Get-MailboxDatabase | ForEach-Object { Get-MailboxDatabaseCopyStatus -Identity \$_.Name }; \$bad = \$s | Where-Object { \$_.Status -notin 'Mounted','Healthy' }; if (\$s -and -not \$bad) { 'OK' } else { (\$bad | ForEach-Object { \$_.Name + '=' + \$_.Status }) -join ' ' }"
    elif [ -z "$HAP_ALL" ]; then
        check "OWA answers https://mail.$DOMAIN/owa" "$EX" \
            "$TRUSTALL try { \$r = Invoke-WebRequest 'https://mail.$DOMAIN/owa/healthcheck.htm' -UseBasicParsing; if (\$r.StatusCode -eq 200) { 'OK' } } catch { \$_.Exception.Message }"
    fi
fi
echo
[ "$fails" -eq 0 ] && echo "all checks passed" || { echo "$fails check(s) failed"; exit 1; }
