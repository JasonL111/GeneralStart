#!/usr/bin/env bash
set -e

PORT=17583
CONFIG=/etc/ssh/sshd_config

if [ "$EUID" -ne 0 ]; then
    echo "Please run as root"
    exit 1
fi

apt update && apt upgrade -y && apt install -y git curl wget wireguard

if grep -q "^#\?Port " "$CONFIG"; then
    sed -i "s/^#\?Port .*/Port $PORT/" "$CONFIG"
else
    echo "Port $PORT" >> "$CONFIG"
fi

if command -v ufw >/dev/null 2>&1; then
    ufw allow ${PORT}/tcp || true
    ufw allow 51820/udp || true
fi

systemctl restart ssh

mkdir -p /etc/wireguard
chmod 700 /etc/wireguard
cd /etc/wireguard

if [ ! -f privatekey ]; then
    umask 077
    wg genkey | tee privatekey | wg pubkey > publickey
fi

PRIVATE_KEY=$(cat privatekey)
INTERFACE=$(ip route get 8.8.8.8 | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}')

read -rp "请输入客户端公钥: " CLIENT_PUBLIC_KEY
if [ -z "$CLIENT_PUBLIC_KEY" ]; then
    echo "客户端公钥不能为空"
    exit 1
fi

CLIENT_IP=10.0.0.2/32

cat <<EOF > /etc/wireguard/wg0.conf
[Interface]
PrivateKey = $PRIVATE_KEY
Address = 10.0.0.1/24
ListenPort = 51820
SaveConfig = true

PostUp = iptables -I FORWARD 1 -i wg0 -j ACCEPT; iptables -I FORWARD 1 -o wg0 -j ACCEPT; iptables -t nat -I POSTROUTING 1 -o $INTERFACE -j MASQUERADE
PostDown = iptables -D FORWARD -i wg0 -j ACCEPT; iptables -D FORWARD -o wg0 -j ACCEPT; iptables -t nat -D POSTROUTING -o $INTERFACE -j MASQUERADE

[Peer]
PublicKey = $CLIENT_PUBLIC_KEY
AllowedIPs = $CLIENT_IP
EOF

chmod 600 /etc/wireguard/wg0.conf

if grep -q "^net.ipv4.ip_forward=" /etc/sysctl.conf; then
    sed -i 's/^net.ipv4.ip_forward=.*/net.ipv4.ip_forward=1/' /etc/sysctl.conf
else
    echo "net.ipv4.ip_forward=1" >> /etc/sysctl.conf
fi
sysctl -p

systemctl enable wg-quick@wg0
systemctl restart wg-quick@wg0

echo "------------------------------------------------"
echo "WireGuard 服务端已启动！"
echo "服务端公钥: $(cat publickey)"
echo "客户端 AllowedIPs: $CLIENT_IP"
echo "------------------------------------------------"