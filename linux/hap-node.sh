#!/usr/bin/env bash
# HAProxy + keepalived node on Debian 13 (rendered by deploy.sh, runs as root).
# Expects /root/lab-tls/lab.pem (cert + CA + key) and /root/lab-tls/haproxy.cfg,
# both pushed by deploy.sh. Both nodes run the same haproxy.cfg bound to the VIP;
# keepalived moves the VIP (VRRP, unicast to the peer - no multicast needed on
# the bridge) and drops priority when haproxy is not running.
# Placeholders: __HOSTNAME__ __DOMAIN__ __VIP__ __PREFIX__ __VRID__ __STATE__
#   __PRIO__ __NODE_IP__ __PEER_IP__
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
cloud-init status --wait >/dev/null 2>&1 || true
hostnamectl set-hostname '__HOSTNAME__.__DOMAIN__'
apt-get -qq update
apt-get -qq install -y qemu-guest-agent haproxy keepalived >/dev/null
systemctl enable --now qemu-guest-agent >/dev/null 2>&1 || true

# haproxy binds the VIP also on the node that does not hold it right now
echo 'net.ipv4.ip_nonlocal_bind = 1' >/etc/sysctl.d/90-haproxy-vip.conf
sysctl -q -p /etc/sysctl.d/90-haproxy-vip.conf

install -d -m 750 -o root -g haproxy /etc/haproxy/certs
install -m 640 -o root -g haproxy /root/lab-tls/lab.pem /etc/haproxy/certs/lab.pem
install -m 644 /root/lab-tls/ca.pem /etc/haproxy/certs/internal-ca.pem
haproxy -c -q -f /root/lab-tls/haproxy.cfg
install -m 644 /root/lab-tls/haproxy.cfg /etc/haproxy/haproxy.cfg
systemctl enable haproxy >/dev/null 2>&1
systemctl restart haproxy

IFACE=$(ip -o route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
cat >/etc/keepalived/keepalived.conf <<CONF
global_defs {
    router_id __HOSTNAME__
    enable_script_security
    script_user root
}
vrrp_script chk_haproxy {
    script "/usr/bin/systemctl is-active --quiet haproxy"
    interval 2
    fall 2
    rise 2
    weight -60
}
vrrp_instance VI_LAB {
    state __STATE__
    interface $IFACE
    virtual_router_id __VRID__
    priority __PRIO__
    advert_int 1
    unicast_src_ip __NODE_IP__
    unicast_peer {
        __PEER_IP__
    }
    virtual_ipaddress {
        __VIP__/__PREFIX__ dev $IFACE
    }
    track_script {
        chk_haproxy
    }
}
CONF
systemctl enable keepalived >/dev/null 2>&1
systemctl restart keepalived
sleep 3
if ip -o addr show dev "$IFACE" | grep -q " __VIP__/"; then
    echo "__HOSTNAME__ holds the VIP __VIP__"
else
    echo "__HOSTNAME__ is standby for __VIP__"
fi
