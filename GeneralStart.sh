#!/usr/bin/env bash
set -euo pipefail

# Your ssh login port
SSH_PORT=
SSH_CONFIG="/etc/ssh/sshd_config"

WG_DIR="/etc/wireguard"
WG_IF="wg0"
WG_CONF="${WG_DIR}/${WG_IF}.conf"
WG_PORT=51820

WG_SUBNET_PREFIX="10.0.0"
WG_CIDR="24"
WG_SERVER_IP="${WG_SUBNET_PREFIX}.1"
WG_SERVER_ADDR="${WG_SERVER_IP}/${WG_CIDR}"
WG_NET="${WG_SUBNET_PREFIX}.0/${WG_CIDR}"

WG_PRIVATE_KEY_FILE="${WG_DIR}/server_private.key"
WG_PUBLIC_KEY_FILE="${WG_DIR}/server_public.key"

log() {
    echo
    echo "==> $*"
}

require_root() {
    if [ "${EUID}" -ne 0 ]; then
        echo "Please run as root"
        exit 1
    fi
}

install_packages() {
    export DEBIAN_FRONTEND=noninteractive
    apt update
    apt install -y git curl wget wireguard iptables
}

allow_firewall_ports() {
    if command -v ufw >/dev/null 2>&1; then
        ufw allow "${SSH_PORT}/tcp" || true
        ufw allow "${WG_PORT}/udp" || true
    fi
}

configure_ssh_port() {
    log "Configuring SSH port"

    if grep -qE "^#?Port " "${SSH_CONFIG}"; then
        sed -i "s/^#\?Port .*/Port ${SSH_PORT}/" "${SSH_CONFIG}"
    else
        printf "\nPort %s\n" "${SSH_PORT}" >> "${SSH_CONFIG}"
    fi

    if command -v sshd >/dev/null 2>&1; then
        sshd -t
    fi

    if systemctl list-unit-files | grep -q '^ssh\.service'; then
        systemctl restart ssh
    else
        systemctl restart sshd
    fi
}

ensure_ip_forward() {
    log "Enabling IPv4 forwarding"
    echo "net.ipv4.ip_forward=1" > /etc/sysctl.d/99-wireguard-ipforward.conf
    sysctl --system >/dev/null
}

get_public_interface() {
    ip route get 1.1.1.1 | awk '{
        for (i = 1; i <= NF; i++) {
            if ($i == "dev") {
                print $(i+1)
                exit
            }
        }
    }'
}

get_public_ip() {
    curl -4 -fsS ifconfig.me 2>/dev/null \
        || curl -4 -fsS ipinfo.io/ip 2>/dev/null \
        || wget -4 -qO- ifconfig.me 2>/dev/null \
        || echo "<SERVER_PUBLIC_IP>"
}

ensure_wireguard_dir() {
    mkdir -p "${WG_DIR}"
    chmod 700 "${WG_DIR}"
}

ensure_server_keys() {
    log "Ensuring WireGuard server keys"

    if [ -f "${WG_PRIVATE_KEY_FILE}" ] && [ -f "${WG_PUBLIC_KEY_FILE}" ]; then
        return
    fi

    if [ -f "${WG_CONF}" ] && grep -q "^PrivateKey = " "${WG_CONF}"; then
        umask 077
        awk -F' = ' '/^PrivateKey = / { print $2; exit }' "${WG_CONF}" > "${WG_PRIVATE_KEY_FILE}"
        wg pubkey < "${WG_PRIVATE_KEY_FILE}" > "${WG_PUBLIC_KEY_FILE}"
        chmod 600 "${WG_PRIVATE_KEY_FILE}" "${WG_PUBLIC_KEY_FILE}"
        return
    fi

    umask 077
    wg genkey | tee "${WG_PRIVATE_KEY_FILE}" | wg pubkey > "${WG_PUBLIC_KEY_FILE}"
    chmod 600 "${WG_PRIVATE_KEY_FILE}" "${WG_PUBLIC_KEY_FILE}"
}

ensure_base_wg_conf() {
    log "Ensuring base WireGuard config"

    local public_interface
    public_interface="$(get_public_interface)"

    if [ -z "${public_interface}" ]; then
        echo "Failed to detect public network interface"
        exit 1
    fi

    if [ ! -f "${WG_CONF}" ]; then
        local private_key
        private_key="$(cat "${WG_PRIVATE_KEY_FILE}")"

        cat > "${WG_CONF}" <<EOF
[Interface]
PrivateKey = ${private_key}
Address = ${WG_SERVER_ADDR}
ListenPort = ${WG_PORT}
PostUp = iptables -I FORWARD 1 -i ${WG_IF} -j ACCEPT; iptables -I FORWARD 1 -o ${WG_IF} -j ACCEPT; iptables -t nat -I POSTROUTING 1 -s ${WG_NET} -o ${public_interface} -j MASQUERADE
PostDown = iptables -D FORWARD -i ${WG_IF} -j ACCEPT; iptables -D FORWARD -o ${WG_IF} -j ACCEPT; iptables -t nat -D POSTROUTING -s ${WG_NET} -o ${public_interface} -j MASQUERADE
EOF

        chmod 600 "${WG_CONF}"
    fi
}

start_wireguard() {
    log "Starting WireGuard"
    systemctl enable "wg-quick@${WG_IF}" >/dev/null
    systemctl restart "wg-quick@${WG_IF}"
}

get_next_client_ip() {
    local used
    local i

    used="$(
        (grep -E '^[[:space:]]*AllowedIPs[[:space:]]*=' "${WG_CONF}" 2>/dev/null || true) \
        | sed -n "s/.*${WG_SUBNET_PREFIX//./\\.}\.\([0-9]\{1,3\}\)\/32.*/\1/p" \
        | sort -n \
        | uniq
    )"

    for i in $(seq 2 254); do
        if ! echo "${used}" | grep -qx "${i}"; then
            echo "${WG_SUBNET_PREFIX}.${i}"
            return 0
        fi
    done

    echo "No available client IP left in ${WG_NET}" >&2
    exit 1
}

print_server_info_and_template() {
    local public_ip="$1"
    local public_key="$2"
    local client_addr="$3"

    echo
    echo "================================================"
    echo "WireGuard 服务端信息"
    echo
    echo "服务端公网 Endpoint: ${public_ip}:${WG_PORT}"
    echo "服务端公钥 PublicKey: ${public_key}"
    echo "服务端隧道地址: ${WG_SERVER_ADDR}"
    echo "自动分配的客户端隧道地址: ${client_addr}"
    echo
    echo "客户端可参考这个配置："
    echo
    cat <<EOF
[Interface]
PrivateKey = <客户端私钥>
Address = ${client_addr}
DNS = 1.1.1.1

[Peer]
PublicKey = ${public_key}
Endpoint = ${public_ip}:${WG_PORT}
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF
    echo
    echo "先在客户端生成密钥并填好上面的配置，再把客户端公钥粘贴回来。"
    echo "================================================"
    echo
}

client_pubkey_exists() {
    local client_pubkey="$1"
    grep -Fq "PublicKey = ${client_pubkey}" "${WG_CONF}"
}

append_client_peer() {
    local client_pubkey="$1"
    local client_allowed_ip="$2"

    cat >> "${WG_CONF}" <<EOF

[Peer]
PublicKey = ${client_pubkey}
AllowedIPs = ${client_allowed_ip}
EOF
}

main() {
    require_root
    install_packages
    allow_firewall_ports
    configure_ssh_port

    ensure_wireguard_dir
    ensure_server_keys
    ensure_base_wg_conf
    ensure_ip_forward
    start_wireguard

    local server_public_key
    local server_public_ip
    local client_ip
    local client_addr
    local client_allowed_ip
    local client_public_key

    server_public_key="$(cat "${WG_PUBLIC_KEY_FILE}")"
    server_public_ip="$(get_public_ip)"
    client_ip="$(get_next_client_ip)"
    client_addr="${client_ip}/${WG_CIDR}"
    client_allowed_ip="${client_ip}/32"

    print_server_info_and_template "${server_public_ip}" "${server_public_key}" "${client_addr}"

    read -r -p "请输入客户端公钥: " client_public_key
    if [ -z "${client_public_key}" ]; then
        echo "客户端公钥不能为空"
        exit 1
    fi

    if client_pubkey_exists "${client_public_key}"; then
        echo "这个客户端公钥已经存在于 ${WG_CONF} 里了。"
        exit 0
    fi

    append_client_peer "${client_public_key}" "${client_allowed_ip}"
    systemctl restart "wg-quick@${WG_IF}"

    echo
    echo "------------------------------------------------"
    echo "客户端已添加成功"
    echo "服务端公网 Endpoint: ${server_public_ip}:${WG_PORT}"
    echo "服务端公钥: ${server_public_key}"
    echo "服务端隧道地址: ${WG_SERVER_ADDR}"
    echo "客户端隧道地址: ${client_addr}"
    echo "服务端侧 AllowedIPs: ${client_allowed_ip}"
    echo "配置文件: ${WG_CONF}"
    echo "------------------------------------------------"
    echo
}

main "$@"