# HAProxy for the lab: one config on both nodes, bound to the keepalived VIP.
# SSL bridging: TLS ends here with the CA-issued multi-SAN cert, re-encrypted
# to Exchange / AD FS; Keycloak gets plain HTTP 8080 with X-Forwarded-*.
# Rendered by deploy.sh from linux/haproxy.cfg.tpl. Trimmed from the field
# config in exchange-onprem-2fa (no WAF, lab networks only).

global
    log /dev/log local0 info
    chroot /var/lib/haproxy
    stats socket /run/haproxy/admin.sock mode 660 level admin
    user haproxy
    group haproxy
    daemon
    maxconn 20000
    ca-base  /etc/haproxy/certs
    crt-base /etc/haproxy/certs
    ssl-default-bind-ciphers ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305
    ssl-default-bind-ciphersuites TLS_AES_128_GCM_SHA256:TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256
    ssl-default-bind-options ssl-min-ver TLSv1.2 no-tls-tickets
    ssl-default-server-options ssl-min-ver TLSv1.2

defaults
    log global
    mode http
    option httplog
    option dontlognull
    option redispatch
    retries 3
    timeout http-request 10s
    timeout connect      10s
    timeout queue        30s
    # Exchange long polling (ActiveSync heartbeat, MAPI/EWS hanging GETs)
    timeout client       1000s
    timeout server       1000s
    timeout tunnel       3600s

# localhost only; ./bin/verify.sh reads the CSV over ssh
listen stats
    bind 127.0.0.1:9000
    stats enable
    stats uri /
    stats hide-version

frontend fe_https
    bind __VIP__:80
    bind __VIP__:443 ssl crt lab.pem alpn h2,http/1.1
    http-request redirect scheme https code 301 if !{ ssl_fc }

    http-request del-header X-Forwarded-For
    http-request del-header X-Forwarded-Proto
    http-request del-header X-Forwarded-Host
    http-request del-header X-Forwarded-Port
    http-request set-header X-Forwarded-Proto https
    http-request set-header X-Forwarded-Port 443
    option forwardfor

    http-response del-header x-feserver
    http-response del-header x-owa-version
    http-response del-header x-powered-by
    http-request deny deny_status 405 if { method TRACE TRACK CONNECT }

    acl trust_net src __TRUST_NETS__

    acl h_exch hdr(host),field(1,:) -i __EX_HOSTS__
    acl h_sts  hdr(host),field(1,:) -i __STS_FQDN__
    acl h_kc   hdr(host),field(1,:) -i __KC_FQDN__

    acl p_eas          path_beg -i /Microsoft-Server-ActiveSync
    acl p_autodiscover path_beg -i /autodiscover
    acl p_ews          path_beg -i /ews
    acl p_mapi         path_beg -i /mapi
    acl p_oab          path_beg -i /oab
    acl p_owa          path_beg -i /owa /ecp /favicon.ico
    acl p_root         path /
    acl p_admin        path_beg -i /ecp /powershell

    http-request deny deny_status 403 if h_exch p_admin !trust_net
    http-request deny deny_status 403 if h_sts { path_beg -i /adfs/services/trust/2005/windowstransport /adfs/services/trust/13/windowstransport }
    http-request deny deny_status 403 if h_kc { path_beg -i /health /metrics }

    use_backend be_adfs          if h_sts
    use_backend be_tarpit        if h_kc { path_beg -i /admin } !trust_net
    use_backend be_kc            if h_kc
    use_backend be_exch_eas      if h_exch p_eas
    use_backend be_exch_autodisc if h_exch p_autodiscover
    use_backend be_exch_ews      if h_exch p_ews
    use_backend be_exch_mapi     if h_exch p_mapi
    use_backend be_exch_oab      if h_exch p_oab
    use_backend be_exch_owa      if h_exch p_owa
    use_backend be_exch_owa      if h_exch p_root
    default_backend be_tarpit

# Exchange presents its self-signed install certificate, hence verify none.
# NTLM vdirs keep the backend connection (prefer-last-server, http-reuse never):
# the Type3 message must reach the server that issued the challenge.
backend be_exch_owa
    option httpchk
    http-check send meth GET uri /owa/healthcheck.htm
    http-check expect status 200
__EX_SERVERS__

backend be_exch_autodisc
    option httpchk
    http-check send meth GET uri /autodiscover/healthcheck.htm
    http-check expect status 200
    option prefer-last-server
    http-reuse never
__EX_SERVERS__

backend be_exch_ews
    option httpchk
    http-check send meth GET uri /ews/healthcheck.htm
    http-check expect status 200
    option prefer-last-server
    http-reuse never
__EX_SERVERS__

backend be_exch_mapi
    option httpchk
    http-check send meth GET uri /mapi/healthcheck.htm
    http-check expect status 200
    option prefer-last-server
    http-reuse never
__EX_SERVERS__

backend be_exch_eas
    option httpchk
    http-check send meth HEAD uri /Microsoft-Server-ActiveSync
    http-check expect status 401
    option prefer-last-server
    http-reuse never
__EX_SERVERS__

backend be_exch_oab
    option httpchk
    http-check send meth GET uri /OAB/healthcheck.htm
    http-check expect status 200
__EX_SERVERS__

# AD FS has the CA-issued cert, so the backend TLS is verified. http.sys drops
# a handshake without SNI - sni str() is mandatory. Probe /adfs/probe on :80.
backend be_adfs
    balance roundrobin
    option httpchk
    http-check send meth GET uri /adfs/probe ver HTTP/1.1 hdr Host __STS_FQDN__
    http-check expect status 200
__ADFS_SERVERS__

# Keycloak: plain HTTP behind the proxy; hostname=https://__KC_FQDN__ on the
# nodes. Sticky by the AUTH_SESSION_ID route is not needed with a shared
# Infinispan cluster, roundrobin is fine.
backend be_kc
    balance roundrobin
    http-request set-header X-Forwarded-Host __KC_FQDN__
    option httpchk
    http-check send meth GET uri /realms/master/.well-known/openid-configuration ver HTTP/1.1 hdr Host __KC_FQDN__
    http-check expect status 200
__KC_SERVERS__

backend be_tarpit
    timeout tarpit 5s
    http-request tarpit deny_status 403
