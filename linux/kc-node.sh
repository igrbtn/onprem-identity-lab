#!/usr/bin/env bash
# Keycloak cluster node on Debian 13 with PostgreSQL (rendered by deploy.sh,
# runs as root over ssh, script on stdin).
#   ROLE=primary: PostgreSQL primary + databases/roles, Keycloak with the
#     bootstrap admin for the very first start.
#   ROLE=standby: PostgreSQL streaming standby of the primary (pg_basebackup -R),
#     Keycloak joining the same cluster.
# Both Keycloak nodes point at both databases with targetServerType=primary:
# after a manual promote of the standby the JDBC driver finds the new primary
# by itself. Infinispan caches are shared over JGroups with jdbc-ping discovery
# (the member list lives in the database, no multicast needed).
# Placeholders: __ROLE__ __HOSTNAME__ __DOMAIN__ __NODE_IP__ __PEER_IP__ __KC_IPS__
#   __HAP_IPS__ __KC_VERSION__ __KC_FQDN__ __LAB_PW__
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
ROLE='__ROLE__'
PEER='__PEER_IP__'
KC_IPS='__KC_IPS__'
KV='__KC_VERSION__'
KH="/opt/keycloak-$KV"

cloud-init status --wait >/dev/null 2>&1 || true
hostnamectl set-hostname '__HOSTNAME__.__DOMAIN__'
apt-get -qq update
apt-get -qq install -y qemu-guest-agent postgresql openjdk-21-jre-headless curl unzip python3 >/dev/null
systemctl enable --now qemu-guest-agent >/dev/null 2>&1 || true

# --- PostgreSQL ----------------------------------------------------------------
PGV=$(ls /etc/postgresql | sort -n | tail -1)
PGC="/etc/postgresql/$PGV/main"
PGD="/var/lib/postgresql/$PGV/main"
sed -i "s/^#\?listen_addresses.*/listen_addresses = '*'/" "$PGC/postgresql.conf"
for ip in $(echo "$KC_IPS" | tr ',' ' '); do
    grep -q "keycloak keycloak $ip/32" "$PGC/pg_hba.conf" || echo "host keycloak keycloak $ip/32 scram-sha-256" >> "$PGC/pg_hba.conf"
    grep -q "replication replicator $ip/32" "$PGC/pg_hba.conf" || echo "host replication replicator $ip/32 scram-sha-256" >> "$PGC/pg_hba.conf"
done
# walreceiver and pg_basebackup read the replication password from here
install -o postgres -g postgres -m 600 /dev/null /var/lib/postgresql/.pgpass
for ip in $(echo "$KC_IPS" | tr ',' ' '); do
    echo "$ip:5432:replication:replicator:__LAB_PW__" >> /var/lib/postgresql/.pgpass
done

if [ "$ROLE" = "primary" ]; then
    systemctl restart postgresql
    sudo -u postgres psql -q -v ON_ERROR_STOP=1 <<'SQL'
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'keycloak') THEN
    CREATE ROLE keycloak LOGIN PASSWORD '__LAB_PW__';
  END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'replicator') THEN
    CREATE ROLE replicator REPLICATION LOGIN PASSWORD '__LAB_PW__';
  END IF;
END $$;
SQL
    sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='keycloak'" | grep -q 1 ||
        sudo -u postgres createdb -O keycloak keycloak
else
    if [ ! -f "$PGD/standby.signal" ]; then
        for i in $(seq 1 30); do
            timeout 3 bash -c "echo > /dev/tcp/$PEER/5432" 2>/dev/null && break
            sleep 10
        done
        systemctl stop postgresql
        rm -rf "${PGD:?}"/*
        sudo -u postgres pg_basebackup -h "$PEER" -U replicator -D "$PGD" -R -X stream -c fast
    fi
    systemctl restart postgresql
fi

# --- Keycloak -----------------------------------------------------------------
id keycloak >/dev/null 2>&1 || useradd -r -m -d /var/lib/keycloak -s /usr/sbin/nologin keycloak
if [ ! -x "$KH/bin/kc.sh" ]; then
    base="https://github.com/keycloak/keycloak/releases/download/$KV/keycloak-$KV.zip"
    curl -fsSL -o /tmp/kc.zip "$base"
    want=$(curl -fsSL "$base.sha1" | awk '{print $1}')
    have=$(sha1sum /tmp/kc.zip | awk '{print $1}')
    [ "$want" = "$have" ] || { echo "keycloak zip sha1 mismatch"; exit 1; }
    unzip -q /tmp/kc.zip -d /opt && rm -f /tmp/kc.zip
fi
install -d -m 755 /etc/keycloak
db_url="jdbc:postgresql://$(echo "$KC_IPS" | sed 's/,/:5432,/g'):5432/keycloak?targetServerType=primary"
cat > "$KH/conf/keycloak.conf" <<CONF
db=postgres
db-url=$db_url
db-username=keycloak
db-password=__LAB_PW__
hostname=https://__KC_FQDN__
http-enabled=true
http-port=8080
proxy-headers=xforwarded
proxy-trusted-addresses=__HAP_IPS__
truststore-paths=/etc/keycloak/lab-ca.pem
health-enabled=true
cache=ispn
cache-stack=jdbc-ping
CONF
chown -R keycloak:keycloak "$KH"
chmod 600 "$KH/conf/keycloak.conf"
sudo -u keycloak "$KH/bin/kc.sh" build >/dev/null

if [ "$ROLE" = "primary" ] && [ ! -f /etc/keycloak/admin-created ]; then
    # read only on the first start of an empty database; deploy.sh deletes the
    # file once the realm is configured
    install -m 600 /dev/null /etc/keycloak/bootstrap.env
    printf 'KC_BOOTSTRAP_ADMIN_USERNAME=admin\nKC_BOOTSTRAP_ADMIN_PASSWORD=__LAB_PW__\n' > /etc/keycloak/bootstrap.env
    touch /etc/keycloak/admin-created
fi

cat > /etc/systemd/system/keycloak.service <<UNIT
[Unit]
Description=Keycloak $KV
After=network-online.target postgresql.service
Wants=network-online.target

[Service]
User=keycloak
EnvironmentFile=-/etc/keycloak/bootstrap.env
ExecStart=$KH/bin/kc.sh start --optimized
Restart=on-failure
RestartSec=10
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now keycloak >/dev/null 2>&1
systemctl restart keycloak

for i in $(seq 1 40); do
    if curl -fsS http://127.0.0.1:9000/health/ready >/dev/null 2>&1; then
        echo "keycloak ready on __HOSTNAME__ ($ROLE)"
        exit 0
    fi
    sleep 10
done
echo "keycloak did not become ready, see: journalctl -u keycloak"
exit 1
