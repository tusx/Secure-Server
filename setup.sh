#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
trap 'echo "Setup failed at line $LINENO. Do not close your original SSH session." >&2' ERR
[[ $EUID == 0 ]] || { echo 'Run with sudo bash setup.sh'; exit 1; }
. /etc/os-release
[[ $ID == debian && ( $VERSION_ID == 12 || $VERSION_ID == 13 ) ]] || { echo 'Fresh Debian 12/13 only'; exit 1; }
[[ ! -e /etc/wireguard/wg0.conf && ! -e /opt/vps-stack && ! -e /etc/docker/daemon.json ]] || { echo 'Existing configuration found; refusing to overwrite.'; exit 1; }
read -rp 'Public IPv4 address or DNS hostname of this VPS: ' ENDPOINT
[[ $ENDPOINT =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]] || exit 1
read -rp 'Current SSH port [22]: ' SSH_PORT
SSH_PORT=${SSH_PORT:-22}
[[ $SSH_PORT =~ ^[0-9]{1,5}$ ]] && (( 10#$SSH_PORT >= 1 && 10#$SSH_PORT <= 65535 )) || exit 1
SSH_PORT=$((10#$SSH_PORT))
[[ $SSH_PORT != 9090 && $SSH_PORT != 9443 && $SSH_PORT != 81 && $SSH_PORT != 80 && $SSH_PORT != 443 ]] || { echo 'SSH port conflicts with management/web ports'; exit 1; }
if [[ -n ${SSH_CONNECTION:-} ]]; then
  read -r _ _ _ CURRENT_SSH_PORT <<< "$SSH_CONNECTION"
  [[ $CURRENT_SSH_PORT == "$SSH_PORT" ]] || { echo 'SSH port does not match current session'; exit 1; }
fi
read -rp 'New Cockpit administrator username [vpsadmin]: ' ADMIN
ADMIN=${ADMIN:-vpsadmin}
[[ $ADMIN =~ ^[a-z_][a-z0-9_-]*$ ]] && ! id "$ADMIN" &>/dev/null || { echo 'Choose a new valid username'; exit 1; }
read -rp 'Fresh dedicated VPS? This resets UFW rules. Type YES: ' CONFIRM
[[ $CONFIRM == YES ]] || exit 1
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y ca-certificates curl wireguard-tools ufw cockpit sudo unattended-upgrades openssh-server iptables
useradd -m -s /bin/bash -G sudo "$ADMIN"
echo 'Set a strong password for your Cockpit administrator:'
passwd "$ADMIN"
# Fresh firewall; keep original SSH available until VPN is tested.
sed -i 's/^IPV6=.*/IPV6=yes/' /etc/default/ufw
ufw --force reset
ufw default deny incoming
ufw default allow outgoing
ufw default deny routed
ufw allow "$SSH_PORT/tcp" comment 'temporary-public-ssh'
ufw allow 51820/udp comment 'wireguard'
ufw allow in on wg0 to any port "$SSH_PORT" proto tcp
ufw allow in on wg0 to any port 9090 proto tcp
ufw --force enable
install -d -m 700 /etc/wireguard /root/vps-wireguard
SERVER_KEY=$(wg genkey); SERVER_PUB=$(printf '%s\n' "$SERVER_KEY" | wg pubkey)
CLIENT_KEY=$(wg genkey); CLIENT_PUB=$(printf '%s\n' "$CLIENT_KEY" | wg pubkey)
PSK=$(wg genpsk)
cat > /etc/wireguard/wg0.conf <<EOF
[Interface]
Address = 10.77.77.1/24
ListenPort = 51820
PrivateKey = $SERVER_KEY

[Peer]
PublicKey = $CLIENT_PUB
PresharedKey = $PSK
AllowedIPs = 10.77.77.2/32
EOF
cat > /root/vps-wireguard/client.conf <<EOF
[Interface]
PrivateKey = $CLIENT_KEY
Address = 10.77.77.2/32

[Peer]
PublicKey = $SERVER_PUB
PresharedKey = $PSK
Endpoint = $ENDPOINT:51820
AllowedIPs = 10.77.77.0/24
PersistentKeepalive = 25
EOF
unset SERVER_KEY CLIENT_KEY PSK
systemctl enable --now wg-quick@wg0.service
systemctl enable --now ssh.service
systemctl enable --now cockpit.socket
# Install Docker from its official Debian repository.
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
cat > /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/debian
Suites: $VERSION_CODENAME
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
apt-get update
apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
# Docker must start after the VPN address exists.
install -d /etc/systemd/system/docker.service.d
cat > /etc/systemd/system/docker.service.d/10-wireguard.conf <<'EOF'
[Unit]
Requires=wg-quick@wg0.service
After=wg-quick@wg0.service
EOF
# Docker-published ports intentionally bypass UFW. Protect VPN-bound publications
# against access arriving on other interfaces, including routed traffic.
cat > /usr/local/sbin/vps-docker-firewall <<'EOF'
#!/bin/bash
set -eu
iptables -w -C DOCKER-USER ! -i wg0 -m conntrack --ctorigdst 10.77.77.1 --ctdir ORIGINAL -j DROP 2>/dev/null || iptables -w -I DOCKER-USER 1 ! -i wg0 -m conntrack --ctorigdst 10.77.77.1 --ctdir ORIGINAL -j DROP
EOF
chmod 700 /usr/local/sbin/vps-docker-firewall
cat > /etc/systemd/system/docker.service.d/20-firewall.conf <<'EOF'
[Service]
ExecStartPost=/usr/local/sbin/vps-docker-firewall
EOF
systemctl daemon-reload
systemctl enable docker.service
systemctl restart docker.service
install -d -m 700 /opt/vps-stack
cat > /opt/vps-stack/compose.yaml <<'EOF'
services:
  portainer:
    image: portainer/portainer-ce:lts
    container_name: portainer
    restart: unless-stopped
    ports:
      - '10.77.77.1:9443:9443'
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock
      - portainer_data:/data
  nginx-proxy-manager:
    image: jc21/nginx-proxy-manager:2
    container_name: nginx-proxy-manager
    restart: unless-stopped
    ports:
      - '10.77.77.1:80:80'
      - '10.77.77.1:443:443'
      - '10.77.77.1:81:81'
    volumes:
      - npm_data:/data
      - npm_certificates:/etc/letsencrypt
    networks:
      - proxy
volumes:
  portainer_data:
  npm_data:
  npm_certificates:
networks:
  proxy:
    name: vps-proxy
EOF
docker compose -f /opt/vps-stack/compose.yaml up -d
# Daily stable Debian updates, including Docker repository packages.
cat > /etc/apt/apt.conf.d/52-vps-updates <<EOF
Unattended-Upgrade::Origins-Pattern {
 "origin=Debian,codename=$VERSION_CODENAME";
 "origin=Debian,codename=$VERSION_CODENAME-updates";
 "origin=Debian,codename=$VERSION_CODENAME-security";
 "origin=Docker,codename=$VERSION_CODENAME";
};
Unattended-Upgrade::Automatic-Reboot "false";
EOF
cat > /usr/local/sbin/vps-maintenance <<'EOF'
#!/bin/bash
set -uo pipefail
status=0
apt-get update && unattended-upgrade || status=1
# Update all eligible running registry-backed containers, using their existing tags.
if docker pull nickfedor/watchtower:latest; then
  docker run --rm --name vps-container-updater -v /var/run/docker.sock:/var/run/docker.sock nickfedor/watchtower:latest --run-once || status=1
else
  status=1
fi
if [[ -e /run/reboot-required ]]; then
  shutdown -r +5 'Scheduled VPS maintenance reboot'
fi
exit "$status"
EOF
chmod 700 /usr/local/sbin/vps-maintenance
cat > /etc/systemd/system/vps-maintenance.service <<'EOF'
[Unit]
Description=Daily VPS and Docker updates
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vps-maintenance
EOF
cat > /etc/systemd/system/vps-maintenance.timer <<'EOF'
[Unit]
Description=Daily VPS maintenance at 03:00 UTC
[Timer]
OnCalendar=*-*-* 03:00:00 UTC
Persistent=true
[Install]
WantedBy=timers.target
EOF
# Avoid overlapping standard APT timers; this timer handles updates instead.
systemctl disable --now apt-daily.timer apt-daily-upgrade.timer
systemctl daemon-reload
systemctl enable --now vps-maintenance.timer
# Only finalize from a NEW SSH connection over the VPN.
cat > /usr/local/sbin/vps-lockdown <<EOF
#!/bin/bash
set -eu
read -r peer peerport localip localport <<< "\${SSH_CONNECTION:-}"
[[ \$peer == 10.77.77.2 && \$localip == 10.77.77.1 && \$localport == $SSH_PORT ]] || { echo 'Run from a new VPN SSH connection, preserving SSH_CONNECTION.'; exit 1; }
ufw --force delete allow $SSH_PORT/tcp
ufw status verbose
echo 'Public SSH rule removed. Test another VPN SSH connection before closing existing sessions.'
EOF
chmod 700 /usr/local/sbin/vps-lockdown
cat <<EOF

Setup finished. PUBLIC SSH IS STILL OPEN until you verify the VPN.
Cockpit user: $ADMIN
Cockpit: https://10.77.77.1:9090
Portainer: https://10.77.77.1:9443
Nginx Proxy Manager: http://10.77.77.1:81
WireGuard client config below (PRIVATE: do not share):
EOF
cat /root/vps-wireguard/client.conf
cat <<EOF

Import the above configuration into WireGuard. Open a NEW SSH session to
10.77.77.1 on port $SSH_PORT using your original SSH account and credentials.
Then execute (as root, omit sudo if already root):
  sudo env SSH_CONNECTION="\$SSH_CONNECTION" /usr/local/sbin/vps-lockdown
Set Portainer and Nginx Proxy Manager administrator credentials immediately.
If Portainer's initial setup times out, run: docker restart portainer
EOF
