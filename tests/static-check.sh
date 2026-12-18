#!/usr/bin/env bash
# Offline checks, no Proxmox needed: bash syntax, PowerShell parse, ASCII-only
# scripts, every role renders with no token left, no secrets in the tree.
#   ./tests/static-check.sh
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1
fails=0
ok()  { echo "PASS  $*"; }
bad() { echo "FAIL  $*"; fails=$((fails + 1)); }

for f in $(find . -name '*.sh' -not -path './.git/*'); do
    bash -n "$f" 2>/dev/null && ok "bash -n $f" || bad "bash -n $f"
done

for f in $(find . -name '*.sh' -o -name '*.ps1' -o -name '*.conf' -o -name '*.tpl' -o -name '*.py' | grep -v '/.git/'); do
    if LC_ALL=C grep -q '[^ -~	]' "$f"; then bad "non-ASCII in $f"; fi
done
ok "ASCII-only scripts and configs checked"

if command -v pwsh >/dev/null; then
    for f in $(find . -name '*.ps1' -not -path './.git/*'); do
        errs=$(pwsh -NoProfile -Command "\$e=\$null; [System.Management.Automation.Language.Parser]::ParseFile('$ROOT/$f',[ref]\$null,[ref]\$e) | Out-Null; \$e.Count")
        [ "$errs" = "0" ] && ok "pwsh parse $f" || bad "pwsh parse $f ($errs errors)"
    done
else
    echo "SKIP  pwsh not installed, PowerShell parse not checked"
fi

# render every role and bootstrap with sample values, the same way run_role does
. lib/common.sh
LAB_PW='Sample-Pass1'
tmp=$(mktemp -d)
for f in roles/*.ps1 guest/bootstrap_*.ps1; do
    cp "$f" "$tmp/r.ps1"
    render_tokens "$tmp/r.ps1" VMTAG=X TASK=T NETBIOS=CORP DOMAIN=corp.example CA_NAME=CA ORG=Org \
        STS_FQDN=sts.corp.example GMSA=g KC_FQDN=kc.corp.example KC_PORT=8443 KC_VERSION=26.7.0 \
        KC_REALM=corp DC_FQDN=dc01.corp.example USERS_DN=CN=Users,DC=corp,DC=example \
        IP=10.0.0.5 PREFIX=24 GW=10.0.0.1 DNS=10.0.0.30 DNS_FORWARD=10.0.0.1 DNS_ALL=10.0.0.30,10.0.0.31 \
        GMSA_HOSTS=ADFS01,ADFS02 ADFS_MODE=primary PRIMARY_FQDN=adfs01.corp.example PREP=yes \
        PARTNER_IP=10.0.0.31 DAG_NAME=DAG01 DAG_MEMBERS=EX01,EX02 WITNESS=DC02 WITNESS_IS_DC=yes
    render_secret "$tmp/r.ps1"
    left=$(grep -o '__[A-Z_]*__' "$tmp/r.ps1" | sort -u | tr '\n' ' ')
    [ -z "$left" ] && ok "render $f" || bad "render $f leaves $left"
done

# Linux templates: render, then syntax of the result (haproxy -c when installed)
for f in linux/*.sh linux/*.py linux/*.tpl; do
    cp "$f" "$tmp/l"
    render_tokens "$tmp/l" ROLE=primary HOSTNAME=kc01 DOMAIN=corp.example NODE_IP=10.0.0.41 PEER_IP=10.0.0.42 \
        KC_IPS=10.0.0.41,10.0.0.42 HAP_IPS=10.0.0.43,10.0.0.44 KC_VERSION=26.7.0 KC_FQDN=kc.corp.example \
        KC_REALM=corp "LDAP_URLS=ldaps://dc01.corp.example:636 ldaps://dc02.corp.example:636" \
        BIND_UPN=svc@corp.example BASE_DN=CN=Users,DC=corp,DC=example VIP=10.0.0.40 PREFIX=24 VRID=40 \
        STATE=MASTER PRIO=150 TRUST_NETS=10.0.0.0/24 "EX_HOSTS=mail.corp.example autodiscover.corp.example" \
        STS_FQDN=sts.corp.example \
        "EX_SERVERS=    server ex01 10.0.0.34:443 ssl verify none sni str(mail.corp.example) check check-sni mail.corp.example inter 5s downinter 2s fall 3 rise 2" \
        "ADFS_SERVERS=    server adfs01 10.0.0.32:443 ssl verify required ca-file internal-ca.pem verifyhost sts.corp.example sni str(sts.corp.example) check port 80 no-check-ssl inter 5s downinter 2s fall 3 rise 2" \
        "KC_SERVERS=    server kc01 10.0.0.41:8080 check inter 5s downinter 2s fall 3 rise 2"
    render_secret "$tmp/l"
    left=$(grep -o '__[A-Z0-9_]*__' "$tmp/l" | sort -u | tr '\n' ' ')
    [ -z "$left" ] && ok "render $f" || bad "render $f leaves $left"
    case "$f" in
        *.sh) bash -n "$tmp/l" 2>/dev/null && ok "bash -n rendered $f" || bad "bash -n rendered $f" ;;
        *.py) python3 -c "import ast,sys; ast.parse(open(sys.argv[1]).read())" "$tmp/l" \
                  && ok "python parse rendered $f" || bad "python parse rendered $f" ;;
        *.tpl) if command -v haproxy >/dev/null; then
                   # local stand-ins: a throwaway cert, no haproxy user on this box
                   openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=t -days 1 \
                       -keyout "$tmp/k" -out "$tmp/c" >/dev/null 2>&1
                   cat "$tmp/c" "$tmp/k" > "$tmp/lab.pem"; cp "$tmp/c" "$tmp/internal-ca.pem"
                   sed -e '/^ *user haproxy/d' -e '/^ *group haproxy/d' -e '/^ *chroot/d' \
                       -e "s#/etc/haproxy/certs#$tmp#" -e '/stats socket/d' "$tmp/l" > "$tmp/h.cfg"
                   haproxy -c -q -f "$tmp/h.cfg" && ok "haproxy -c $f" || bad "haproxy -c $f"
               else echo "SKIP  haproxy not installed, $f not checked"; fi ;;
    esac
done
rm -rf "$tmp"

# no secrets / no private lab traces in tracked text
if grep -rInE '(password|passwd|secret)[[:space:]]*[:=][[:space:]]*[^_$ ][^ ]{5,}' --include='*.sh' --include='*.ps1' --include='*.conf' --include='*.md' . \
        | grep -v -e '__LAB_PW__' -e 'Sample-Pass1' -e '\$' -e 'static-check.sh' >/dev/null; then
    bad "possible password literal"
else ok "no password literals"; fi

[ "$fails" -eq 0 ] && echo "all static checks passed" || { echo "$fails failure(s)"; exit 1; }
