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

for f in $(find . -name '*.sh' -o -name '*.ps1' -o -name '*.conf' -o -name '*.tpl' | grep -v '/.git/'); do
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
        IP=10.0.0.5 PREFIX=24 GW=10.0.0.1 DNS=10.0.0.30 DNS_FORWARD=10.0.0.1
    render_secret "$tmp/r.ps1"
    left=$(grep -o '__[A-Z_]*__' "$tmp/r.ps1" | sort -u | tr '\n' ' ')
    [ -z "$left" ] && ok "render $f" || bad "render $f leaves $left"
done
rm -rf "$tmp"

# no secrets / no private lab traces in tracked text
if grep -rInE '(password|passwd|secret)[[:space:]]*[:=][[:space:]]*[^_$ ][^ ]{5,}' --include='*.sh' --include='*.ps1' --include='*.conf' --include='*.md' . \
        | grep -v -e '__LAB_PW__' -e 'Sample-Pass1' -e '\$' -e 'static-check.sh' >/dev/null; then
    bad "possible password literal"
else ok "no password literals"; fi

[ "$fails" -eq 0 ] && echo "all static checks passed" || { echo "$fails failure(s)"; exit 1; }
