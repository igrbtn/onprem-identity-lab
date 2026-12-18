#!/usr/bin/env bash
# Post-deploy checks, each from inside the lab (guest agent), PASS/FAIL per line.
#   ./bin/verify.sh
set -uo pipefail
. "$(dirname "$0")/../lib/common.sh"
load_env
. "$KIT_ROOT/lib/pve.sh"

DC=$(vm_with_role dc); ADFS=$(vm_with_role adfs); KC=$(vm_with_role keycloak); EX=$(vm_with_role exchange)
fails=0
check() {  # check <label> <vm> <powershell that prints OK on success>
    local out
    out=$(guest_ps "$(vm_field "$2" 1)" "$(vm_field "$2" 3)" 120 "$3" 2>/dev/null | tr -d '\r' | tail -1)
    if [ "$out" = "OK" ]; then echo "PASS  $1"; else echo "FAIL  $1  ($out)"; fails=$((fails + 1)); fi
}

check "forest $DOMAIN answers"            "$DC" "if ((Get-ADDomain).DNSRoot -eq '$DOMAIN') { 'OK' }"
check "LDAPS 636 on $DC"                  "$DC" "if ((Test-NetConnection localhost -Port 636 -WarningAction SilentlyContinue).TcpTestSucceeded) { 'OK' }"
check "enterprise CA $CA_NAME online"     "$DC" "if ((Get-Service CertSvc).Status -eq 'Running') { 'OK' }"
if [ -n "$ADFS" ]; then
    check "AD FS metadata https://$STS_HOST.$DOMAIN" "$ADFS" \
        "try { if ((Invoke-WebRequest 'https://$STS_HOST.$DOMAIN/FederationMetadata/2007-06/FederationMetadata.xml' -UseBasicParsing).StatusCode -eq 200) { 'OK' } } catch { \$_.Exception.Message }"
fi
if [ -n "$KC" ]; then
    check "Keycloak realm $KC_REALM SAML descriptor" "$KC" \
        "try { if ((Invoke-WebRequest 'https://$KC_HOST.$DOMAIN:$KC_PORT/realms/$KC_REALM/protocol/saml/descriptor' -UseBasicParsing).StatusCode -eq 200) { 'OK' } } catch { \$_.Exception.Message }"
fi
if [ -n "$EX" ]; then
    check "Exchange services running"     "$EX" "if ((Get-Service MSExchangeIS, MSExchangeTransport, MSExchangeFrontEndTransport | Where-Object Status -ne 'Running').Count -eq 0) { 'OK' }"
    check "OWA answers https://mail.$DOMAIN/owa" "$EX" \
        "add-type 'using System.Net;using System.Security.Cryptography.X509Certificates;public class T:ICertificatePolicy{public bool CheckValidationResult(ServicePoint a,X509Certificate b,WebRequest c,int d){return true;}}'; [Net.ServicePointManager]::CertificatePolicy = New-Object T; try { \$r = Invoke-WebRequest 'https://mail.$DOMAIN/owa/healthcheck.htm' -UseBasicParsing; if (\$r.StatusCode -eq 200) { 'OK' } } catch { \$_.Exception.Message }"
fi
echo
[ "$fails" -eq 0 ] && echo "all checks passed" || { echo "$fails check(s) failed"; exit 1; }
